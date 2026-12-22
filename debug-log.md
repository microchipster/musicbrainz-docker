# Debug log — MusicBrainz mirror fixes and manual repairs

This is the operational history of the MusicBrainz mirror deployment on
`localhost` and its backup mirror on `mb-primary`, written as a runbook: each entry
lists the symptom, the root cause, the exact commands a human can run to
diagnose and repair it manually, and the permanent fix that was committed.

Everything below assumes:

```sh
cd /home/user/src/repos/musicbrainz-docker
DATA_DIR=/media/cloud_storage/musicbrainz
TOKEN="$(head -1 local/secrets/metabrainz_access_token)"
```

Conventions used in every command:

- `command docker compose ...` — plain `docker compose` from the repo dir (the
  compose file chain is persisted in `.env`). Use `command` to bypass any
  shell wrapper that reformats output.
- The container clock is UTC; the host is PDT (UTC-7).
- The data root (`DATA_DIR`) is bind-mounted into the containers:
  `pgdata`, `solrdump`, `dbdump`, `mqdata`, `solrdata` are all subdirectories
  of it (see `local/compose/bind-mounts.yml`).
- `verify-musicbrainz` scopes: `full`, `search`, `replication`, `indexing`.
- The self-heal monitor runs from a systemd user timer and logs to
  `local/state/self-heal.log`; it keeps counters in
  `local/state/self-heal-consecutive-failures` and
  `local/state/self-heal-last-wipe`.

---

## 1. Live indexing stopped consuming changes (the 36M-row backlog)

**Symptom.** Search results go stale. `sir.pending_data` grows without bound
(observed: 35,983,178 rows) while the site and replication look healthy.

**Root cause.** `sir.control.indexing_enabled = false`. The indexer
(`python -m sir live`) checks this flag on every poll and skips all rows when it
is off. `LoadReplicationChanges` sets it to 0 while it imports replication
packets (once per packet, at `toggle_search_indexing(0)`) and only re-enables it
on its normal exit paths. If a run is interrupted, or the flag is left off by an
older deployment, indexing never resumes. The daily cron had no companion to
re-enable it.

**Diagnose.**

```sh
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At \
  -c 'SELECT indexing_enabled FROM sir.control'
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At \
  -c 'SELECT count(*), count(*) FILTER (WHERE attempts < 4) FROM sir.pending_data'
```

**Manual fix.**

```sh
command docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh
# or directly:
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At \
  -c 'UPDATE sir.control SET indexing_enabled = TRUE'
```

Rows that already exhausted their retries (`attempts >= 4`) will never be
touched again; requeue them:

```sh
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At \
  -c 'UPDATE sir.pending_data SET attempts = 0, last_attempted = NULL WHERE attempts >= 4'
```

**Permanent fix.** `scripts/enable-sir-indexing.sh` (a tiny psql UPDATE with a
`to_regclass('sir.control')` guard) plus the cron line
`0 3 * * * /usr/local/bin/replication.sh; /usr/local/bin/enable-sir-indexing.sh`
and its compose mount. Commit: `ccb4ce9` *replication: re-enable sir live
indexing after cron runs*.

**Note.** During a long replication catch-up the flag is legitimately 0 for
hours; this is normal (see §6).

---

## 2. Solr bootstrap left the largest collections empty

**Symptom.** After `setup-musicbrainz` (or a Solr rebuild), collections like
`recording`, `release`, `release-group`, `url` respond to pings but contain
0 documents, so searches return nothing.

**Root cause.** The upstream `load-backup-archives` helper:

1. issues a **synchronous** `RESTORE`, which Solr aborts when it exceeds the
   default 180 s `collections.api.async.timeout`;
2. checks the HTTP status with `[[ ! "$status" =~ 0 ]]`, a substring test that
   accepts `500` because it contains a `0`;
3. runs `find ... -delete` on the extracted files immediately, deleting them
   while an asynchronous restore is still running.

The result is an existing-but-empty collection, silently.

**Diagnose.**

```sh
for c in recording release release-group url; do
  printf '%s: ' "$c"
  command docker compose exec -T search curl -sS \
    "http://localhost:8983/solr/$c/admin/luke?wt=json&numTerms=0" \
    | jq -r '.index.numDocs'
done
```

**Manual fix.** Delete the empty collection, then restore it asynchronously
from the extracted backup, and use `numDocs` as ground truth:

```sh
# 1. extract the archive (paths are container paths)
command docker compose exec -T search bash -c \
  'rm -rf /var/solr/data/backups/recording && \
   tar -x --zstd -f /var/cache/musicbrainz/solr-backups/recording.tar.zst \
     -C /var/solr/data/backups recording/recording'

# 2. delete the empty collection so RESTORE can recreate it with the
#    backup's native shard count (see §3)
command docker compose exec -T search curl -sS \
  'http://localhost:8983/solr/admin/collections?action=DELETE&name=recording&wt=json'

# 3. submit an async RESTORE
task="restore-recording-manual"
command docker compose exec -T search curl -sS \
  "http://localhost:8983/solr/admin/collections?action=RESTORE&collection=recording&name=recording&location=/var/solr/data/backups&wt=json&async=$task"

# 4. poll with requestid (NOT async=) until state=completed
command docker compose exec -T search curl -sS \
  "http://localhost:8983/solr/admin/collections?action=REQUESTSTATUS&wt=json&requestid=$task" \
  | jq -r '.status.state'

# 5. verify with numDocs, then clean up extracted files
command docker compose exec -T search curl -sS \
  'http://localhost:8983/solr/recording/admin/luke?wt=json&numTerms=0' | jq -r '.index.numDocs'
command docker compose exec -T search find /var/solr/data/backups/recording -type f -delete
```

**Permanent fix.** `setup-musicbrainz` gained
`verify_restored_search_collections()`: after `load-backup-archives` it checks
`numDocs` for every backed-up collection, deletes empty ones, restores them
asynchronously, polls `requestid`, and accepts only `numDocs > 0`. In addition,
the compose override sets a 1-hour budget so restores are not cut off:

```yaml
# local/compose/resource-limits.yml (host-local, gitignored)
services:
  search:
    environment:
      SOLR_OPTS: "-Dsolr.sharedLib=/usr/lib/mbsssss/lib -Xmx2g -Dcollections.api.async.timeout=3600000"
```

Commit: `d12f747` *feat: scripted deployment orchestration and runtime
configuration* (the `setup-musicbrainz` changes).

---

## 3. RESTORE failed with "number of shards ... does not match"

**Symptom.**

```
Collection recording, operation restore failed =>
  Unable to restoring since number of shards in backup and specified
  collection does not match, numShardsOfBackup:4 numShardsOfCollection:1
```

**Root cause.** `setup-musicbrainz` pre-creates every collection with
`numShards=1`, but the upstream `recording` (and `url`) backups are 4-shard.
A `RESTORE` into an existing collection must match the backup's shard count.

**Manual fix.** Delete the (empty) collection first, then restore — the
collection is recreated from the backup with the correct layout:

```sh
command docker compose exec -T search curl -sS \
  'http://localhost:8983/solr/admin/collections?action=DELETE&name=recording&wt=json'
# then run the async RESTORE from §2
```

**Permanent fix.** The setup's `restore_collection_async()` issues the
`DELETE` before `RESTORE` for collections that are provably empty. Commit:
`d12f747` *feat: scripted deployment orchestration and runtime configuration*.

---

## 4. SolrCloud leader-election thrash: collections 404 after repeated restores

**Symptom.** Collections that restored successfully start returning 404 again.
`solr.log` repeats:

```
Can't become leader, other replicas with higher term participated in leader election
There may be a better leader candidate than us - going back into recovery
```

`/var/solr/data` contains many empty 8 KB core directories per collection.

**Root cause.** Repeated async `DELETE` + `RESTORE` cycles leave orphan core
directories and stale replica entries in SolrCloud's ZooKeeper state. Zombie
replicas with a "higher term" keep winning elections, so no leader is ever
elected. Restarting containers does not clear it.

**Manual fix.** Do not try to repair individual replicas. Take a clean slate and
rebuild search from the verified local cache:

```sh
command docker compose stop indexer search
sudo find "$DATA_DIR/solrdata" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
command docker compose up -d --no-build search
./setup-musicbrainz "$TOKEN" "$DATA_DIR"
```

The last command bootstraps all 16 collections from `$DATA_DIR/solrdump` and
ends with a full verification. Expect roughly 3-4 hours on this hardware;
the website keeps serving DB-backed pages while search is rebuilt.

**Lesson.** Avoid repeated per-collection `DELETE`+`RESTORE` on a live cluster.
If a collection must be restored, delete it cleanly once and restore once.

---

## 5. `verify-musicbrainz` false failures (release search, Solr queryability)

### 5a. `*:*` returned zero documents

**Symptom.** The verify script's "is Solr queryable" probe returned
`numFound: 0` on collections that clearly had data.

**Root cause.** MusicBrainz's `/select` handler enforces
`defType=dismax` as a request-handler invariant; a bare `*:*` is parsed as a
term match over the query fields and returns 0 by design.

**Manual check.** Use the ping endpoint instead:

```sh
command docker compose exec -T search curl -sS \
  'http://localhost:8983/solr/artist/admin/ping?wt=json' | jq -r '.status'
```

**Permanent fix.** `require_search_queries` pings every collection and asserts
`.status == "OK"`; actual data presence is asserted separately by the full
scope's artist search. Commit: `97db974` *feat: comprehensive deployment
verification gates*.

### 5b. Recent-release search 503 (ghosts and timeouts)

**Symptom.** Verify fails with a 503 on
`/ws/2/release/?query=date:[... TO *]`, or with a 404 on the release lookup that
follows it.

**Root cause.** Two independent things:

1. The app's search client has a hardcoded 5 s timeout
   (`lib/MusicBrainz/Server/Context.pm`: `$lwp->timeout(5)`). Under load or
   after a Solr restart, a search can exceed it and return 503.
2. A restored index can contain "ghosts": releases that were deleted upstream
   after the backup snapshot but whose delete operations have not yet been
   applied by the live-indexing backlog. The lookup then 404s.

**Manual check.**

```sh
# is the search server fast? (warm caches with a couple of repeats)
command docker compose exec -T search curl -sS -o /dev/null -w '%{http_code} %{time_total}s\n' \
  'http://localhost:8983/solr/release/advanced?rows=1&wt=mbjson&start=0&q=date%3A%5B2026-09-01%20TO%20*%5D'
# through the app:
curl -sS -o /dev/null -w '%{http_code}\n' \
  'http://localhost:5000/ws/2/release/dcdba0f4-c979-4947-bfc2-b820406e9cad?fmt=json'
```

A ghost 404 is harmless: it disappears as the live-indexing backlog drains.
The fix for the transient 503 is to warm the cache and retry; the permanent fix
is to keep verify's search requests small.

**Permanent fix.** `require_recent_release_lookup` searches a small candidate
set (limit 5), walks the candidates, accepts the first MBID that resolves
through the app, warns about ghosts, and retries transient 503s three times
before failing. Commit: `97db974` *feat: comprehensive deployment verification
gates* (the candidate walk, transient-503 retry, and app-timeout-aware search
limit are all part of this commit).

---

## 6. Verify failures during replication catch-up (Tier-2 wipe false positive)

**Symptom.** `verify-musicbrainz` fails repeatedly with
`Live indexing is disabled: sir.control.indexing_enabled is 'f'`, the self-heal
counter reaches 3, and the self-heal performs a full Solr wipe and rebuild
(hours of search downtime) even though nothing is broken.

**Root cause.** `LoadReplicationChanges` calls `toggle_search_indexing(0)` for
every packet it imports and re-enables indexing only when the run reaches the
end of the published stream (or a packet limit). A long catch-up therefore holds
`indexing_enabled=0` for its whole duration. The old verify treated that as a
hard failure, and the self-heal escalated it to a destructive rebuild.

**Diagnose.**

```sh
# is a replication run actually in progress?
command docker compose exec -T musicbrainz sh -c \
  'ps -ef | grep "[L]oadReplicationChanges"'
# what does the self-heal think?
tail -20 local/state/self-heal.log
cat local/state/self-heal-consecutive-failures local/state/self-heal-last-wipe
```

**Manual fix.** Do nothing destructive. Let the replication run finish; indexing
is re-enabled automatically at the end. If you want to force it now:

```sh
command docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh
```

**Permanent fix.** `verify-musicbrainz` checks for an active replication run
(`replication_running()`) and downgrades "indexing disabled" to a non-blocking
warning while one is in progress; `scripts/self-heal.sh` waits for the
replication *process* to exit before re-enabling indexing, and defers Tier 2
while a replication run is active. Commit: `a8dedc6` *monitor: treat
indexing-paused-during-replication as normal*.

**Hard lesson (see §11).** Never edit `scripts/self-heal.sh` in place while a
self-heal run is executing it.

---

## 7. Self-heal monitor died silently after a user-manager restart

**Symptom.** No more "deployment healthy" entries in
`local/state/self-heal.log`; the systemd timer is `active` but
`systemctl --user list-timers` shows `NEXT=-`.

**Root cause.** The timer only had `OnBootSec=` and `OnUnitActiveSec=`
(monotonic timers). After `systemctl restart user@1000.service` (e.g. after
adding the user to the `docker` group), the monotonic schedule is lost and
systemd reports `NextElapseUSecMonotonic=infinity`.

**Manual check and fix.**

```sh
systemctl --user show musicbrainz-selfheal.timer \
  -p NextElapseUSecMonotonic -p LastTriggerUSec -p ActiveState -p SubState
systemctl --user restart musicbrainz-selfheal.timer
systemctl --user list-timers --all | grep -i selfheal
```

**Permanent fix.** The timer unit now uses a wall-clock schedule:

```ini
[Timer]
OnCalendar=*:0/30
Persistent=true
```

Commit: `fad0ad1` *self-heal: schedule the timer on a wall clock so it survives
user-manager restarts*. `setup-musicbrainz` rewrites the unit when its content
differs, so future deploys inherit it.

**Mid-run re-arms (2026-10-16).** Stopping the timer is not enough for a
manual rebuild: `setup-musicbrainz` re-installs the self-heal monitor
mid-run, which re-enabled the timer while the rebuild was still loading
archives. The next tick fired, saw the expected mid-rebuild verify failure,
and Tier 2 wiped the already-empty `solrdata` and tried to run its own
`setup-musicbrainz` — blocked by the running setup's lock file ("Another
setup-musicbrainz process is already running"). The wipe was harmless (the
volume was already empty and no collections existed yet) but should never
have started.

**Permanent fix.** Commit `43ee3f1` *self-heal: defer the Tier 2 rebuild while
setup-musicbrainz is running*: Tier 2 defers when a setup run is detected
(`flock` probe of `<data-dir>/setup.lock` plus a process check) or when a
replication run is active, and re-checks both immediately before wiping.
Operational note: for zero interference during a manual rebuild, re-stop the
timer after the "install self-heal monitor" phase appears in the setup log.

---

## 8. Self-heal ran but its docker commands failed (mb-primary)

**Symptom.** On `mb-primary`, every self-heal run logged:

```
Tier 0: enable-sir-indexing failed (sir schema may be absent; ignoring)
Tier 2: could not resolve the solrdata bind-mount device; aborting
```

**Root cause.** The systemd user manager's session had stale supplementary
groups (no `docker` group), so any `docker` command run from the timer failed
with `permission denied ... /var/run/docker.sock`, even though an interactive
ssh session worked fine.

**Diagnose and fix.**

```sh
ssh mb-primary 'getent group docker'                      # user is a member
ssh mb-primary 'systemd-run --user --wait --pipe --quiet /usr/bin/id'   # docker missing here
ssh mb-primary 'sudo systemctl restart user@1000.service'
ssh mb-primary 'systemd-run --user --wait --pipe --quiet docker info --format "{{.ServerVersion}}"'
```

**Permanent fix.** Documented here; the timer fix in §7 also helps. After the
restart the self-heal reports `deployment healthy; no action needed` every
30 minutes.

---

## 9. mb-primary deployment issues (fresh host)

### 9a. setup refused to create bind-mount volumes on a fresh host

**Symptom.**

```
ERROR: volume musicbrainz-docker_dbdump is a plain local Docker volume;
converting it to a bind mount at /media/cloud_storage/musicbrainz/dbdump
would discard its data
```

**Root cause.** The guard added to protect existing data could not distinguish
a *missing* volume from an existing plain local volume, so a brand-new host
could never be deployed.

**Manual fix.** Create the bind-mount volume by hand (repeat for each volume):

```sh
command docker volume create --driver local --opt type=none --opt o=bind \
  --opt device=/media/cloud_storage/musicbrainz/dbdump musicbrainz-docker_dbdump
```

**Permanent fix.** `ensure_bind_volume()` now probes `docker volume inspect`
first: if the volume does not exist it is created as a bind mount; the
conversion guard only applies to volumes that exist without device options.
Commit: `ebd6c77` *setup: create bind-mount volumes on fresh hosts*.

### 9b. `docker: 'compose' is not a docker command.`

**Root cause.** Debian's `docker.io` package installs the compose plugin under
`/usr/libexec/docker/cli-plugins/`, but the CLI in use did not load it; the
user's `~/.docker` was also root-owned.

**Manual fix.**

```sh
ssh mb-primary 'sudo mkdir -p /usr/local/lib/docker/cli-plugins && \
  sudo ln -sf /usr/libexec/docker/cli-plugins/docker-compose \
    /usr/local/lib/docker/cli-plugins/docker-compose'
ssh mb-primary 'sudo chown -R user:user /home/user/.docker'
ssh mb-primary 'docker compose version'
```

### 9c. `jq: command not found` during setup

**Symptom.** `setup-musicbrainz` loops forever in `wait_for_artist_lookup`
even though the app returns valid JSON.

**Manual fix.**

```sh
ssh mb-primary 'sudo apt-get update -qq && sudo apt-get install -y jq'
```

### 9d. PostgreSQL restart loop: `mkdir: cannot create directory '/var/lib/postgresql': Permission denied`

**Root cause.** The copied `pgdata` was owned by uid 988 instead of 999. The
`sudo rsync -aHAX` mapped the source uid by name (localhost's `postgres` is
uid 999) to the target host's `postgres` user (uid 988 on the Pi).

**Manual fix.**

```sh
ssh mb-primary 'sudo chown -R 999:999 /media/cloud_storage/musicbrainz/pgdata'
ssh mb-primary 'docker restart musicbrainz-docker-db-1'
```

For future copies, add `--numeric-ids` to the rsync command.

### 9e. `Another setup-musicbrainz process is already running`

**Root cause.** A killed deploy left an orphaned remote `setup-musicbrainz`
holding the flock on `$DATA_DIR/setup.lock`.

**Manual fix.**

```sh
ssh mb-primary 'ps -ef | grep "[s]etup-musicbrainz"'
ssh mb-primary 'kill <pids>'
ssh mb-primary 'flock -n /media/cloud_storage/musicbrainz/setup.lock -c true && echo LOCK_FREE'
```

### 9f. One pending row blocked mb-primary's verify forever

**Symptom.** `verify --scope full` failed with
`Live indexing cannot make progress: all 1 pending change(s) exhausted their
retry attempts`.

**Root cause.** A single `artist_alias` insert whose indexing expanded into a
release entity with 331,056 dependent rows, exceeding the indexer's
`index_limit` (200,000). The row failed 4 times and was marked exhausted.

**Manual fix.**

```sh
ssh mb-primary 'cd /home/user/src/repos/musicbrainz-docker && docker compose exec -T db \
  psql -U musicbrainz -d musicbrainz_db -c \
  "SELECT seqid, tablename, op, attempts, left(failure_reason,200) FROM sir.pending_data WHERE attempts >= 4"'
# delete the single row (safe: it is one alias index op; the entity is
# re-touched by future edits), or raise index_limit in default/indexer.ini
ssh mb-primary 'cd /home/user/src/repos/musicbrainz-docker && docker compose exec -T db \
  psql -U musicbrainz -d musicbrainz_db -c \
  "DELETE FROM sir.pending_data WHERE seqid = 423224950"'
```

**Permanent fix.** `verify-musicbrainz` now treats the all-exhausted case as a
non-blocking warning instead of a failure (commit: `303ee72` *monitor: warn on
exhausted indexing rows, catch up replication lag*).

### 9g. A large entity refresh kept "stalling" and self-heal kept killing it

**Symptom.** `verify --scope full` failed with `Live indexing is stalled:
processable backlog of 1 pending change(s) did not shrink during 180s`, and
self-heal Tier 0 restarted the indexer every time. The row's `failure_reason`
became `SIR terminated while processing.`

**Root cause.** One `artist_alias` insert expanded to a release-group refresh
of ~299k rows (the artist is effectively "Various Artists"). That takes far
longer than the 180s verify probe, so the backlog never shrank inside the
window; Tier 0 then restarted SIR mid-refresh and incremented the row's
attempt count. The old `index_limit` (200k) would have rejected it outright.

**Fix (2026-12-08).**

- `default/indexer.ini`: `index_limit = 500000` (above the ~299k entity size).
  The rows are IDs only; the batch commit stays at 100 docs.
- `scripts/self-heal.sh`: `indexer_busy()` samples the indexer's CPU and skips
  both the Tier 0 restart and the Tier 2 rebuild while a refresh is actively
  running. A busy indexer is progress, not a wedge.

**Manual escape hatch** if a row really is poisoned: delete it (see 9f); the
entity is re-touched by future edits. Do not lower `index_limit` back to 200k.

---

## 10. Routine runbook

### Check replication freshness

```sh
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -F'|' \
  -c "SELECT current_replication_sequence,
             to_char(last_replication_date AT TIME ZONE 'UTC','MM-DD HH24:MI')
      FROM musicbrainz.replication_control ORDER BY id DESC LIMIT 1"
```

### Force a replication catch-up

```sh
command docker compose exec -d musicbrainz replication.sh
# poll the query above until the sequence stops advancing, then:
command docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh
```

### Check the live-indexing backlog

```sh
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At \
  -c 'SELECT count(*), count(*) FILTER (WHERE attempts >= 4) FROM sir.pending_data'
```

### Wipe and rebuild Solr (search-only downtime, ~3-4 h)

```sh
command docker compose stop indexer search
sudo find "$DATA_DIR/solrdata" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
command docker compose up -d --no-build search
./setup-musicbrainz "$TOKEN" "$DATA_DIR"
```

### Verify

```sh
./verify-musicbrainz --scope full        # everything
./verify-musicbrainz --scope search      # collections + pings only
./verify-musicbrainz --scope replication # sequence, staleness, upstream probe
./verify-musicbrainz --scope indexing    # sir flag + drain progress
```

### Self-heal controls

```sh
systemctl --user list-timers --all | grep -i selfheal
systemctl --user stop musicbrainz-selfheal.timer    # before maintenance
systemctl --user start musicbrainz-selfheal.timer   # after
tail -30 local/state/self-heal.log
cat local/state/self-heal-consecutive-failures local/state/self-heal-last-wipe
```

---

## 11. Operating lessons

1. **Never edit a script in place while a process is running it.** Editing
   `scripts/self-heal.sh` during a self-heal run caused bash to re-read the
   changed file and start a second, unnecessary Solr wipe. Write to a temporary
   file and `mv` it over the original (atomic inode swap) so the running process
   keeps its old copy.
2. **"Indexing disabled" is normal during replication.** A catch-up holds
   `indexing_enabled=0` per packet; do not treat it as a failure while a
   `LoadReplicationChanges` process is alive.
3. **Prefer a clean slate over surgical Solr repairs.** Zombie replicas and
   leader-election deadlocks cannot be fixed by restarting; wipe `solrdata` and
   let setup rebuild from `solrdump`.
4. **The biggest collections need time.** `recording` is ~50 GB compressed and
   takes ~60-80 minutes to restore here; the 1-hour
   `collections.api.async.timeout` override exists for that reason.
5. **The self-heal counter is a tripwire.** Three consecutive failed verifies
   trigger a wipe. If you are doing maintenance, stop the timer first.
6. **mb-primary is a peer, not a replica of localhost.** Each host replicates
   independently from upstream; small differences in sequence are expected.

---

## 12. Upstream bugs found (drafts in `local/bug-reports/`)

- `mb-solr-load-backup-archives.md` — synchronous RESTORE vs the 180 s
  `collections.api.async.timeout`, the `[[ ! status =~ 0 ]]` substring check,
  the `find -delete` race, and RESTORE-into-existing shard-count mismatch.
- `loadreplicationchanges-indexing-flag.md` — indexing can be left disabled
  when a replication run is interrupted; a companion re-enable step is needed.
- `importpatch-signal-kill.md` — `ImportPatch.pm` treats a signal-killed psql
  as success (`$CHILD_ERROR >> 8`) and can leave an empty table.

---

## 13. October 15–16, 2026 — search outage and recovery (recreate race)

**Symptom.** All 11 Solr collections missing; `search` up with an empty
`solrdata` (~948K); the indexer crash-looping on startup (`sir live` pings every
core and exits on the first non-200 — `annotation/admin/ping` → 404); the web
UI's release search returning 503; `verify-musicbrainz --scope full` failing
every 30 minutes for a day (the self-heal failure counter reached 55+).

**What happened.** Self-heal tripped Tier 2 (three failed verifies after a
stalled replication catch-up) and started a rebuild on Oct 15 ~15:27, after
wiping `solrdata`. During that same setup run, `admin/configure` rewrote
`.env` and `local/compose/bind-mounts.yml` (15:31–15:32). The next
`docker compose up -d --no-build db valkey search` then saw changed config
hashes and started recreating `db` + `search` in the middle of the rebuild.
The recreate hit Docker's rename race
(`Error response from daemon: No such container: <hash>_musicbrainz-docker-search-1`)
and setup exited 1 at "prepare Docker runtime". Search came back later with the
already-wiped volume, leaving no collections. (db survived via crash recovery.)

**Manual fix (what was actually done Oct 16).**

1. Stop the self-heal timer before touching anything:
   ```sh
   systemctl --user stop musicbrainz-selfheal.timer
   ```
2. Check nothing is running and no stale lock exists:
   `pgrep -af setup-musicbrainz; ls local/setup.lock` (remove only if stale).
3. Apply pending recreates **explicitly and separately** before the rebuild.
   The reliable oracle for "would be recreated" is:
   ```sh
   command docker compose up -d --no-build --dry-run    # shows Recreate lines
   ```
   then, for each drifted service, one controlled recreate (here:
   `command docker compose up -d --no-build musicbrainz` — clean, no race).
4. Rebuild search from the verified archive cache (~4–5 h):
   ```sh
   ./setup-musicbrainz "$(head -1 local/secrets/metabrainz_access_token)" /media/cloud_storage/musicbrainz
   ```
   It loads `solrdump` archives via `load-backup-archives`, asynchronously
   re-restores any collection that comes back empty, and verifies.
5. After it reports success:
   ```sh
   ./verify-musicbrainz --scope full
   systemctl --user start musicbrainz-selfheal.timer
   ```
   (the timer is also re-enabled automatically by the rebuild command chain).

**Notes / prevention.**

- Never let a config change (any rewrite of `.env` or a compose file) land in
  the same run as a rebuild. Recreate deliberately first, rebuild after.
- `docker compose config --hash` mismatches are not proof; only the dry-run is.
- `setup-musicbrainz` itself rewrites `.env` / bind-mounts on every run, so the
  first `up` of a run may recreate `db` + `search` even during a rebuild.
  Expect a brief PG crash recovery (~2–3 min of
  "FATAL: the database system is starting up") and a Solr core reload
  (~2–7 min); both are normal.
- During Solr reloads the indexer crash-looping is expected and harmless.

**Outcome (2026-10-17).** The rebuild finished on Oct 16 at 19:26 with all 16
Solr collections restored from the local archive cache (no downloads). The only
failing gate was replication freshness; the self-heal Tier-1 catch-up closed the
gap overnight, and `verify-musicbrainz --scope full` went green on Oct 17
(sequence 189807, upstream within 24 packets). Remaining lines are the expected
non-blocking ones: the 1 stale release entry (lookup 404, self-heals) and live
indexing paused while the catch-up runs.

---

## 14. Refreshing the deployments (idempotent redeploy)

**Upstream check.** Our `master` sits directly on upstream's tip; upstream
release upgrades are picked up by rebasing our 12-commit series:

```sh
git fetch upstream
git rebase upstream/master      # our commits apply on top of the new release
```

(As of 2026-10-16, upstream master == our base `7536deb`; nothing to rebase.)

**Deploy to mb-primary** (after any repo change):

```sh
./deploy-musicbrainz mb-primary /home/user/src/repos/musicbrainz-docker \
  "$(head -1 local/secrets/metabrainz_access_token)" /media/cloud_storage/musicbrainz
```

- Pass the **absolute path** — `deploy-musicbrainz` does not expand `~`
  (`'~/...'` fails with `rsync mkdir ... No such file or directory`).
- It rsyncs the repo (excludes `.git/`, `local/`, data dirs; ships `handoff.md`
  and `debug-log.md`) and runs `setup-musicbrainz` on the target.
- Every setup run recomputes `.env`'s `COMPOSE_FILE` for that host
  (mb-primary adds `compose/db-own-build.yml` because arm64 has no prebuilt db image);
  the rsync of `.env` is therefore harmless.

**Idempotency guarantees (no big re-downloads).** With the existing data root
in place, setup:

- skips the database import (`pgdata` exists → "Live data mode");
- skips Solr archive downloads (`solrdump` present) and only re-restores
  empty collections;
- leaves replication to continue from the live sequence (no reseed).

Watch the log for the skip lines and for `Compose files configured:` to confirm
the per-host list. After a deploy, run `./verify-musicbrainz --scope full` on
the target.

**Verified (mb-primary refresh, 2026-10-17).** The redeploy ran exactly this way:
setup logged "Live data mode: pgdata=1, mqdata=1, solrdata=1" (no import, no
re-seeding), rebuilt only the arm64 PostgreSQL image, recomputed mb-primary's 7-file
`COMPOSE_FILE`, left `db`/`search`/`valkey` running (only the web container was
recreated), and the final `verify --scope full` passed (replication 16h old
within the 30h window, upstream probe OK; sole warning: "3 pending change(s)
exhausted their retry attempts", non-blocking). No re-downloads of any kind.

# MusicBrainz mirror — operations handoff

**Prepared:** 2026-10-16 · **Companion docs:** `debug-log.md` (incident & repair log — read it), `README.md`, `docs/` in this repo.

You are taking over the MusicBrainz mirror deployment that runs this repository:

| Host | Role | SSH | Repo path | Data root |
|---|---|---|---|---|
| `pi1` | **Primary mirror** (Raspberry Pi 5) | `ssh pi1` (passwordless, sudo works) | `~/src/repos/musicbrainz-docker` — **no git checkout**, deployed by rsync | `/media/cloud_storage/musicbrainz` |
| `standby` | Standby (replication + search) | `ssh standby` | `~/src/repos/musicbrainz-docker` | `/media/cloud_storage/musicbrainz` |
| `guava` / `localhost` | **Development workstation — not a mirror** | local `user` | `/home/user/src/repos/musicbrainz-docker` | none |

`pi1` runs the five containers (`db`, `search`, `musicbrainz`, `indexer`, `valkey`), the replication pipeline, and the self-heal monitoring. It serves the live API/web on port 5000; `vpnctl` publishes `musicbrainz.example.com` to `pi1:5000` with `standby:5000` as the upstream backup. Local apps such as `music-recommender` consume `/ws/2` from it.

> **Do not run this stack on `guava`/`studio`.** It is a development machine. Production belongs on `pi1`, `standby`, `nuc`, or `media`. If a stack or self-heal timer is found running there, stop it: `systemctl --user disable --now musicbrainz-selfheal.timer` and `docker compose down`.

> **If you only read one thing:** the system monitors and heals itself (a user-level systemd timer runs `verify-musicbrainz` + `scripts/self-heal.sh` every 30 minutes). Your job in steady state is: glance at `local/state/self-heal.log`, run a full verify now and then, and know how to rebuild the search index from backups when it is ever needed (§7). Everything painful we've already lived through is written down in `debug-log.md`.

> **Host naming (2026-12-24):** the primary mirror host formerly documented as `mb-primary` is now **`pi1`** (`192.168.50.155`, mesh `10.13.13.14`). `ssh pi1` works; the `mb-primary` SSH alias is retired. Historical entries below use `pi1` after this rename.

> **Replication egress note (2026-12-24):** home egress to `metabrainz.org:443` TLS-resets (`unexpected eof`) while `proxy3` can reach it. On `pi1`, the musicbrainz container therefore takes `https_proxy`/`HTTPS_PROXY` from `local/compose/replication-proxy.yml` (`http://192.168.50.119:18082`), fed by media `mb-proxy-tunnel.service` (SSH `-L 0.0.0.0:18082:127.0.0.1:18080 proxy3`) and proxy3 `mb-connect-proxy.service` (`mb_connect_proxy.py 18080`). Remove that override if direct upstream TLS recovers.

---

## 0a. Upstream sync automation

`scripts/upstream-sync.sh` keeps this fork rebased on `upstream/master` and, when
the rebase lands cleanly, deploys and verifies. Conflict, dirty worktree, failed
deploy or failed verify all alert and leave the tree untouched.

```sh
./scripts/upstream-sync.sh --dry-run      # what is waiting upstream
./scripts/upstream-sync.sh                # rebase only
./scripts/install-upstream-sync.sh        # daily timer, deploy included
./scripts/install-upstream-sync.sh --no-deploy
```

Deployment config lives in XDG config:
`${XDG_CONFIG_HOME:-~/.config}/musicbrainz-docker/upstream-sync.env`
(`MUSICBRAINZ_SYNC_HOOKSHOT_URL`, `_TARGET`, `_TARGET_DIR`, `_DATA_DIR`,
`_TOKEN_FILE`, `_DEPLOY`). Alerts go to the Matrix hookshot webhook when set
(falling back to desktop `notify` only if unset or delivery fails). The timer
fires at 06:40 UTC, after the replication window; log and lock are under
`${XDG_STATE_HOME:-~/.local/state}/musicbrainz-docker/`.

---

## 1. What the stack is

Standard MusicBrainz mirror architecture (`metabrainz/musicbrainz-docker` fork):

| Service | What it is |
|---|---|
| `db` | PostgreSQL 18 with the full MusicBrainz database (schema 31 era). Updated by replication packets. |
| `search` | Solr 9 (SolrCloud). Holds the 11 standard MusicBrainz search collections (`artist`, `release`, `release-group`, `recording`, `work`, `label`, `event`, `place`*, `annotation`, `cdstub`, `url`). |
| `musicbrainz` | The web app (Plack, port 5000) **and** the replication cron (in-container `/etc/cron.d`). |
| `indexer` | The `sir` live-indexing daemon: continuously drains `sir.pending_data` into Solr. |
| `valkey` | Queue/cache backing the above. |

Data flow:

1. **Daily replication (Postgres):** at `03:00 UTC` an in-container cron runs
   `replication.sh` → `carton exec -- /musicbrainz-server/admin/cron/mirror.sh`,
   which downloads and applies MusicBrainz replication packets from metabrainz.org
   (`LoadReplicationChanges` + `ProcessReplicationChanges --dbmirror2`).
   It disables SIR indexing while it runs; `enable-sir-indexing.sh` re-enables it at the end.
   A full run typically takes 1–5 h (longer after downtime).
2. **Live indexing (Solr):** `sir` sees Postgres changes via `sir.pending_data` and updates Solr
   continuously. While replication runs (indexing disabled), the pending queue grows; it drains
   afterwards. Deletions/stale docs are also handled.

Useful nouns: `sir` = the server's Search Index Rebuilder; **backlog** = count of `sir.pending_data`;
**exhausted rows** = pending rows that failed repeatedly (self-heal requeues them).

### Key tables

```sql
-- applied replication state
SELECT current_schema_sequence, current_replication_sequence, last_replication_date
FROM replication_control;
-- live-indexing switch ('f' while a replication run holds it)
SELECT indexing_enabled FROM sir.control;
-- backlog
SELECT count(*) FROM sir.pending_data;
```

Run these with:

```bash
cd ~/src/repos/musicbrainz-docker
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c "<SQL>"
```

(`command docker` only matters in shells where `docker` is aliased to a log-filtering wrapper; plain
`docker compose …` works for everyone else. All compose commands are run **from the repo root** — the
project file list lives in `.env` as `COMPOSE_FILE`.)

### Compose file layering

`COMPOSE_FILE` in `.env` (set by `admin/configure`) layers:

- `docker-compose.yml` — base definition of all services,
- `compose/replication-token.yml` — mounts the replication token as a docker secret,
- `compose/replication-cron.yml` — installs the in-container cron entry,
- `compose/live-indexing-search.yml` — wiring for SIR live indexing,
- `local/compose/bind-mounts.yml` — the data-root bind volumes (host-specific),
- `local/compose/resource-limits.yml` — memory/CPU limits (host-specific),
- `compose/db-own-build.yml` — **pi1 only** (it builds its own db image).

### Volumes / data root

All state lives under the data root via named volumes whose driver is a bind:

```
musicbrainz-docker_pgdata    → /media/cloud_storage/musicbrainz/pgdata     (Postgres)
musicbrainz-docker_solrdata  → /media/cloud_storage/musicbrainz/solrdata   (Solr cloud state + index)
musicbrainz-docker_solrdump  → /media/cloud_storage/musicbrainz/solrdump   (per-collection backup archives, .tar.zst)
musicbrainz-docker_dbdump    → /media/cloud_storage/musicbrainz/dbdump     (full DB dump archives, mbdump*.tar.bz2)
musicbrainz-docker_mqdata    → /media/cloud_storage/musicbrainz/mqdata     (message-queue data)
```

Verify with `docker volume inspect musicbrainz-docker_pgdata`. **`pgdata` + `solrdump` are the backups** —
snapshot those two directories to take a cold backup. `dbdump` holds the base DB archives used to seed a
fresh DB (needed only when rebuilding a host from scratch; the mirrors have been running off replication
since 2026-03).

---

## 2. Repos, branches, deployment

- Repo root (both hosts): fork of `metabrainz/musicbrainz-docker`.
- `master` = upstream `7536deb` *"Upgrade Server to v-2026-09-21.0"* + a **12-commit local series**.
  See `git log --oneline 7536deb..master`. Highlights:
  - verification gates (`97db974`), self-heal service+timer (`6b60570`, `fad0ad1`), self-heal data-dir resolution (`d63c629`),
  - replication/indexing interplay (`ccb4ce9`, `303ee72`, `a8dedc6`), orchestration/setup reliability (`d12f747`, `ebd6c77`, `b45a1cb`), docs (`56e528a`).
- Remotes:
  - `github` → `ssh://git@github.com/microchipster/musicbrainz-docker.git` (fork; **master is pushed and current**),
  - `origin` → `ssh://git@git.underzsea.com:2222/microchipster/musicbrainz-docker.git` (**stale** — decide whether to push or retire),
  - `upstream` → `metabrainz/musicbrainz-docker` (source of server-release upgrades).
- Rollback points: branches `backup/pre-cleanup-de6e226`, `backup/pre-fullsquash-e8a8b80`, `backup/pre-squash-dcc6004`.
- Untracked docs at repo root: `debug-log.md` (incident log), `handoff.md` (this file). Decide whether to commit them or keep them local.
- **`pi1` has no git checkout.** Deploys are done by rsync + remote setup:

```bash
cd ~/src/repos/musicbrainz-docker
./deploy-musicbrainz pi1 ~/src/repos/musicbrainz-docker \
    "$(head -1 local/secrets/metabrainz_access_token)" \
    /media/cloud_storage/musicbrainz
```

`deploy-musicbrainz` rsyncs the repo (excluding data/caches/secrets) and runs `./setup-musicbrainz` on
the target. Environment switches it forwards: `MUSICBRAINZ_ALLOW_BASE_DOWNLOADS`,
`MUSICBRAINZ_ALLOW_SOLR_DOWNLOADS`, `MUSICBRAINZ_ALLOW_PARTIAL_SOLR_BOOTSTRAP`,
`MUSICBRAINZ_ALLOW_POSTGRES_MIGRATION`, `MUSICBRAINZ_USE_HOST_LIVE_DATA`,
`MUSICBRAINZ_DISABLE_LIVE_INDEXING` (see `local/setup.env` for what we set).

---

## 3. Monitoring & self-healing

### `verify-musicbrainz`

```bash
cd ~/src/repos/musicbrainz-docker
./verify-musicbrainz --scope full        # also: search | replication | indexing; --quiet for logs
```

Checks: expected containers running → web homepage + artist canary (`/ws/2` and HTML) → release search →
Solr collection doc counts → replication freshness (**fails if last packet > 30 h old**) → upstream probe
(local may lag metabrainz by ≤ 24 packets) → live-indexing state and backlog → stale release-doc check.
Exit code 0 = healthy.

**Expected non-fatal warnings** (they do not fail the gate):

- `Release index contains N stale entry(ies) for deleted releases (self-heals via the live-indexing backlog)`
- transient `503`/`404` for release search *right after a Solr restart* — cores reload for several minutes
  (see §8); re-run after cores are up.
- "indexing paused during a replication run" is reported as a warning, not a failure (by design, `a8dedc6`).

### Self-heal

Two user-level systemd units, installed/refreshed by `setup-musicbrainz`:

```bash
systemctl --user list-timers musicbrainz-selfheal.timer   # runs every 30 min (OnCalendar=*:0/30, Persistent)
tail -100 ~/src/repos/musicbrainz-docker/local/state/self-heal.log
tail -20  ~/src/repos/musicbrainz-docker/local/state/self-heal-verify.log
```

Every tick runs `verify-musicbrainz --scope full`; on failure the tiers act:

- **Tier 0** — cheap repairs: restart the indexer, re-enable indexing, requeue exhausted `sir` rows.
- **Tier 1** — replication stale: pause indexing, run/await a replication catch-up, re-enable indexing.
- **Tier 2** — search unusable: wipe `solrdata` and rebuild from the `solrdump` archives via
  `setup-musicbrainz` (the same playbook as §7). Safety rails: defers while a replication run is active,
  at most once per day (stamp file), and refuses obviously wrong wipe paths.

**Long runs hold the timer.** While a Tier-1 catch-up is active (up to 4 h,
`MUSICBRAINZ_SELFHEAL_TIER1_MAX_WAIT`), `list-timers` shows a blank *next elapse* and the
half-hour ticks are skipped — that is the one-run-at-a-time design, not a dead monitor.
Watch the active run with `systemctl --user status musicbrainz-selfheal.service`.

Kill switch: `MUSICBRAINZ_AUTO_HEAL=0` in the environment disables automatic action.
Run it manually: `systemctl --user start musicbrainz-selfheal.service` (or `scripts/self-heal.sh`).
State files: `local/state/` — `self-heal-consecutive-failures`, `self-heal-last-wipe`, locks.
**When something looks wrong, read `self-heal.log` first** — it records every decision and action.

---

## 4. Routine operations

### Daily / weekly

Nothing is required daily: replication + live indexing + self-heal are automatic.
Weekly (5 minutes):

```bash
cd ~/src/repos/musicbrainz-docker
./verify-musicbrainz --scope full
tail -50 local/state/self-heal.log
command docker compose ps
df -h /media/cloud_storage /         # keep an eye on both
```

Monthly: check replication lag on both hosts (see §1 SQL), confirm `pi1` passes verify, review the
`debug-log.md` "routine runbook" if anything was unusual, and export a cold snapshot of `pgdata` +
`solrdump` if you have off-host storage.

### Check replication is alive

```bash
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c \
  "SELECT current_replication_sequence, last_replication_date FROM replication_control;"
# expect: a sequence comparable to pi1's, last_replication_date within ~24-30h
```

If it is stale: the self-heal timer will catch it (Tier 1) at the next tick. To force now:
`systemctl --user start musicbrainz-selfheal.service`. A manual catch-up equals what the cron does:

```bash
command docker compose exec -T musicbrainz /usr/local/bin/replication.sh
command docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh
```

(Prefer self-heal or the cron path; a manual `replication.sh` toggles the same flags itself, but only the
pair mirrors the nightly chain exactly.)

### Restarting containers safely

```bash
command docker compose up -d <service>        # recreate/start a service
command docker compose stop <service>
command docker compose logs --tail 100 <service>
```

Caveats: (a) recreating `db` while replication is running kills the run (harmless — next cron / Tier 1
catches up); (b) recreating `search` or `musicbrainz` kills the app for a few minutes (Solr core reload
or webpack asset build); (c) do such changes during the day, **not** right before `03:00 UTC`.

---

## 5. Failure playbooks (quick index)

| Symptom | First look | Playbook |
|---|---|---|
| `verify` fails: `Service is not running: indexer` | `docker compose logs indexer` — `404` on `solr/*/admin/ping`? | Solr has no collections (see next row). |
| Search returns 503 / `collections []` | `docker compose exec -T search curl -s 'http://localhost:8983/solr/admin/collections?action=LIST'` | §7 rebuild. The indexer crash-looping until then is *expected* and harmless. |
| Replication stale (>30 h) | cron in-container; `LoadReplicationChanges` logs in `musicbrainz` logs | self-heal Tier 1; force with `systemctl --user start musicbrainz-selfheal.service`; worst case run the manual catch-up above. |
| Web down / 500s | `docker compose logs --tail 100 musicbrainz` | fresh container? it re-runs the webpack asset build (~1–2 min HTTP 000). After that, check secrets/db. |
| `No such container: <hash>_musicbrainz-docker-<svc>-1` during a recreate | `docker ps -a | grep '_musicbrainz'` | Docker rename race: re-run the same `docker compose up -d <svc>`; it succeeds on retry. |
| Postgres not accepting connections right after a restart | `docker compose logs --tail 30 db` | Crash recovery ("Consistent recovery state has not been yet reached") — wait; "database system is ready to accept connections" then proceed. |
| `pi1` unreachable | — | Primary continues unaffected; fix pi1 when possible; pi1 catches up via replication + its own `solrdump` if a search rebuild is needed. |
| Disk pressure | `df -h /media/cloud_storage` | `solrdump` archives can be regenerated; `docker system prune` for old images; see §6. |

---

## 6. Resource management

The mirror host runs resource limits via `local/compose/resource-limits.yml` (loaded into `COMPOSE_FILE`).

**Legacy localhost profile (archived; no stack runs there):** (12 cores / 30 GiB): `db` 3 G + `shared_buffers=1GB`, `maintenance_work_mem=512MB`,
`wal_compression`, `max_wal_size=16GB`; `search` 5 G with `SOLR_HEAP=1536m` and
`-Dcollections.api.async.timeout=3600000` (1 h — required for large async restores); `musicbrainz` 1.5 G
with `MUSICBRAINZ_SERVER_PROCESSES=4`; `indexer` 1 G; `valkey` 256 M. All with `memswap_limit = mem_limit`.

**pi1** (Pi 5 / 8 GiB, coexists with yacy ~2–3.4 GB): `db` 1 G + `shared_buffers=512MB`; `search` 2 G /
heap 1 g; `musicbrainz` 700 M / 3 workers; `indexer` 500 M; `valkey` 128 M.

Swap: **localhost** uses an 8 G zram device (`/etc/systemd/zram-generator.conf`: `zram0`, `zram-size =
min(ram/2, 8192)`, `zstd`, priority 100) plus an 8 G `/swap.img`; **pi1** has a 4 G zram + an 11 G swapfile.
zram compresses cold pages in RAM — it prevents disk thrash but does not reduce usage.

**pi1 kernel caveat (important):** its memory cgroup controller was disabled by `cgroup_disable=memory`
baked into the Raspberry Pi 5 device tree (`/boot/firmware/bcm2712-rpi-5-b.dtb`). We removed it on
2026-09-22 (backup: `bcm2712-rpi-5-b.dtb.bak-2026-09-22`, edit via `fdtput`), which is what makes the
`mem_limit`s enforceable at all. **Kernel/firmware upgrades regenerate DTBs and can silently reintroduce
it** → after any pi1 kernel update check:

```bash
ssh pi1 'cat /proc/cmdline; cat /sys/fs/cgroup/cgroup.controllers'
# must NOT contain cgroup_disable=memory; controllers must include "memory"
```

and re-apply the DTB edit if needed (see `debug-log.md` §9). Without it, all container limits on pi1 are inert.

**pi1 yacy:** heap is set in `/media/cloud_storage/yacy_search_server/DATA/SETTINGS/yacy.conf`
(`javastart_Xmx=Xmx1500m` as of 2026-12-25), and the separate vpnctl compose
(`~/.local/share/vpnctl/apps/yacy/docker-compose.yml`) limits yacy to 1 CPU and ~3.5 GiB.
`vpnctl-yacy-heal.timer` is active; historical drift to 8 GiB heap was fixed 2026-12-25. If a
future redeploy changes it, update both yacy.conf and the vpnctl compose.

History: localhost tuning (2026-09) took the host from ~23 Gi used to ~19 Gi; old `/tmp` artifacts were
archived to `/var/tmp/tmp-archive-2026-09-21/` (deletable).

---

## 7. Search-index rebuild (the big playbook)

Needed when Solr collections are missing/empty (e.g. after an aborted rebuild) — this is exactly what
self-heal Tier 2 automates. Manual version:

```bash
cd ~/src/repos/musicbrainz-docker
systemctl --user stop musicbrainz-selfheal.timer        # avoid concurrent action

# 1. wipe the Solr state (kills collections; backups in solrdump are untouched)
command docker compose stop indexer search
sudo find /media/cloud_storage/musicbrainz/solrdata -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# 2. start Solr (empty) and run the setup rebuild
command docker compose up -d --no-build search
./setup-musicbrainz "$(head -1 local/secrets/metabrainz_access_token)" \
                    /media/cloud_storage/musicbrainz \
    | tee local/state/manual-rebuild-$(date +%F).log

# 3. when it finishes (~2–5 h), verify
./verify-musicbrainz --scope full
systemctl --user start musicbrainz-selfheal.timer
```

**Note (2026-10-16):** the timer stop above doesn't stick — `setup-musicbrainz` re-installs the
self-heal monitor mid-run, and the timer can fire within ~30 min of launch (verify then fails until the
rebuild finishes). Since `43ee3f1`, Tier 2 refuses to wipe or rebuild while a setup run (or a
replication run) is active, so a re-armed timer can't collide with a rebuild — but for zero
interference, re-stop the timer after the "install self-heal monitor" phase appears.

How the rebuild works: `setup-musicbrainz` stops the indexer, then loads the per-collection archives from
`solrdata`'s `backups` staging area (`solrdump` → `tar.zst` per collection) into Solr. Large collections
(`recording` is ~50 GB) exceed Solr's default sync timeout, so the code issues **async RESTORE** and polls
`REQUESTSTATUS` by `requestid`, trusting `numDocs` over task state — the 1 h
`-Dcollections.api.async.timeout=3600000` in `resource-limits.yml` exists for this. Empty collections are
deleted and re-restored asynchronously; a fresh host fetches archives from metabrainz
(`MUSICBRAINZ_ALLOW_SOLR_DOWNLOADS`, `MUSICBRAINZ_ALLOW_PARTIAL_SOLR_BOOTSTRAP` in `local/setup.env`).

Afterwards the indexer restarts and drains the `sir` backlog; search consistency converges over the next
hours (expect a few "stale release" warnings meanwhile).

If the archives are stale/older than the DB, that is fine: live indexing catches the index up.

---

## 8. Known issues & lessons (hard-won)

1. **After ANY Solr restart/recreate, every core reloads** (~2–7 min: MMap reopen + PeerSync). During
   that window the web app returns transient 503/500 and the **indexer crash-loops harmlessly** — `sir`
   pings every core at startup and exits on the first non-200; docker retries until all cores answer.
   Don't "fix" it; wait for cores, then verify. (This is exactly why verify has transient-503 handling.)
2. **Docker recreate race:** occasionally a recreate fails with
   `Error response from daemon: No such container: <hash>_musicbrainz-docker-<svc>-1`
   (stale renamed container during rename). Just re-run the same compose command.
3. **Compose recreates on config change.** Editing `COMPOSE_FILE`/`local/compose/*.yml` (or re-running
   `admin/configure`, which the setup does) makes the next `docker compose up` recreate affected
   containers. `docker compose up --dry-run` **under-reported a recreate once** (2026-10-16) — for
   critical changes verify with `docker compose config --hash <svc>` vs the container's
   `com.docker.compose.config-hash` label, and do it in a maintenance window.
4. **Never edit a script in place while a process is executing it** (use a temp file + `mv`). This exact
   mistake once caused a destructive self-heal wipe mid-run.
5. The `musicbrainz` container **re-runs the webpack asset build on every fresh container** (~1–2 min of
   HTTP 000) — normal.
6. **Postgres crash recovery** after an unclean stop/restart shows
   `FATAL: the database system is not yet accepting connections / Consistent recovery state has not been
   yet reached` for a few minutes — wait for `database system is ready to accept connections`.
7. `load-backup-archives` has upstream bugs (sync restore vs timeouts, status-check races) — worked around
   in this repo's setup code; see `debug-log.md` §2 and the drafts in `local/bug-reports/`.
8. **Don't run big things in parallel with the nightly replication** (03:00 UTC onward). The DB will
   still be consistent but everything takes longer.
9. Time zones: containers run **UTC**; localhost host clock is **PDT (UTC-7)**; pi1 host clock is
   **BST (UTC+1)**. Logs mix these — convert before comparing timestamps.
10. **The self-heal timer re-arms itself during a manual rebuild.** `setup-musicbrainz` re-installs the
    monitor mid-run, so the timer fires again and verify legitimately fails until the rebuild finishes.
    Since `43ee3f1`, Tier 2 defers while a setup or replication run is active, so this is safe — but
    re-stop the timer after the "install self-heal monitor" phase for zero interference.

---

## 9. Incident history (why this repo has 12 extra commits)

Everything below is written up with exact commands in **`debug-log.md`** (14 sections). One-line versions:

1. Live indexing silently stopped consuming changes (36 M-row backlog) → the `enable-sir-indexing.sh` chain + requeue.
2. Solr bootstrap left the largest collections empty (upstream `load-backup-archives` bugs) → async re-restore code in `setup-musicbrainz`.
3. RESTORE refused when shard layout differed → delete the empty collection before restoring.
4. SolrCloud leader-election thrash after unclean state → clean-slate rebuild procedure.
5. `verify` false failures (`*:*` dismax queries, release "ghosts", app-side 5 s timeout) → the current gate semantics.
6. Tier-2 false positive during replication catch-up → `replication_running()` guard (`a8dedc6`).
7. Self-heal timer silently died after a user-manager restart → `OnCalendar` wall-clock schedule (`fad0ad1`).
8. pi1 self-heal hit `docker: permission denied` → `systemctl --user restart` after docker group changes.
9. pi1 deployment fixes (fresh-host volumes, compose plugin, `jq`, pgdata ownership, stale setup lock).
10. **2026-10-15:** a Tier-2 rebuild aborted mid-stream on the docker rename race, leaving Solr empty;
    replicated here as the "recover now" rebuild that completed during this handoff. Lesson recorded:
    don't change compose config right before a rebuild.
11. **2026-10-16:** the re-armed timer fired mid-rebuild; Tier 2 wiped the (already empty) Solr state
    before being blocked from its own rebuild by the setup lock → Tier 2 now defers while a setup run
    is active (`43ee3f1`).
12. **2026-10-17:** the "recover now" rebuild completed — all 16 Solr collections restored from the
    local archive cache (no downloads). The only remaining gate was replication freshness, which the
    Tier-1 catch-up closed overnight → `verify --scope full` went green (sequence 189807; upstream
    within 24 packets; the catch-up continues toward the tip in the background).

---

## 10. Handover checklist

- [ ] SSH access to both hosts (pi1 passwordless + sudo), local `user` account on the primary.
- [ ] Transfer `local/secrets/metabrainz_access_token` (mirror replication token) **securely**; same token on pi1. Treat it like a password.
- [ ] GitHub access to `microchipster/musicbrainz-docker` fork (or create your own fork and push there); decide the fate of `origin` (git.underzsea.com).
- [ ] Access to the deployment manager (vpnctl) that owns pi1's auxiliary services (yacy etc.).
- [ ] Read `debug-log.md` §10 (routine runbook) and §11 (operating lessons) once, end to end.
- [ ] Confirm both hosts pass `./verify-musicbrainz --scope full`.
- [ ] Snapshot `pgdata` + `solrdump` to your own backup storage once.
- [ ] Pending chores: re-check the pi1 DTB after kernel upgrades; decide whether `debug-log.md`/`handoff.md` get committed; optionally delete `/var/tmp/tmp-archive-2026-09-21`.
- [x] pi1 yacy heap in vpnctl config (done 2026-12-25: 1 CPU / 3.5 GiB container, `-Xmx1500m`; heal timer active). pi1 rebooted overnight 2026-12-24/25 under memory pressure; persistent journald enabled (128M); temp ~79 °C with soft-temp-limit flag seen — check cooling if it recurs.

## 11. Cheat sheet

```bash
cd ~/src/repos/musicbrainz-docker

# health
./verify-musicbrainz --scope full
command docker compose ps
tail -80 local/state/self-heal.log
systemctl --user list-timers musicbrainz-selfheal.timer

# data checks
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c \
  "SELECT current_replication_sequence, last_replication_date FROM replication_control"
command docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c \
  "SELECT count(*) FROM sir.pending_data"
command docker compose exec -T search curl -s 'http://localhost:8983/solr/admin/collections?action=LIST'

# self-heal
systemctl --user start musicbrainz-selfheal.timer|service   # enable / trigger
systemctl --user stop  musicbrainz-selfheal.timer           # during manual work

# logs
command docker compose logs --tail 100 musicbrainz|indexer|search|db

# deploy to pi1
./deploy-musicbrainz pi1 ~/src/repos/musicbrainz-docker "$(head -1 local/secrets/metabrainz_access_token)" /media/cloud_storage/musicbrainz
```

Welcome aboard — the machines are well-behaved once you know their habits. Read `debug-log.md`; it is
long because we paid for it, so you don't have to.

## 2026-11-20: valkey MISCONF was the wedge, not the crawler

Site unresponsive (zero log lines from 13:33, `/ws/2` timing out at 10 s from the
host and inside the container) while Solr answered `q=*:*` in 0.3 s and
`pg_stat_activity` was idle. The log carried:

```
[error] Caught exception in engine "[set] MISCONF Valkey is configured to save
RDB snapshots, but it's currently unable to persist to disk..."
```

`valkey` was pinned at exactly `mem_limit: 128m`, so the RDB fork never had
room and every cache write threw; workers blocked on the cache rather than the
DB. It is a pure cache, so `local/compose/resource-limits.pi1.yml` now gives it
384m, `--save ""` and `allkeys-lru` at 256m. The musicbrainz web cap went
1536m -> 2560m for the same reason four workers were already over the old limit
(`search` gives back 0.5 G; Solr sits at 1.3 G of 3 G).

Verified immediately after: `/` on 5000 returns 200 on both attempts,
`used_memory` 957 K of 256 M, policy `allkeys-lru`.

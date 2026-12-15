# MusicBrainz for music-recommender — consumer contract and handoff

**Written:** 2026-12-08 · **Companion docs:** `handoff.md` (stack operations),
`debug-log.md` (incidents and repairs), `README.md`, `TROUBLESHOOTING.md`.

This document is the narrow slice the `music-recommender` project depends on.
The broader mirror runbook lives in `handoff.md`; read that for replication,
Solr rebuilds, and self-heal. This file tells you what the consumer calls, what
"healthy" means to it, and what must not change without coordination.

## 1. Current deployment reality

The old `handoff.md` describes two mirrors (`localhost` primary, `mb-primary` backup).
As of **2026-12-08** the stack runs on **mb-primary only**:

| Host | SSH | Role | Data root |
|---|---|---|---|
| `mb-primary` (192.0.2.155, mesh 192.0.2.x) | `ssh mb-primary` | Live mirror: DB + web + Solr + indexer | `/media/cloud_storage/musicbrainz` |
| `guava` / `localhost` | local | **Stack not deployed** — no `musicbrainz-docker` containers and no `/media/cloud_storage` | — |

The repo on `guava` still contains the automation and the old host-specific
compose files. If you rebuild the primary on `guava`, re-check the bind-mount
paths in `local/compose/bind-mounts.yml` first; they assume a data root that no
longer exists there.

**Current verified state (2026-12-08 ~08:40 local / 15:40 UTC):**

- `./verify-musicbrainz --scope full` on mb-primary: **passes**.
- Replication sequence **191087**, ingested `2026-12-08T03:01:09Z` (age ≈ 13 h,
  window 30 h). Upstream probe OK (upstream packet 191111 not published yet).
- Search, artist lookup, artist search, and recent release search all answer.
- One expected warning: `all 1 pending change(s) exhausted their retry attempts;
  inspect sir.pending_data` — a single poisoned SIR row, not a stalled indexer.
  Self-heal Tier 0 normally requeues it; if it persists, inspect that row before
  wiping anything.

## 2. What music-recommender calls

Config lives in `~/.config/music-recommender/config.toml` on `media`
(`client-laptop`, 192.0.2.119). Current ordering:

```toml
musicbrainz_base_urls = [
  "http://192.0.2.155:5000/ws/2",   # mb-primary LAN
  "http://192.0.2.70:5000/ws/2",    # standby mirror
  "http://192.0.2.14:5000/ws/2",      # mesh
  "http://192.0.2.16:5000/ws/2",      # mesh
  "https://musicbrainz.org/ws/2",      # public fallback
]
musicbrainz_user_agent = "music-recommender/0.1.0 (local development contact: test@fastmail.com)"
musicbrainz_min_interval_ms = 1100       # public musicbrainz.org
musicbrainz_local_min_interval_ms = 50  # any other host (ours)
musicbrainz_max_retries = 3
musicbrainz_cache_ttl_secs = 604800      # 7 days
```

Contract points:

- **Base path must stay `/ws/2`.** The client appends `/artist/...`,
  `/release/...`, `/release-group/...`, `?fmt=json&query=...`. If you serve the
  mirror behind a path prefix or a different port, update the consumer config,
  not the client code.
- **No authentication** on LAN/mesh. The app sends a descriptive User-Agent and
  expects plain HTTP 200/404. A 401/403 is treated as an outage (short retry),
  not as "artist not found".
- **Pacing:** 1,100 ms between calls to `musicbrainz.org`, 50 ms to every other
  host. A local mirror is expected to absorb ~20 req/s from this consumer; if
  that is too much, tell the consumer side rather than silently rate-limiting
  with 429s (the client backs off, but enrichment slows down).
- **Cache:** responses are cached 7 days keyed by URL; `musicbrainz_last_checked_at`
  on `artists` records enrichment recency. A mirror rebuild does not invalidate
  the app cache.
- **Cover art is not served by MusicBrainz.** The app uses
  `https://coverartarchive.org` directly (`DEFAULT_COVER_ART_ARCHIVE_URL`).
  Mirroring CAA is out of scope for this stack.
- **Owned-dependency rule:** MusicBrainz is an owned service. An unreachable
  mirror (`Err`) must leave the artist eligible for a short retry; only an
  answering service that returns an empty result may mark a long negative.
  Do not change 404/empty semantics without coordinating: the consumer relies on
  "not found" and "could not ask" being different outcomes.

Expected failure behavior when mb-primary is down: the client tries the next base URL
(standby, mesh, public), then backs off/retries. It does not disable the artist.
`music-recommender musicbrainz-health` reports the endpoint state; scheduled
`ingest-all` tolerates mirror outages and continues enrichment next run.

## 3. Verify and monitor

From the repo root on mb-primary:

```bash
cd ~/src/repos/musicbrainz-docker
./verify-musicbrainz --scope full        # 0 = healthy; also: search | replication | indexing
tail -50 local/state/self-heal.log        # decisions/actions of the 30-min timer
systemctl --user list-timers musicbrainz-selfheal.timer
```

Non-fatal warnings you should expect:

- stale release docs (live indexing catches up),
- `503`/`404` for release search for a few minutes after a Solr restart,
- "indexing paused during a replication run" while the daily job runs,
- the single exhausted SIR row noted above.

A **failing** verify means: check containers, then `self-heal.log`, then the
playbooks in `handoff.md` §5. Do not wipe `solrdata` by hand without reading §7
and confirming `solrdump` is intact.

## 3a. Memory shape on this box

mb-primary is 8 GB and also hosts crawl4ai and the recommender's other neighbours.
Unlimited JVMs grew until the kernel had ~300 MB left, at which point crawl4ai
refused crawls ("Memory at 96 %") and scrapers failed host-wide (2026-12-15).

The limits live in `docker-compose.pi.yml` (4.75 GB total: db 1g, musicbrainz
1536m, indexer 1g with `-Xmx640m`, search 1536m with a 1g heap, valkey 256m),
so always bring the stack up with both files:

```bash
command docker compose -f docker-compose.yml -f docker-compose.pi.yml up -d
./verify-musicbrainz --scope search
```

`MUSICBRAINZ_SOLR_HEAP` (default 2g, 1g here) is the knob if Search gets slow.
Changing it needs `--force-recreate search`.

## 4. Restart playbook (the one that bit us)

**2026-12-08:** the MB web container had been wedged for ~3 days. The DB was at
99 % CPU and the log stream was corrupt; `verify` failed while replication was
otherwise fresh. `docker restart musicbrainz-docker-musicbrainz-1` brought the
site back (200 in ~3.6 s locally, 22 ms from `media`). No data loss.

Order of operations for a wedged web tier:

```bash
command docker compose ps
command docker compose logs --tail 200 musicbrainz
command docker compose restart musicbrainz        # first, cheap
# if it stays down:
command docker compose up -d --no-build musicbrainz
./verify-musicbrainz --scope search
```

Prefer restarting **during the day**, not before `03:00 UTC` (replication cron).
Recreating `db` while replication runs is harmless to data but kills that run;
next cron or self-heal Tier 1 catches up.

## 5. mb-primary sizing (why the limits look odd)

mb-primary is a Pi 5 with 8 GiB shared with yacy and kiwix. The profile in
`local/compose/resource-limits.mb-primary.yml` is tuned for cache residency, not just
caps:

- `db` 2 GiB, `shared_buffers=1GB`, low block-IO weight (DB wins contested NVMe),
- `search` 2,560 MiB, `SOLR_HEAP=1g`, 1 h async restore timeout,
- `musicbrainz` 2,560 MiB, 4 Starlet workers (4 × ~400 MB; 6 workers were
  OOM-killed, 3 workers stalled under crawler IO),
- `indexer` 768 MiB (500 MiB OOM-killed SIR workers silently),
- `valkey` 384 MiB / `maxmemory 256mb`, snapshots off (it is a pure cache).

Do not lower these without reproducing the failure modes in `debug-log.md`
(§9 for the cgroup caveat: a kernel/DTB upgrade can silently disable the memory
controller and make every limit inert).

## 6. Replication and indexing invariants

The consumer only sees search results, but stale search is silent. Keep these
true:

```sql
-- replication freshness (window 30 h)
SELECT current_schema_sequence, current_replication_sequence, last_replication_date
FROM replication_control;

-- live indexing enabled and backlog
SELECT indexing_enabled FROM sir.control;
SELECT count(*) FROM sir.pending_data;
```

- Daily replication at `03:00 UTC` via the in-container cron.
- `sir` drains `sir.pending_data` into Solr continuously; it is paused during
  replication and re-enabled by `enable-sir-indexing.sh`.
- If replication is stale, let self-heal Tier 1 run, or force:
  `systemctl --user start musicbrainz-selfheal.service`.
- If search is unusable, rebuild per `handoff.md` §7; self-heal Tier 2 automates
  the same flow, guarded against concurrent replication/setup.

## 7. Deployment notes

- mb-primary has **no git checkout**; it is deployed by rsync:

  ```bash
  ./deploy-musicbrainz mb-primary ~/src/repos/musicbrainz-docker \
      "$(head -1 local/secrets/metabrainz_access_token)" \
      /media/cloud_storage/musicbrainz
  ```

- `COMPOSE_FILE` in `.env` layers base + replication + live indexing +
  `local/compose/bind-mounts.yml` + `local/compose/resource-limits*.yml`. Run
  compose commands from the repo root.
- State lives under `/media/cloud_storage/musicbrainz`: `pgdata`, `solrdata`,
  `solrdump`, `dbdump`, `mqdata`. `pgdata` + `solrdump` are the cold backup.
- Secrets: `local/secrets/metabrainz_access_token` (replication token) and the
  search secrets. Never copy them into the music-recommender repo.

## 8. Open items on this handoff

1. **Primary is decided: `mb-primary`.** `handoff.md` now documents mb-primary as the only
   production mirror; `guava`/`studio` is a development workstation and must not
   run the stack or its self-heal timer (the stale timer there was disabled on
   2026-12-08). `vpnctl` publishes `musicbrainz.example.com` to mb-primary:5000 with
   standby:5000 as the upstream backup.
2. **Large-entity refresh.** `index_limit` is now 500k (release-group is ~299k)
   and self-heal skips restarts while the indexer is busy. Watch
   `sir.pending_data` after alias edits to "Various Artists"-class artists; a
   full release-group refresh is expected to run tens of minutes.
   **2026-12-09 outcome:** the ~299k-row release-group refresh drained;
   `sir.pending_data` is 0 and the indexer is idle. Solr has artist 3.06M and
   release-group 480k docs. A direct `GET /solr/artist/select?q=*:*&rows=0`
   reported `numFound=0` while the web API answered normally: that is an
   alias/core-name artifact, not an empty index. Use
   `/solr/admin/cores?action=STATUS` (the `artist_shard1*` cores) or the web API
   for verification; do not restart Solr on the direct-core result alone.
3. **Representative search canary.** `verify` checks artist + recent release;
   consider adding a genre/various-artists lookup that the recommender actually
   uses for enrichment, so a partial index failure is caught.
4. **Rate-limit visibility.** If a future proxy adds 429s, tell the consumer:
   the client treats repeated 429s as an outage and will fall through to the
   public API, which is slower and rate-limited.
5. **Cover art.** CAA is not mirrored; if egress to `coverartarchive.org` is ever
   restricted, artwork coverage (already 63.6 % for artists) drops. That is a
   consumer-side dependency, not this stack's.

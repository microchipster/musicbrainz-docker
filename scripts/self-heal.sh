#!/usr/bin/env bash
# Description: Scheduled self-healing for a musicbrainz-docker mirror deployment.
#
# Runs `verify-musicbrainz --scope full` on a timer. When verification fails,
# applies escalating, idempotent remedies:
#   Tier 0 (always, safe)  restart the live indexer, re-enable sir indexing,
#                          requeue pending rows that exhausted their retries.
#   Tier 1 (stale mirror)  pause the indexer, run a replication catch-up,
#                          re-enable indexing, resume the indexer.
#   Tier 2 (persistent,    the proven clean-slate playbook: wipe the Solr data
#          rare)           directory and rebuild search from the verified local
#                          backup cache via ./setup-musicbrainz. The wipe clears
#                          lost ZooKeeper coordination state, not source data.
# Tier 2 only runs after 3 consecutive failed verifications, at most once
# per day, and never while a setup-musicbrainz or replication run is active.
# Set MUSICBRAINZ_AUTO_HEAL=0 to disable all healing actions.

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

STATE_DIR="$REPO_DIR/local/state"
LOG_FILE="${MUSICBRAINZ_SELFHEAL_LOG:-$STATE_DIR/self-heal.log}"
LOCK_FILE="$STATE_DIR/self-heal.lock"
FAIL_COUNTER="$STATE_DIR/self-heal-consecutive-failures"
WIPE_STAMP="$STATE_DIR/self-heal-last-wipe"
VERIFY_LOG="$STATE_DIR/self-heal-verify.log"

TIER2_AFTER_FAILURES="${MUSICBRAINZ_SELFHEAL_TIER2_AFTER_FAILURES:-3}"
TIER1_MAX_WAIT="${MUSICBRAINZ_SELFHEAL_TIER1_MAX_WAIT:-14400}"

COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(basename "$REPO_DIR")}"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE"; }

solrdata_dir() {
  docker volume inspect -f '{{ index .Options "device" }}' "${COMPOSE_PROJECT_NAME}_solrdata" 2> /dev/null
}

data_dir() {
  local recorded
  recorded="$(cat "$STATE_DIR/data-dir" 2> /dev/null)"
  if [ -n "$recorded" ] && [ -d "$recorded" ]; then
    printf '%s\n' "$recorded"
  else
    printf '%s\n' "$(dirname "$(realpath -m "$(solrdata_dir)")")"
  fi
}

pause_indexer() { docker compose stop indexer > /dev/null 2>&1 || :; }

resume_indexer() { docker compose up -d --no-build indexer > /dev/null 2>&1 || :; }

indexer_busy() {
  # A large entity refresh (e.g. a release-group expansion over ~300k rows)
  # can take much longer than the 180s verify probe. Restarting it resets the
  # work and increments the row's attempt count, so "backlog did not shrink
  # during the probe" is not by itself a wedge. Treat sustained indexer CPU
  # as progress.
  local container cpu
  container="$(docker compose ps -q indexer 2> /dev/null)" || return 1
  [ -n "$container" ] || return 1
  docker stats --no-stream --format '{{.CPUPerc}}' "$container" > /dev/null 2>&1 || return 1
  cpu="$(docker stats --no-stream --format '{{.CPUPerc}}' "$container" 2> /dev/null | tr -d '%')"
  case "$cpu" in
    ''|*[!0-9.]*) return 1 ;;
  esac
  awk -v cpu="$cpu" 'BEGIN { exit !(cpu + 0 >= 20) }'
}

tier0_restart_indexing() {
  if indexer_busy; then
    log "Tier 0: indexer is actively processing a backlog; not restarting"
    return 0
  fi
  log "Tier 0: restarting live indexing"
  resume_indexer
  # 2026-10-25: `up -d` is a no-op when the container already runs, so a
  # wedged `sir live` process survived 20 Tier-0 cycles (backlog frozen at
  # 1.8M for 16h). A real restart is what clears the wedge.
  docker compose restart indexer > /dev/null 2>&1 || :
  docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh > /dev/null 2>&1 \
    || log "Tier 0: enable-sir-indexing failed (sir schema may be absent; ignoring)"
  if docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c \
    "SELECT to_regclass('sir.pending_data') IS NOT NULL" 2> /dev/null | grep -qx t; then
    printf "UPDATE sir.pending_data SET attempts = 0, last_attempted = NULL WHERE attempts >= 4;\n" \
      | docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -f - > /dev/null 2>&1 \
      && log "Tier 0: requeued exhausted pending rows"
  fi
}

replication_sequence() {
  docker compose exec -T db psql -U musicbrainz -d musicbrainz_db -At -c \
    "SELECT current_replication_sequence FROM musicbrainz.replication_control ORDER BY id DESC LIMIT 1" 2> /dev/null
}

replication_running() {
  docker compose exec -T musicbrainz sh -c 'ps -ef 2> /dev/null | grep -q "[L]oadReplicationChanges"' > /dev/null 2>&1
}

setup_lock_path() {
  printf '%s/setup.lock\n' "$(data_dir)"
}

setup_running() {
  # A running setup-musicbrainz holds an exclusive flock on
  # <data-dir>/setup.lock. Rebuilding (wiping solrdata) underneath a setup run
  # would corrupt it, so either signal meaning "running" defers Tier 2.
  if pgrep -f 'bash [.]/setup-musicbrainz' > /dev/null 2>&1; then
    return 0
  fi
  local lock
  lock="$(setup_lock_path)"
  [ -f "$lock" ] || return 1
  if ! flock -n "$lock" true > /dev/null 2>&1; then
    return 0
  fi
  return 1
}

tier1_catch_up_replication() {
  log "Tier 1: replication is stale; running catch-up with the indexer paused"
  pause_indexer
  docker compose exec -d musicbrainz replication.sh > /dev/null 2>&1 || {
    log "Tier 1: could not start replication.sh"
    resume_indexer
    return
  }

  # Wait for the replication process to exit. The sequence alone is not a
  # completion signal: a large packet can hold it still for many minutes, and
  # treating that as "finished" would re-enable indexing while the run is still
  # toggling it off per packet.
  local current waited=0
  while [ "$waited" -lt "$TIER1_MAX_WAIT" ]; do
    sleep 300
    waited=$((waited + 300))
    if ! replication_running; then
      break
    fi
    current="$(replication_sequence)"
    log "Tier 1: catch-up in progress (sequence ${current:-unknown}, waited ${waited}s)"
  done

  docker compose exec -T musicbrainz /usr/local/bin/enable-sir-indexing.sh > /dev/null 2>&1 || :
  resume_indexer
  log "Tier 1: catch-up finished at sequence $(replication_sequence || echo unknown); indexing re-enabled"
}

tier2_rebuild_search() {
  log "Tier 2: rebuilding Solr from the verified backup cache (search-only downtime, ~3-4h)"

  local solrdata wipe_dir
  # Prefer the data root recorded by setup-musicbrainz: resolving the volume
  # device needs docker socket access, which a systemd user service may lack
  # (docker group membership is not always inherited by the user manager).
  solrdata=""
  if [ -n "$(data_dir)" ] && [ -d "$(data_dir)/solrdata" ]; then
    solrdata="$(data_dir)/solrdata"
  else
    solrdata="$(solrdata_dir)"
  fi
  if [ -z "$solrdata" ] || [ ! -d "$solrdata" ]; then
    log "Tier 2: could not resolve the solrdata bind-mount device (docker socket access or data root?); aborting"
    return
  fi

  if ! sudo -n true 2> /dev/null; then
    log "Tier 2: passwordless sudo unavailable; cannot wipe $solrdata; aborting"
    return
  fi

  if setup_running; then
    log "Tier 2: a setup-musicbrainz run is in progress; aborting to protect it"
    return
  fi
  if replication_running; then
    log "Tier 2: a replication run started; aborting to protect the mirror"
    return
  fi

  docker compose stop indexer search > /dev/null 2>&1 || :
  wipe_dir="$(realpath -m "$solrdata")"
  case "$wipe_dir" in / | /var | /etc | /usr | /home)
    log "Tier 2: refusing to wipe unsafe path $wipe_dir; aborting"
    docker compose up -d --no-build search > /dev/null 2>&1 || :
    return
    ;;
  esac
  if sudo -n find "$wipe_dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +; then
    log "Tier 2: wiped $wipe_dir"
  else
    log "Tier 2: wipe failed; aborting"
    return
  fi
  docker compose up -d --no-build search > /dev/null 2>&1 || :

  local token
  token="$(head -1 "$REPO_DIR/local/secrets/metabrainz_access_token" 2> /dev/null || :)"
  if [ -z "$token" ]; then
    log "Tier 2: replication token missing at local/secrets/metabrainz_access_token; aborting"
    return
  fi

  log "Tier 2: running ./setup-musicbrainz to rebuild and verify search"
  if ./setup-musicbrainz "$token" "$(data_dir)" >> "$LOG_FILE" 2>&1; then
    log "Tier 2: rebuild completed and verified"
    printf '0\n' > "$FAIL_COUNTER"
  else
    log "Tier 2: setup failed; inspect $LOG_FILE"
  fi
  date '+%F' > "$WIPE_STAMP"
}

main() {
  mkdir -p "$STATE_DIR"

  if [ "${MUSICBRAINZ_AUTO_HEAL:-1}" = "0" ]; then
    log "auto-heal disabled (MUSICBRAINZ_AUTO_HEAL=0); nothing to do"
    exit 0
  fi

  exec 9> "$LOCK_FILE"
  if ! flock -n 9; then
    log "another self-heal run is active; skipping"
    exit 0
  fi

  if ./verify-musicbrainz --scope full --quiet > "$VERIFY_LOG" 2>&1; then
    log "deployment healthy; no action needed"
    printf '0\n' > "$FAIL_COUNTER"
    exit 0
  fi

  local failures
  failures="$(( $(cat "$FAIL_COUNTER" 2> /dev/null || echo 0) + 1 ))"
  printf '%s\n' "$failures" > "$FAIL_COUNTER"
  log "verification FAILED (consecutive: $failures); output in $VERIFY_LOG"
  grep -aE 'Verified|Failed|stale|Live indexing|Replication|Solr|None of' "$VERIFY_LOG" | tail -5 | while IFS= read -r line; do log "  verify: $line"; done

  tier0_restart_indexing

  if grep -aqE 'Replication is stale|Replication is behind upstream' "$VERIFY_LOG"; then
    tier1_catch_up_replication
    return
  fi

  if [ "$failures" -ge "$TIER2_AFTER_FAILURES" ]; then
    if indexer_busy; then
      log "Tier 2: indexer is still processing a large refresh; deferring the rebuild"
      return
    fi
    local today last_wipe
    today="$(date '+%F')"
    last_wipe="$(cat "$WIPE_STAMP" 2> /dev/null || echo never)"
    if [ "$last_wipe" = "$today" ]; then
      log "Tier 2: already rebuilt today; waiting for the next window"
      return
    fi
    if replication_running; then
      log "Tier 2: a replication run is in progress; deferring the rebuild"
      return
    fi
    if setup_running; then
      log "Tier 2: a setup-musicbrainz run is in progress; deferring the rebuild"
      return
    fi
    tier2_rebuild_search
  fi
}

main "$@"

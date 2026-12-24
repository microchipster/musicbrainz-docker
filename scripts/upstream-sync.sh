#!/usr/bin/env bash
#
# Follow upstream, rebase our fork onto it, and redeploy when it lands cleanly.
#
# Meant for a timer, not for hands: it refuses to start on a dirty worktree,
# aborts the rebase on conflict, verifies before deploying, and alerts on every
# failure path. Everything it needs is an environment variable, so the same
# script serves another host or another branch.
#
#   MUSICBRAINZ_SYNC_DEPLOY=0   rebase only, never deploy (default 0)
#   MUSICBRAINZ_SYNC_TARGET     ssh target for deploy/verify (default: pi1)
#   MUSICBRAINZ_SYNC_TARGET_DIR repository path on the target
#   MUSICBRAINZ_SYNC_DATA_DIR   data root on the target
#   MUSICBRAINZ_SYNC_TOKEN_FILE file holding the metabrainz access token
#   MUSICBRAINZ_SYNC_BRANCH     branch to keep rebased (default: master)
#   MUSICBRAINZ_SYNC_UPSTREAM   upstream remote (default: upstream)
#   MUSICBRAINZ_SYNC_HOOKSHOT_URL  Matrix hookshot webhook for alerts (config)
#
# Deployment values live in
#   ${XDG_CONFIG_HOME:-~/.config}/musicbrainz-docker/upstream-sync.env
# and state (log, lock) in
#   ${XDG_STATE_HOME:-~/.local/state}/musicbrainz-docker
# Environment variables set on the command line win over the file.
#
#   --dry-run  fetch and report, change nothing
#
set -euo pipefail

cd "$(dirname "$0")/.."

xdg_config="${XDG_CONFIG_HOME:-$HOME/.config}"
xdg_state="${XDG_STATE_HOME:-$HOME/.local/state}"
config_file="${MUSICBRAINZ_SYNC_CONFIG:-$xdg_config/musicbrainz-docker/upstream-sync.env}"
if [ -f "$config_file" ]; then
  # shellcheck disable=SC1090
  set -a
  . "$config_file"
  set +a
fi

upstream="${MUSICBRAINZ_SYNC_UPSTREAM:-upstream}"
branch="${MUSICBRAINZ_SYNC_BRANCH:-master}"
target="${MUSICBRAINZ_SYNC_TARGET:-pi1}"
target_dir="${MUSICBRAINZ_SYNC_TARGET_DIR:-$HOME/src/repos/musicbrainz-docker}"
data_dir="${MUSICBRAINZ_SYNC_DATA_DIR:-/media/cloud_storage/musicbrainz}"
token_file="${MUSICBRAINZ_SYNC_TOKEN_FILE:-$HOME/src/repos/musicbrainz-docker/local/secrets/metabrainz_access_token}"
deploy="${MUSICBRAINZ_SYNC_DEPLOY:-0}"

dry_run=0
[ "${1:-}" = "--dry-run" ] && dry_run=1

state_dir="${MUSICBRAINZ_SYNC_STATE_DIR:-$xdg_state/musicbrainz-docker}"
log="$state_dir/upstream-sync.log"
mkdir -p "$state_dir"

log_line() {
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$log"
}

alert() {
  local urgency="$1"
  shift
  local text="musicbrainz-docker upstream sync: $*"
  log_line "ALERT: $text"
  if [ -n "${MUSICBRAINZ_SYNC_HOOKSHOT_URL:-}" ]; then
    local payload
    payload="$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$text" 2>/dev/null || true)"
    if [ -n "$payload" ] && curl -fsS --max-time 15 -X POST \
        -H 'Content-Type: application/json' --data "$payload" \
        "$MUSICBRAINZ_SYNC_HOOKSHOT_URL" >/dev/null 2>&1; then
      log_line "alert delivered to matrix hookshot"
      return 0
    fi
    log_line "WARNING: matrix hookshot delivery failed"
  fi
  # Desktop notify is only a fallback: nobody reads it overnight.
  if command -v notify >/dev/null 2>&1; then
    notify -u "$urgency" "$text" || true
  fi
}

die() {
  alert critical "$*"
  exit 1
}

exec 9>"$state_dir/upstream-sync.lock"
flock -n 9 || die "another sync is already running"

if [ -n "$(git status --porcelain)" ]; then
  die "worktree is dirty: commit or stash before syncing"
fi

git fetch --prune "$upstream" || die "git fetch from $upstream failed"

behind=$(git rev-list --count "HEAD..$upstream/$branch")
head_rev="$(git rev-parse HEAD)"
deployed_rev_file="$state_dir/deployed-rev"
if [ "$behind" -eq 0 ]; then
  if [ "$deploy" = "1" ] && { [ ! -f "$deployed_rev_file" ] || [ "$(cat "$deployed_rev_file")" != "$head_rev" ]; }; then
    log_line "upstream is current at $(git rev-parse --short HEAD), but the last deploy is unrecorded; deploying"
    if [ "$dry_run" -eq 1 ]; then
      log_line "dry run: deploy pending"
      exit 0
    fi
  else
    log_line "up to date with $upstream/$branch"
    exit 0
  fi
else
  log_line "upstream has $behind new commit(s); rebasing $branch onto $upstream/$branch"
  if [ "$dry_run" -eq 1 ]; then
    git log --oneline "HEAD..$upstream/$branch" | sed 's/^/  /' | tee -a "$log"
    log_line "dry run: not rebasing"
    exit 0
  fi

  if ! git rebase "$upstream/$branch"; then
    git rebase --abort || true
    die "rebase conflicted and was aborted; resolve by hand"
  fi
  log_line "rebase clean at $(git rev-parse --short HEAD)"
fi

# `-O extglob`: two admin upgrade scripts use extglob patterns that plain -n
# cannot parse.
while read -r script; do
  bash -O extglob -n "$script" || die "syntax error in $script after rebase"
done < <(git ls-files '*.sh' 'setup-musicbrainz' 'verify-musicbrainz' 'deploy-musicbrainz')

if [ -f .env ]; then
  docker compose --env-file .env config -q || die "compose config invalid after rebase"
fi

if [ "$deploy" != "1" ]; then
  log_line "rebase only (MUSICBRAINZ_SYNC_DEPLOY=$deploy)"
  exit 0
fi

[ -f "$token_file" ] || die "missing token file $token_file"
log_line "deploying to $target"
if ! ./deploy-musicbrainz "$target" "$target_dir" "$(head -1 "$token_file")" "$data_dir"; then
  die "deploy to $target failed"
fi

log_line "verifying $target"
if ! ssh "$target" "$target_dir/verify-musicbrainz"; then
  die "verification on $target failed after deploy"
fi
printf '%s\n' "$head_rev" > "$deployed_rev_file"
log_line "deployed and verified at $(git rev-parse --short HEAD)"

#!/usr/bin/env bash
#
# Install the upstream sync timer for this checkout.
#
#   scripts/install-upstream-sync.sh [--no-deploy]
#
# Without --no-deploy the timer also runs deploy-musicbrainz and verifies on the
# target; set MUSICBRAINZ_SYNC_* in local/state/upstream-sync.env to change the
# target, paths or token file.
set -euo pipefail

cd "$(dirname "$0")/.."
repo_dir="$(pwd)"
deploy=1
[ "${1:-}" = "--no-deploy" ] && deploy=0

unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$unit_dir"

for src in default/musicbrainz-upstream-sync.service default/musicbrainz-upstream-sync.timer; do
  dst="$unit_dir/$(basename "$src")"
  sed -e "s|@REPO_DIR@|$repo_dir|g" -e "s|@SYNC_DEPLOY@|$deploy|g" "$src" > "$dst"
  echo "installed $dst"
done

systemctl --user daemon-reload
systemctl --user enable --now musicbrainz-upstream-sync.timer
loginctl enable-linger "$USER" 2>/dev/null || true
systemctl --user list-timers musicbrainz-upstream-sync.timer --no-pager

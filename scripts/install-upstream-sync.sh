#!/usr/bin/env bash
#
# Install the upstream sync timer for this checkout.
#
#   scripts/install-upstream-sync.sh [--no-deploy]
#
# Without --no-deploy the timer also runs deploy-musicbrainz and verifies on the
# target. Deployment values (target, paths, token, Matrix hookshot URL) live in
# ${XDG_CONFIG_HOME:-~/.config}/musicbrainz-docker/upstream-sync.env.
set -euo pipefail

cd "$(dirname "$0")/.."
repo_dir="$(pwd)"
deploy=1
[ "${1:-}" = "--no-deploy" ] && deploy=0

xdg_config="${XDG_CONFIG_HOME:-$HOME/.config}"
unit_dir="$xdg_config/systemd/user"
config_dir="$xdg_config/musicbrainz-docker"
mkdir -p "$unit_dir" "$config_dir"

config_file="$config_dir/upstream-sync.env"
if [ ! -f "$config_file" ]; then
  cat > "$config_file" <<'ENV'
# Deployment config for musicbrainz-docker upstream sync.
# Keep secrets out of the repository.
# MUSICBRAINZ_SYNC_HOOKSHOT_URL=https://matrix.example/hookshot/webhooks/webhook/<id>
# MUSICBRAINZ_SYNC_TARGET=mb-primary
# MUSICBRAINZ_SYNC_TARGET_DIR=/home/user/src/repos/musicbrainz-docker
# MUSICBRAINZ_SYNC_DATA_DIR=/media/cloud_storage/musicbrainz
# MUSICBRAINZ_SYNC_TOKEN_FILE=/home/user/src/repos/musicbrainz-docker/local/secrets/metabrainz_access_token
ENV
  chmod 600 "$config_file"
  echo "wrote $config_file (add MUSICBRAINZ_SYNC_HOOKSHOT_URL)"
fi

for src in default/musicbrainz-upstream-sync.service default/musicbrainz-upstream-sync.timer; do
  dst="$unit_dir/$(basename "$src")"
  sed -e "s|@REPO_DIR@|$repo_dir|g" \
      -e "s|@CONFIG_DIR@|$xdg_config|g" \
      -e "s|@SYNC_DEPLOY@|$deploy|g" "$src" > "$dst"
  echo "installed $dst"
done

systemctl --user daemon-reload
systemctl --user enable --now musicbrainz-upstream-sync.timer
loginctl enable-linger "$USER" 2>/dev/null || true
systemctl --user list-timers musicbrainz-upstream-sync.timer --no-pager

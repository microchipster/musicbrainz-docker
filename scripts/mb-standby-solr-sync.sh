#!/usr/bin/env bash
# MusicBrainz Solr standby sync (mb-primary -> standby /media/standby).
#
# Source of truth: musicbrainz-docker/scripts/mb-standby-solr-sync.sh.
# Deployed to the standby host by `deploy-musicbrainz`; scheduled by the
# system unit `mb-standby-solr-sync.{service,timer}` (shipped in
# scripts/systemd/), whose ExecStart runs this repo copy of the script.
#
# Incremental copy of the Solr index; the full quiesced refresh happens at
# promote time, nightly increments keep drift small.
set -uo pipefail
LOG=/var/log/mb-standby-solr-sync.log
exec >> "$LOG" 2>&1
echo "== $(date -u +%FT%TZ) solr standby sync start"
rc=0
rsync -a --delete --info=stats1 --rsync-path="sudo rsync" \
  -e "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
  /media/cloud_storage/musicbrainz/solrdata/ \
  user@192.0.2.70:/media/standby/musicbrainz/solrdata/ || rc=$?
# rsync exit 24 = "some source files vanished" — normal for a live Solr index
# being rewritten while rsync walks it; treat as success (2026-10-29).
if [ "$rc" -eq 24 ]; then
  echo "note: rsync exit 24 (vanished source files) tolerated"
  rc=0
fi
echo "== $(date -u +%FT%TZ) done rc=$rc"
exit "$rc"

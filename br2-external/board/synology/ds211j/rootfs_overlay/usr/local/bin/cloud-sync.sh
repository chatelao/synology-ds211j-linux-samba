#!/bin/sh
# RAM-geschuetzter One-Way Cloud-Sync (Google Drive / Dropbox) fuer 128 MB DS211j
set -eu

export GOMEMLIMIT=48MiB
LOCK="/var/run/rclone.lock"
REMOTE="${1:-gdrive:NAS_Backup}"
BACKUP_DIR="${2:-gdrive:Archiv/$(date +%F)}"

[ -f "$LOCK" ] && exit 0
touch "$LOCK"
trap 'rm -f "$LOCK"' EXIT

/usr/local/bin/rclone sync /srv/data "$REMOTE" \
    --config /etc/rclone.conf \
    --backup-dir "$BACKUP_DIR" \
    --transfers 1 \
    --checkers 2 \
    --buffer-size 0M \
    --use-mmap \
    --fast-list=false \
    --bwlimit 2M \
    --log-file /var/log/rclone.log \
    --log-level NOTICE

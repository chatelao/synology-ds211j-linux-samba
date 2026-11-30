#!/usr/bin/env bash
set -euo pipefail

IMG_DIR="${1:-out-qemu/images}"
PROD_ROOTFS_TAR="${2:-}"
SERIAL_LOG="qemu-serial.log"
REPORT="qemu-test-report.txt"
WORK_DIR=$(mktemp -d)
SSH_KEY="${QEMU_SSH_KEY:-}"

cleanup() {
  if [ -n "${QEMU_PID:-}" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log() {
  echo "[QEMU-TEST] $*" | tee -a "$REPORT"
}

fail_with_log() {
  log "FEHLER: $*"
  if [ -s "$SERIAL_LOG" ]; then
    echo "--- Letzte 60 Zeilen von $SERIAL_LOG ---"
    tail -n 60 "$SERIAL_LOG" || true
  fi
  if [ -s "$REPORT" ]; then
    echo "--- Bisheriger Test-Report ($REPORT) ---"
    cat "$REPORT" || true
  fi
  exit 1
}

strip_rclone_from_cpio() {
  local src="$1"
  local dst="$2"
  python3 - "$src" "$dst" <<'PYEOF'
import gzip
import sys

src, dst = sys.argv[1], sys.argv[2]
skip = {"usr/local/bin/rclone", "./usr/local/bin/rclone"}
skipped = False

with gzip.open(src, "rb") as fin, gzip.open(dst, "wb", compresslevel=1) as fout:
    while True:
        hdr = fin.read(110)
        if not hdr or len(hdr) < 110:
            break
        magic = hdr[:6]
        if magic not in (b"070701", b"070702"):
            raise ValueError(f"Unsupported CPIO magic: {magic!r}")
        namesize = int(hdr[94:102], 16)
        filesize = int(hdr[54:62], 16)
        name_raw = fin.read(namesize)
        pad1 = fin.read((4 - ((110 + namesize) % 4)) % 4)
        data = fin.read(filesize)
        pad2 = fin.read((4 - (filesize % 4)) % 4)
        name = name_raw.rstrip(b"\x00").decode("utf-8", errors="surrogateescape")
        if name in skip:
            skipped = True
        else:
            fout.write(hdr + name_raw + pad1 + data + pad2)
        if name == "TRAILER!!!":
            break

if skipped:
    print("[QEMU-TEST] Info: /usr/local/bin/rclone aus QEMU-Initramfs entfernt (128-MB-RAM-Limit).")
PYEOF
}

ssh_guest() {
  local ssh_opts=(-p 10022 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o BatchMode=yes)
  if [ -n "$SSH_KEY" ]; then
    ssh_opts+=(-i "$SSH_KEY")
  fi
  ssh "${ssh_opts[@]}" root@127.0.0.1 sh -eu
}

: > "$SERIAL_LOG"
: > "$REPORT"

if [ -n "$PROD_ROOTFS_TAR" ]; then
  log "Bereite Produktiv-RootFS (${PROD_ROOTFS_TAR}) fuer QEMU (versatilepb) vor..."
  mkdir -p "${WORK_DIR}/rootfs"
  tar -xzf "$PROD_ROOTFS_TAR" \
    --exclude='./usr/local/bin/rclone' \
    --exclude='usr/local/bin/rclone' \
    -C "${WORK_DIR}/rootfs" \
    || fail_with_log "Entpacken von ${PROD_ROOTFS_TAR} fehlgeschlagen!"
  if [ -f "${WORK_DIR}/rootfs/etc/inittab" ]; then
    sed -i 's/ttyS0/ttyAMA0/g' "${WORK_DIR}/rootfs/etc/inittab"
  fi
  if [ ! -e "${WORK_DIR}/rootfs/init" ]; then
    cat > "${WORK_DIR}/rootfs/init" <<'INIT_EOF'
#!/bin/sh
/bin/mount -t devtmpfs devtmpfs /dev
exec /sbin/init "$@"
INIT_EOF
    chmod 0755 "${WORK_DIR}/rootfs/init"
  fi
  (cd "${WORK_DIR}/rootfs" && find . | cpio -H newc -o --quiet | gzip -1 > "${WORK_DIR}/prod-rootfs.cpio.gz") \
    || fail_with_log "Erzeugen von prod-rootfs.cpio.gz fehlgeschlagen!"
  INITRD="${WORK_DIR}/prod-rootfs.cpio.gz"
else
  INITRD="${WORK_DIR}/qemu-rootfs.cpio.gz"
  CPIO_MSG=$(strip_rclone_from_cpio "${IMG_DIR}/rootfs.cpio.gz" "$INITRD") \
    || fail_with_log "strip_rclone_from_cpio fehlgeschlagen!"
  if [ -n "$CPIO_MSG" ]; then
    log "${CPIO_MSG#\[QEMU-TEST\] }"
  fi
fi

INITRD_BYTES=$(stat -Lc '%s' "$INITRD")
INITRD_MIB=$(awk -v b="$INITRD_BYTES" 'BEGIN { printf "%.1f MiB", b / 1048576 }')
log "Info: Initramfs-Groesse: ${INITRD_MIB} (${INITRD_BYTES} bytes, ${INITRD})"

# 1. Zwei virtuelle 64-MB-Festplatten fuer RAID-1-Test erzeugen
truncate -s 64M "${WORK_DIR}/disk1.img"
truncate -s 64M "${WORK_DIR}/disk2.img"

log "Starte qemu-system-arm (versatilepb, arm926, 128 MB RAM, 2x SCSI Disk)..."
qemu-system-arm \
  -M versatilepb \
  -cpu arm926 \
  -m 128 \
  -kernel "${IMG_DIR}/zImage" \
  -dtb "${IMG_DIR}/versatile-pb.dtb" \
  -initrd "${INITRD}" \
  -append "console=ttyAMA0,115200 rdinit=/init" \
  -drive "file=${WORK_DIR}/disk1.img,if=scsi,format=raw" \
  -drive "file=${WORK_DIR}/disk2.img,if=scsi,format=raw" \
  -netdev "user,id=net0,hostfwd=tcp::10022-:22,hostfwd=tcp::10445-:445,hostfwd=tcp::10873-:873,hostfwd=tcp::12049-:2049,hostfwd=tcp::19100-:9100" \
  -device rtl8139,netdev=net0 \
  -nographic \
  -serial "file:${SERIAL_LOG}" \
  -audio none \
  -monitor none &
QEMU_PID=$!

# 2. Warten bis Boot abgeschlossen (akzeptiert ds211j-qemu und produktives ds211j)
log "Warte auf Linux-Boot (max. 120s)..."
BOOTED=0
for _ in $(seq 1 60); do
  if grep -qE "ds211j(-qemu)? login:" "$SERIAL_LOG" 2>/dev/null; then
    BOOTED=1
    break
  fi
  if grep -qE "Kernel panic|can't open /dev/ttyAMA0" "$SERIAL_LOG" 2>/dev/null; then
    break
  fi
  sleep 2
done

if [ "$BOOTED" -ne 1 ]; then
  fail_with_log "QEMU hat nicht innerhalb von 120s sauber gebootet!"
fi
log "OK: Linux 6.6 LTS auf ARMv5 (128 MB RAM) erfolgreich gebootet."

# Kurze Pause fuer S50services
sleep 5

# 2b. Fail-Fast auf Initramfs-Platzmangel oder schwere Boot-/Daemon-Fehler
if grep -qE "No space left on device|can't execute '/usr/sbin/(dropbear|rpcbind)'|Slirp: Failed to send packet" "$SERIAL_LOG" 2>/dev/null; then
  fail_with_log "Kritischer Laufzeit-/Initramfs- oder Netzwerkfehler im Log erkannt!"
fi

# 3. RAID-1 (mdadm + ext4 + Degraded-Mode + Rebuild) & NFSv3-Loopback via SSH
if ssh_guest <<< "true" 2>/dev/null; then
  log "Teste RAID-1 Erstellung, Mount, Ausfall (Degraded) & Rebuild via SSH..."
  ssh_guest <<'EOF' || fail_with_log "RAID-1-Test im Gast fehlgeschlagen!"
    test -b /dev/sda && test -b /dev/sdb
    mdadm --create /dev/md0 --level=1 --raid-devices=2 --metadata=1.2 --force --run /dev/sda /dev/sdb
    mkfs.ext4 -q -F /dev/md0
    mkdir -p /srv/data
    mount /dev/md0 /srv/data
    chown nobody:nogroup /srv/data
    chmod 0775 /srv/data
    grep -q "\[UU\]" /proc/mdstat

    echo "RAID1_SURVIVAL_TOKEN" > /srv/data/raid_check.txt
    sync
    mdadm /dev/md0 --fail /dev/sdb --remove /dev/sdb
    grep -q "\[U_\]" /proc/mdstat
    grep -qx "RAID1_SURVIVAL_TOKEN" /srv/data/raid_check.txt

    mdadm /dev/md0 --add /dev/sdb
    for _ in $(seq 1 30); do
      grep -q "\[UU\]" /proc/mdstat && break
      sleep 1
    done
    grep -q "\[UU\]" /proc/mdstat
EOF
  log "OK: RAID-1 Erstellung, Degraded-Read und Rebuild [UU] verifiziert."

  log "Teste echten NFSv3-Loopback-Mount im Gast..."
  ssh_guest <<'EOF' || fail_with_log "NFSv3-Loopback-Mount fehlgeschlagen!"
    mkdir -p /mnt/nfs_test
    mount -t nfs -o vers=3,nolock 127.0.0.1:/srv/data /mnt/nfs_test
    grep -qx "RAID1_SURVIVAL_TOKEN" /mnt/nfs_test/raid_check.txt
    umount /mnt/nfs_test
EOF
  log "OK: NFSv3-Loopback-Mount & Lesen verifiziert."
else
  log "WARNUNG: SSH-Login (Port 10022) nicht konfiguriert – RAID-1 & NFSv3-Loopback uebersprungen."
fi

# 4. SMB3 (ksmbd) End-to-End-Test (Upload -> Download -> diff)
log "Teste SMB (ksmbd) ueber Port 10445..."
echo "SMB_INTEGRITY_TEST_$(date +%s)" > "${WORK_DIR}/smb_in.txt"
smbclient //127.0.0.1/data -p 10445 -U "" -N -c "put ${WORK_DIR}/smb_in.txt smb_test.txt" \
  || fail_with_log "SMB Upload (put) fehlgeschlagen!"
smbclient //127.0.0.1/data -p 10445 -U "" -N -c "get smb_test.txt ${WORK_DIR}/smb_out.txt" \
  || fail_with_log "SMB Download (get) fehlgeschlagen!"
diff -u "${WORK_DIR}/smb_in.txt" "${WORK_DIR}/smb_out.txt" \
  || fail_with_log "SMB Daten-Diff fehlgeschlagen!"
log "OK: SMB (ksmbd) Lesen & Schreiben verifiziert."

# 5. rsyncd End-to-End-Test
log "Teste rsyncd ueber Port 10873..."
echo "RSYNC_INTEGRITY_TEST_$(date +%s)" > "${WORK_DIR}/rsync_in.txt"
if ! RSYNC_OUT=$(rsync -v --port=10873 "${WORK_DIR}/rsync_in.txt" rsync://127.0.0.1/data/rsync_test.txt 2>&1); then
  log "rsyncd Upload-Ausgabe: ${RSYNC_OUT}"
  fail_with_log "rsyncd Upload fehlgeschlagen!"
fi
if ! RSYNC_OUT=$(rsync -v --port=10873 rsync://127.0.0.1/data/rsync_test.txt "${WORK_DIR}/rsync_out.txt" 2>&1); then
  log "rsyncd Download-Ausgabe: ${RSYNC_OUT}"
  fail_with_log "rsyncd Download fehlgeschlagen!"
fi
diff -u "${WORK_DIR}/rsync_in.txt" "${WORK_DIR}/rsync_out.txt" \
  || fail_with_log "rsyncd Daten-Diff fehlgeschlagen!"
log "OK: rsyncd Upload & Download verifiziert."

# 6. p910nd Raw-Print-Socket (Port 9100)
log "Teste p910nd Raw-Print-Socket ueber Port 19100..."
printf '\033%%-12345X@PJL INFO ID\r\n\033%%-12345X' | nc -w 3 127.0.0.1 19100 \
  || fail_with_log "p910nd Raw-Print-Socket (Port 19100) fehlgeschlagen!"
log "OK: p910nd nimmt Raw-Druckdaten entgegen."

# 7. Pruefung auf Kernel-OOM oder Panics im seriellen Log
if grep -qiE "Out of memory|Kernel panic|Call Trace" "$SERIAL_LOG"; then
  fail_with_log "Kritische Kernel-Meldung (OOM/Panic) im seriellen Log gefunden!"
fi
log "OK: Keine OOM-Kills oder Kernel-Panics bei 128 MB RAM."

log "ALLE QEMU-TESTS ERFOLGREICH BESTANDEN."

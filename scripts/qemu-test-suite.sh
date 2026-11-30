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
  echo "[QEMU-TEST] $*" \vert{} tee -a "$REPORT"
}

fail_with_log() {
  log "FEHLER: $*"
  tail -n 60 "$SERIAL_LOG" || true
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

# Initramfs fuer QEMU vorbereiten:
# Bei 128 MB RAM begrenzt Linux das Initramfs-tmpfs auf 50 % (64 MB).
# Das statische Go-Binary /usr/local/bin/rclone (~60 MB) wuerde das tmpfs
# beim Entpacken fuellen (ENOSPC) und /usr/sbin/* abschneiden. Auf der
# realen DS211j liegt rclone auf der Festplatte (0 MB RAM im Leerlauf).
if [ -n "$PROD_ROOTFS_TAR" ]; then
  log "Bereite Produktiv-RootFS (${PROD_ROOTFS_TAR}) fuer QEMU (versatilepb) vor..."
  mkdir -p "${WORK_DIR}/rootfs"
  tar -xzf "$PROD_ROOTFS_TAR" \
    --exclude='./usr/local/bin/rclone' \
    --exclude='usr/local/bin/rclone' \
    -C "${WORK_DIR}/rootfs"
  # Serielle Konsole fuer versatilepb anpassen (DS211j nutzt ttyS0, QEMU nutzt ttyAMA0)
  if [ -f "${WORK_DIR}/rootfs/etc/inittab" ]; then
    sed -i 's/ttyS0/ttyAMA0/g' "${WORK_DIR}/rootfs/etc/inittab"
  fi
  # /init fuer initramfs sicherstellen
  if [ ! -e "${WORK_DIR}/rootfs/init" ]; then
    cat > "${WORK_DIR}/rootfs/init" <<'INIT_EOF'
#!/bin/sh
/bin/mount -t devtmpfs devtmpfs /dev
exec /sbin/init "$@"
INIT_EOF
    chmod 0755 "${WORK_DIR}/rootfs/init"
  fi
  (cd "${WORK_DIR}/rootfs" && find . | cpio -H newc -o --quiet | gzip -1 > "${WORK_DIR}/prod-rootfs.cpio.gz")
  INITRD="${WORK_DIR}/prod-rootfs.cpio.gz"
else
  INITRD="${WORK_DIR}/qemu-rootfs.cpio.gz"
  strip_rclone_from_cpio "${IMG_DIR}/rootfs.cpio.gz" "$INITRD" \vert{} tee -a "$REPORT"
fi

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

# 2b. Fail-Fast auf Initramfs-Platzmangel oder Netzwerk-/Daemon

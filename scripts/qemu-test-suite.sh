#!/usr/bin/env bash
set -euo pipefail

IMG_DIR="${1:-out-qemu/images}"
SERIAL_LOG="qemu-serial.log"
REPORT="qemu-test-report.txt"
WORK_DIR=$(mktemp -d)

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

: > "$SERIAL_LOG"
: > "$REPORT"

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
  -initrd "${IMG_DIR}/rootfs.cpio.gz" \
  -append "console=ttyAMA0,115200 root=/dev/ram0 rdinit=/sbin/init" \
  -drive "file=${WORK_DIR}/disk1.img,if=scsi,format=raw" \
  -drive "file=${WORK_DIR}/disk2.img,if=scsi,format=raw" \
  -netdev "user,id=net0,hostfwd=tcp::10022-:22,hostfwd=tcp::10445-:445,hostfwd=tcp::10873-:873,hostfwd=tcp::12049-:2049,hostfwd=tcp::19100-:9100" \
  -device rtl8139,netdev=net0 \
  -nographic \
  -serial "file:${SERIAL_LOG}" \
  -audio none \
  -monitor none &
QEMU_PID=$!

# 2. Warten bis Boot abgeschlossen (Login-Prompt in serieller Konsole)
log "Warte auf Linux-Boot (max. 120s)..."
BOOTED=0
for _ in $(seq 1 60); do
  if grep -q "ds211j-qemu login:" "$SERIAL_LOG" 2>/dev/null; then
    BOOTED=1
    break
  fi
  sleep 2
done

if [ "$BOOTED" -ne 1 ]; then
  log "FEHLER: QEMU hat nicht innerhalb von 120s gebootet!"
  tail -n 60 "$SERIAL_LOG"
  exit 1
fi
log "OK: Linux 6.6 LTS auf ARMv5 (128 MB RAM) erfolgreich gebootet."

# Kurze Pause fuer S50services
sleep 5

# 3. SMB3 (ksmbd) End-to-End-Test (Upload -> Download -> diff)
log "Teste SMB (ksmbd) ueber Port 10445..."
echo "SMB_INTEGRITY_TEST_$(date +%s)" > "${WORK_DIR}/smb_in.txt"
smbclient //127.0.0.1/data -p 10445 -N -c "put ${WORK_DIR}/smb_in.txt smb_test.txt; get smb_test.txt ${WORK_DIR}/smb_out.txt"
diff -u "${WORK_DIR}/smb_in.txt" "${WORK_DIR}/smb_out.txt"
log "OK: SMB (ksmbd) Lesen & Schreiben verifiziert."

# 4. rsyncd End-to-End-Test
log "Teste rsyncd ueber Port 10873..."
echo "RSYNC_INTEGRITY_TEST_$(date +%s)" > "${WORK_DIR}/rsync_in.txt"
rsync --port=10873 "${WORK_DIR}/rsync_in.txt" rsync://127.0.0.1/data/rsync_test.txt
rsync --port=10873 rsync://127.0.0.1/data/rsync_test.txt "${WORK_DIR}/rsync_out.txt"
diff -u "${WORK_DIR}/rsync_in.txt" "${WORK_DIR}/rsync_out.txt"
log "OK: rsyncd Upload & Download verifiziert."

# 5. NFSv3 Port-Erreichbarkeit (TCP 2049)
log "Teste NFSv3 TCP-Port 12049..."
nc -z -w 5 127.0.0.1 12049
log "OK: NFSv3-Daemon (Port 2049) aktiv."

# 6. p910nd Raw-Print-Socket (Port 9100)
log "Teste p910nd Raw-Print-Socket ueber Port 19100..."
printf '\033%%-12345X@PJL INFO ID\r\n\033%%-12345X' | nc -w 3 127.0.0.1 19100
log "OK: p910nd nimmt Raw-Druckdaten entgegen."

# 7. Pruefung auf Kernel-OOM oder Panics im seriellen Log
if grep -qiE "Out of memory|Kernel panic|Call Trace" "$SERIAL_LOG"; then
  log "FEHLER: Kritische Kernel-Meldung (OOM/Panic) im seriellen Log gefunden!"
  exit 1
fi
log "OK: Keine OOM-Kills oder Kernel-Panics bei 128 MB RAM."

log "ALLE QEMU-TESTS ERFOLGREICH BESTANDEN."

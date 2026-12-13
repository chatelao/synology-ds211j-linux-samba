#!/usr/bin/env bash
set -euo pipefail

IMG_DIR="${1:-out-qemu/images}"
PROD_ROOTFS_TAR="${2:-}"
SERIAL_LOG="qemu-serial.log"
REPORT="qemu-test-report.txt"
WORK_DIR=$(mktemp -d)
SSH_KEY="${QEMU_SSH_KEY:-}"
SKIP_SSH_TESTS="${QEMU_SKIP_SSH_TESTS:-0}"
SSH_PUB_KEY=""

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

prepare_qemu_cpio() {
  local src="$1"
  local dst="$2"
  local pubkey_file="${3:-}"
  python3 - "$src" "$dst" "$pubkey_file" <<'PYEOF'
import gzip
import sys

src, dst, pubkey_path = sys.argv[1], sys.argv[2], sys.argv[3]
skip_exact = {
    "usr/local/bin/rclone",
    "./usr/local/bin/rclone",
    "root/.ssh",
    "./root/.ssh",
    "root/.ssh/authorized_keys",
    "./root/.ssh/authorized_keys",
}
skipped_rclone = False
seen_root = False
prefix = ""
max_ino = 1


def write_newc_entry(fout, name_str, mode, uid, gid, nlink, ino, data_bytes):
    name_bytes = name_str.encode("utf-8") + b"\x00"
    namesize = len(name_bytes)
    filesize = len(data_bytes)
    hdr = (
        f"070701{ino:08x}{mode:08x}{uid:08x}{gid:08x}"
        f"{nlink:08x}{0:08x}{filesize:08x}"
        f"{0:08x}{0:08x}{0:08x}{0:08x}{namesize:08x}{0:08x}"
    ).encode("ascii")
    if len(hdr) != 110:
        raise ValueError(f"Invalid CPIO header length: {len(hdr)}")
    pad1 = b"\x00" * ((4 - ((110 + namesize) % 4)) % 4)
    pad2 = b"\x00" * ((4 - (filesize % 4)) % 4)
    fout.write(hdr + name_bytes + pad1 + data_bytes + pad2)


with gzip.open(src, "rb") as fin, gzip.open(dst, "wb", compresslevel=1) as fout:
    while True:
        hdr = fin.read(110)
        if not hdr or len(hdr) < 110:
            break
        magic = hdr[:6]
        if magic not in (b"070701", b"070702"):
            raise ValueError(f"Unsupported CPIO magic: {magic!r}")
        ino = int(hdr[6:14], 16)
        if ino > max_ino:
            max_ino = ino
        namesize = int(hdr[94:102], 16)
        filesize = int(hdr[54:62], 16)
        name_raw = fin.read(namesize)
        pad1 = fin.read((4 - ((110 + namesize) % 4)) % 4)
        data = fin.read(filesize)
        pad2 = fin.read((4 - (filesize % 4)) % 4)
        name = name_raw.rstrip(b"\x00").decode("utf-8", errors="surrogateescape")

        if name == "TRAILER!!!":
            if pubkey_path:
                with open(pubkey_path, "rb") as fpub:
                    pubkey_bytes = fpub.read()
                if not seen_root:
                    write_newc_entry(fout, f"{prefix}root", 0o040700, 0, 0, 2, max_ino + 1, b"")
                write_newc_entry(fout, f"{prefix}root/.ssh", 0o040700, 0, 0, 2, max_ino + 2, b"")
                write_newc_entry(
                    fout,
                    f"{prefix}root/.ssh/authorized_keys",
                    0o100600,
                    0,
                    0,
                    1,
                    max_ino + 3,
                    pubkey_bytes,
                )
            fout.write(hdr + name_raw + pad1 + data + pad2)
            break

        if not prefix and name.startswith("./"):
            prefix = "./"

        if name in skip_exact:
            if "rclone" in name:
                skipped_rclone = True
            continue

        if name in ("root", "./root"):
            seen_root = True
            # Enforce root:root 0700 on /root so Dropbear accepts authorized_keys
            hdr = (
                hdr[:14]
                + f"{0o040700:08x}".encode("ascii")
                + b"00000000"
                + b"00000000"
                + hdr[38:]
            )

        fout.write(hdr + name_raw + pad1 + data + pad2)

if skipped_rclone:
    print("[QEMU-TEST] Info: /usr/local/bin/rclone aus QEMU-Initramfs entfernt (128-MB-RAM-Limit).")
if pubkey_path:
    print("[QEMU-TEST] Info: Ephemeren SSH-Testschluessel nach /root/.ssh/authorized_keys injiziert.")
PYEOF
}

ssh_guest() {
  local ssh_opts=(-p 10022 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o BatchMode=yes -o IdentitiesOnly=yes)
  if [ -n "$SSH_KEY" ]; then
    ssh_opts+=(-i "$SSH_KEY")
  fi
  ssh "${ssh_opts[@]}" root@127.0.0.1 sh -eu
}

: > "$SERIAL_LOG"
: > "$REPORT"

if [ "$SKIP_SSH_TESTS" != "1" ]; then
  if [ -z "$SSH_KEY" ]; then
    SSH_KEY="${WORK_DIR}/qemu_test_id_ed25519"
    ssh-keygen -q -t ed25519 -N "" -C "qemu-test@ds211j" -f "$SSH_KEY"
    SSH_PUB_KEY="${SSH_KEY}.pub"
  else
    SSH_PUB_KEY="${WORK_DIR}/qemu_test_id.pub"
    ssh-keygen -y -f "$SSH_KEY" > "$SSH_PUB_KEY"
  fi
fi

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
  if [ -n "$SSH_PUB_KEY" ]; then
    mkdir -p "${WORK_DIR}/rootfs/root/.ssh"
    cp "$SSH_PUB_KEY" "${WORK_DIR}/rootfs/root/.ssh/authorized_keys"
    chmod 0700 "${WORK_DIR}/rootfs/root" "${WORK_DIR}/rootfs/root/.ssh"
    chmod 0600 "${WORK_DIR}/rootfs/root/.ssh/authorized_keys"
    log "Info: Ephemeren SSH-Testschluessel nach /root/.ssh/authorized_keys injiziert."
  fi
  (cd "${WORK_DIR}/rootfs" && find . | cpio -H newc -o -R 0:0 --quiet | gzip -1 > "${WORK_DIR}/prod-rootfs.cpio.gz") \
    || fail_with_log "Erzeugen von prod-rootfs.cpio.gz fehlgeschlagen!"
  INITRD="${WORK_DIR}/prod-rootfs.cpio.gz"
else
  INITRD="${WORK_DIR}/qemu-rootfs.cpio.gz"
  CPIO_MSG=$(prepare_qemu_cpio "${IMG_DIR}/rootfs.cpio.gz" "$INITRD" "$SSH_PUB_KEY") \
    || fail_with_log "prepare_qemu_cpio fehlgeschlagen!"
  if [ -n "$CPIO_MSG" ]; then
    while IFS= read -r msg_line; do
      [ -n "$msg_line" ] && log "${msg_line#\[QEMU-TEST\] }"
    done <<EOF_MSG
$CPIO_MSG
EOF_MSG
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
  -netdev "user,id=net0,hostfwd=tcp::10022-:22,hostfwd=tcp::10445-:445,hostfwd=tcp::10873-:873,hostfwd=tcp::12049-:2049,hostfwd=tcp::18443-:8443,hostfwd=tcp::19100-:9100" \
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
if [ "$SKIP_SSH_TESTS" = "1" ]; then
  log "WARNUNG: SSH-Tests per QEMU_SKIP_SSH_TESTS=1 explizit uebersprungen."
else
  log "Warte auf SSH-Verbindung zum QEMU-Gast (Port 10022)..."
  SSH_READY=0
  for _ in $(seq 1 15); do
    if ssh_guest <<< "true" 2>/dev/null; then
      SSH_READY=1
      break
    fi
    sleep 2
  done
  if [ "$SSH_READY" -ne 1 ]; then
    fail_with_log "SSH-Verbindung zum QEMU-Gast (Port 10022) fehlgeschlagen!"
  fi
  log "OK: SSH-Login im QEMU-Gast verifiziert."

  log "Teste RAID-1 Erstellung, Mount, Ausfall (Degraded) & Rebuild via SSH..."
  ssh_guest <<'EOF' || fail_with_log "RAID-1-Test im Gast fehlgeschlagen!"
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    test -b /dev/sda && test -b /dev/sdb
    mdadm --create /dev/md0 --level=1 --raid-devices=2 --metadata=1.2 --assume-clean --force --run /dev/sda /dev/sdb
    mkfs.ext4 -q -F /dev/md0
    mkdir -p /srv/data
    mount /dev/md0 /srv/data
    chown nobody:nobody /srv/data
    chmod 0775 /srv/data
    /usr/sbin/exportfs -ra
    grep -q "\[UU\]" /proc/mdstat

    echo "RAID1_SURVIVAL_TOKEN" > /srv/data/raid_check.txt
    chmod 0644 /srv/data/raid_check.txt
    sync
    mdadm /dev/md0 --fail /dev/sdb
    for _ in $(seq 1 10); do
      mdadm /dev/md0 --remove /dev/sdb && break
      sleep 1
    done
    grep -q "\[U_\]" /proc/mdstat
    grep -qx "RAID1_SURVIVAL_TOKEN" /srv/data/raid_check.txt

    mdadm /dev/md0 --add /dev/sdb
    for _ in $(seq 1 90); do
      grep -q "\[UU\]" /proc/mdstat && break
      sleep 1
    done
    if ! grep -q "\[UU\]" /proc/mdstat; then
      cat /proc/mdstat
      exit 1
    fi
EOF
  log "OK: RAID-1 Erstellung, Degraded-Read und Rebuild [UU] verifiziert."

  log "Teste echten NFSv3-Loopback-Mount (Lesen & Schreiben inkl. root_squash) im Gast..."
  ssh_guest <<'EOF' || fail_with_log "NFSv3-Loopback-Mount fehlgeschlagen!"
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    showmount -e 127.0.0.1 | grep -q '/srv/data'
    showmount -e 127.0.0.1 | grep -q '/srv/media'

    mkdir -p /mnt/nfs_test /mnt/nfs_media
    mount -t nfs -o vers=3,nolock 127.0.0.1:/srv/data /mnt/nfs_test
    if ! grep -qx "RAID1_SURVIVAL_TOKEN" /mnt/nfs_test/raid_check.txt; then
      ls -ld /srv /srv/data /mnt/nfs_test || true
      ls -la /srv/data /mnt/nfs_test || true
      id nobody || true
      exportfs -v || true
      exit 1
    fi
    echo "NFS3_WRITE_OK" > /mnt/nfs_test/nfs_write_test.txt
    grep -qx "NFS3_WRITE_OK" /srv/data/nfs_write_test.txt
    rm -f /mnt/nfs_test/nfs_write_test.txt
    umount /mnt/nfs_test

    mount -t nfs -o vers=3,nolock,ro 127.0.0.1:/srv/media /mnt/nfs_media
    grep -qx "DS211J_MEDIA_OK" /mnt/nfs_media/verify.txt
    umount /mnt/nfs_media
EOF
  log "OK: NFSv3-Loopback-Mounts (/srv/data rw & /srv/media ro) verifiziert."

  log "Teste OTA Web Server (HTTPS Port 18443), TOTP 2FA & Signaturpruefung..."
  OTA_PASS="QemuOtaTestPass#2026"
  OTA_SECRET="JBSWY3DPEHPK3PXP"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK_DIR}/ota_priv.pem" 2>/dev/null
  openssl pkey -in "${WORK_DIR}/ota_priv.pem" -pubout -out "${WORK_DIR}/ota_pub.pem" 2>/dev/null

  {
    echo 'export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"'
    echo "cat <<'PUBEOF' > /tmp/ota_pub.pem"
    cat "${WORK_DIR}/ota_pub.pem"
    echo "PUBEOF"
    echo "ota-ctl init --pass '${OTA_PASS}' --secret '${OTA_SECRET}' --pubkey /tmp/ota_pub.pem"
    echo "rm -f /tmp/ota_pub.pem"
  } | ssh_guest >/dev/null || fail_with_log "ota-ctl init im Gast fehlgeschlagen!"

  OTA_READY=0
  HTTP_CODE="000"
  for _ in $(seq 1 15); do
    HTTP_CODE=$(curl -k -s -o "${WORK_DIR}/ota_get.json" -w '%{http_code}' https://127.0.0.1:18443/cgi-bin/ota.cgi || echo "000")
    if [ "$HTTP_CODE" = "200" ]; then
      OTA_READY=1
      break
    fi
    sleep 1
  done
  if [ "$OTA_READY" -ne 1 ]; then
    fail_with_log "OTA Web Server (GET /cgi-bin/ota.cgi) nicht erreichbar (HTTP ${HTTP_CODE})!"
  fi
  grep -q '"configured":true' "${WORK_DIR}/ota_get.json" \
    || fail_with_log "OTA GET Status meldet configured!=true: $(cat "${WORK_DIR}/ota_get.json")"
  log "OK: OTA GET /cgi-bin/ota.cgi lieferte HTTP 200 (configured:true)."

  printf 'DS211J_OTA_TEST_FIRMWARE_PAYLOAD_%s\n' "$(date +%s)" > "${WORK_DIR}/ota_fw.bin"
  openssl dgst -sha256 -sign "${WORK_DIR}/ota_priv.pem" -out "${WORK_DIR}/ota_fw.sig" "${WORK_DIR}/ota_fw.bin"
  OTA_SIG_B64=$(openssl base64 -A -in "${WORK_DIR}/ota_fw.sig")
  OTA_BAD_SIG_B64=$(printf 'INVALID_SIGNATURE_PAYLOAD_000000' | openssl base64 -A)
  FW_SHA256=$(sha256sum "${WORK_DIR}/ota_fw.bin" | awk '{print $1}')

  GUEST_NOW=$(ssh_guest <<'EOF' | tr -d ' \t\r\n'
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    NOW=$(date +%s)
    REM=$((30 - (NOW % 30)))
    if [ "$REM" -lt 12 ]; then
      sleep "$REM"
    fi
    date +%s
EOF
  )
  TOTP_PREV=$(ssh_guest <<< "export PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'; ota-totp generate /etc/ota/totp.secret $((GUEST_NOW - 30))" | tr -d ' \t\r\n')
  TOTP_CURR=$(ssh_guest <<< "export PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'; ota-totp generate /etc/ota/totp.secret ${GUEST_NOW}" | tr -d ' \t\r\n')
  TOTP_NEXT=$(ssh_guest <<< "export PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'; ota-totp generate /etc/ota/totp.secret $((GUEST_NOW + 30))" | tr -d ' \t\r\n')

  TOTP_BAD="000000"
  while [ "$TOTP_BAD" = "$TOTP_PREV" ] || [ "$TOTP_BAD" = "$TOTP_CURR" ] || [ "$TOTP_BAD" = "$TOTP_NEXT" ]; do
    TOTP_BAD=$(printf '%06d' $(( (10#$TOTP_BAD + 1) % 1000000 )))
  done

  HTTP_CODE=$(curl -k -s -o /dev/null -w '%{http_code}' -X POST \
    -H "X-OTA-Pass: ${OTA_PASS}" \
    -H "X-OTA-TOTP: ${TOTP_BAD}" \
    -H "X-OTA-Target: firmware" \
    -H "X-OTA-Sig: ${OTA_SIG_B64}" \
    --data-binary "@${WORK_DIR}/ota_fw.bin" \
    https://127.0.0.1:18443/cgi-bin/ota.cgi)
  [ "$HTTP_CODE" = "401" ] || fail_with_log "Falscher TOTP nicht mit 401 abgelehnt (bekommen: ${HTTP_CODE})!"
  log "OK: Falscher TOTP mit HTTP 401 abgelehnt."

  HTTP_CODE=$(curl -k -s -o /dev/null -w '%{http_code}' -X POST \
    -H "X-OTA-Pass: ${OTA_PASS}" \
    -H "X-OTA-TOTP: ${TOTP_PREV}" \
    -H "X-OTA-Target: firmware" \
    -H "X-OTA-Sig: ${OTA_BAD_SIG_B64}" \
    --data-binary "@${WORK_DIR}/ota_fw.bin" \
    https://127.0.0.1:18443/cgi-bin/ota.cgi)
  [ "$HTTP_CODE" = "403" ] || fail_with_log "Ungueltige Signatur nicht mit 403 abgelehnt (bekommen: ${HTTP_CODE})!"
  log "OK: Ungueltige Signatur mit HTTP 403 abgelehnt."

  HTTP_CODE=$(curl -k -s -o "${WORK_DIR}/ota_ok.json" -w '%{http_code}' -X POST \
    -H "X-OTA-Pass: ${OTA_PASS}" \
    -H "X-OTA-TOTP: ${TOTP_CURR}" \
    -H "X-OTA-Target: firmware" \
    -H "X-OTA-Sig: ${OTA_SIG_B64}" \
    --data-binary "@${WORK_DIR}/ota_fw.bin" \
    https://127.0.0.1:18443/cgi-bin/ota.cgi)
  [ "$HTTP_CODE" = "200" ] || fail_with_log "Gueltiger OTA-Upload fehlgeschlagen (HTTP ${HTTP_CODE}: $(cat "${WORK_DIR}/ota_ok.json"))!"
  ssh_guest <<< "grep -qx '${FW_SHA256}  staged-firmware.bin' /var/lib/ota/staged-firmware.sha256" \
    || fail_with_log "Gestagete Firmware-SHA256 stimmt nicht ueberein!"
  log "OK: Gueltiger OTA-Upload (HTTP 200) & gestagte Firmware-SHA256 verifiziert."

  HTTP_CODE=$(curl -k -s -o /dev/null -w '%{http_code}' -X POST \
    -H "X-OTA-Pass: ${OTA_PASS}" \
    -H "X-OTA-TOTP: ${TOTP_CURR}" \
    -H "X-OTA-Target: firmware" \
    -H "X-OTA-Sig: ${OTA_SIG_B64}" \
    --data-binary "@${WORK_DIR}/ota_fw.bin" \
    https://127.0.0.1:18443/cgi-bin/ota.cgi)
  [ "$HTTP_CODE" = "401" ] || fail_with_log "TOTP-Replay nicht mit 401 abgelehnt (bekommen: ${HTTP_CODE})!"
  log "OK: TOTP-Replay mit HTTP 401 abgelehnt."

  HTTP_CODE=$(curl -k -s -o /dev/null -w '%{http_code}' -X POST \
    -H "X-OTA-Pass: ${OTA_PASS}" \
    -H "X-OTA-TOTP: ${TOTP_NEXT}" \
    -H "X-OTA-Target: uboot" \
    -H "X-OTA-Sig: ${OTA_SIG_B64}" \
    --data-binary "@${WORK_DIR}/ota_fw.bin" \
    https://127.0.0.1:18443/cgi-bin/ota.cgi)
  [ "$HTTP_CODE" = "403" ] || fail_with_log "Disarmed U-Boot OTA nicht mit 403 abgelehnt (bekommen: ${HTTP_CODE})!"
  log "OK: Disarmed U-Boot Target mit HTTP 403 abgelehnt."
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

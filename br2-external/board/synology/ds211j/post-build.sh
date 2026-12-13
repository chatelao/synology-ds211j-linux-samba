#!/bin/sh
set -eu

TARGET_DIR="$1"
RCLONE_VER="${RCLONE_VERSION:-v1.68.2}"

mkdir -p "${TARGET_DIR}/srv/data" "${TARGET_DIR}/srv/media" "${TARGET_DIR}/var/lock" \
  "${TARGET_DIR}/var/lib/ota/staging" "${TARGET_DIR}/etc/ota"
chmod 0700 "${TARGET_DIR}/etc/ota"
chmod 0755 "${TARGET_DIR}/etc/init.d/S45storage-tuning"
chmod 0755 "${TARGET_DIR}/etc/init.d/S50services"
chmod 0755 "${TARGET_DIR}/usr/local/bin/cloud-sync.sh"
chmod 0755 "${TARGET_DIR}/srv/ota/www/cgi-bin/ota.cgi"
chmod 0755 "${TARGET_DIR}/usr/local/sbin/ota-ctl"
# Buildroot's default lighttpd init script listens unencrypted on port 80; we start HTTPS-only OTA in S50services
rm -f "${TARGET_DIR}/etc/init.d/S50lighttpd"

# Align NFSv3 root_squash anonuid/anongid with Buildroot's nobody user
if [ -f "${TARGET_DIR}/etc/passwd" ] && [ -f "${TARGET_DIR}/etc/exports" ]; then
  NOBODY_UID=$(awk -F: '$1 == "nobody" {print $3; exit}' "${TARGET_DIR}/etc/passwd")
  NOBODY_GID=$(awk -F: '$1 == "nobody" {print $4; exit}' "${TARGET_DIR}/etc/passwd")
  if [ -n "$NOBODY_UID" ] && [ -n "$NOBODY_GID" ]; then
    sed -i "s/fsid=2)/anonuid=${NOBODY_UID},anongid=${NOBODY_GID},fsid=2)/g" "${TARGET_DIR}/etc/exports"
  fi
fi

# Statisches ARMv5-Binary von rclone einbetten (0 MB RAM im Leerlauf)
if [ ! -x "${TARGET_DIR}/usr/local/bin/rclone" ]; then
  TMP_DIR=$(mktemp -d)
  trap 'rm -rf "$TMP_DIR"' EXIT
  RCLONE_URL="https://downloads.rclone.org/${RCLONE_VER}/rclone-${RCLONE_VER}-linux-arm.zip"
  if wget -q -O "${TMP_DIR}/rclone.zip" "$RCLONE_URL"; then
    unzip -q -o "${TMP_DIR}/rclone.zip" -d "${TMP_DIR}"
    install -D -m 0755 "${TMP_DIR}/rclone-${RCLONE_VER}-linux-arm/rclone" "${TARGET_DIR}/usr/local/bin/rclone"
  else
    echo "WARN: Konnte rclone ARMv5 Binary nicht herunterladen (${RCLONE_URL})"
  fi
fi

# Test-Marker fuer automatisierte QEMU-Pruefung anlegen
echo "DS211J_MEDIA_OK" > "${TARGET_DIR}/srv/media/verify.txt"

# DS211j: Appended-DTB uImage bauen (umgeht Buildroot-Bug bei marvell/kirkwood-ds210)
if [ -n "${BINARIES_DIR:-}" ] && [ -f "${BINARIES_DIR}/zImage" ] && [ -f "${BINARIES_DIR}/kirkwood-ds210.dtb" ]; then
  cat "${BINARIES_DIR}/zImage" "${BINARIES_DIR}/kirkwood-ds210.dtb" > "${BINARIES_DIR}/zImage.kirkwood-ds210"
  mkimage -A arm -O linux -T kernel -C none \
    -a 0x00008000 -e 0x00008000 \
    -n "Linux-6.6.63" \
    -d "${BINARIES_DIR}/zImage.kirkwood-ds210" "${BINARIES_DIR}/uImage"
fi

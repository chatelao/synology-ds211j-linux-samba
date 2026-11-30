#!/usr/bin/env bash
set -euo pipefail

STAGING_DIR="${1:-release-staging}"
OUT_DIR="${2:-release-assets}"

FW_DIR="${STAGING_DIR}/ds211j-firmware-linux66-musl"
UBOOT_DIR="${STAGING_DIR}/ds211j-uboot-kirkwood"

test -f "${FW_DIR}/uImage"
test -f "${FW_DIR}/rootfs.tar.gz"
test -f "${UBOOT_DIR}/u-boot-ds211j.kwb"

mkdir -p "${OUT_DIR}"
cp "${FW_DIR}/uImage" "${OUT_DIR}/uImage"
cp "${FW_DIR}/rootfs.tar.gz" "${OUT_DIR}/rootfs.tar.gz"
cp "${UBOOT_DIR}/u-boot-ds211j.kwb" "${OUT_DIR}/u-boot-ds211j.kwb"

if [ -f "${UBOOT_DIR}/u-boot.bin" ]; then
  cp "${UBOOT_DIR}/u-boot.bin" "${OUT_DIR}/u-boot.bin"
fi

if command -v mkimage >/dev/null 2>&1; then
  mkimage -l "${OUT_DIR}/u-boot-ds211j.kwb" | tee "${OUT_DIR}/uboot-info.txt"
fi

(
  cd "${OUT_DIR}"
  if [ -f "u-boot.bin" ]; then
    sha256sum uImage rootfs.tar.gz u-boot-ds211j.kwb u-boot.bin > SHA256SUMS.txt
  else
    sha256sum uImage rootfs.tar.gz u-boot-ds211j.kwb > SHA256SUMS.txt
  fi
  sha256sum -c SHA256SUMS.txt
)

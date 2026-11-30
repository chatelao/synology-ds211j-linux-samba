#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <path/to/uboot-bodhi.tar> <expected_sha256> [serial_dev]" >&2
  exit 1
fi

TARBALL="$1"
EXPECTED_SHA256="$2"
SERIAL_DEV="${3:-}"
OUT_DIR="out-uboot/release"

echo "${EXPECTED_SHA256}  ${TARBALL}" | sha256sum -c -

rm -rf "out-uboot/bodhi-extract"
mkdir -p "out-uboot/bodhi-extract" "${OUT_DIR}"
tar -xf "${TARBALL}" -C "out-uboot/bodhi-extract"

KWB_SRC=$(find "out-uboot/bodhi-extract" -type f -name '*.kwb' | head -n 1)
if [ -z "${KWB_SRC}" ]; then
  echo "Kein .kwb-Image im Archiv ${TARBALL} gefunden." >&2
  exit 1
fi

cp "${KWB_SRC}" "${OUT_DIR}/u-boot-ds211j.kwb"

if command -v mkimage >/dev/null 2>&1; then
  mkimage -l "${OUT_DIR}/u-boot-ds211j.kwb" | tee "${OUT_DIR}/uboot-info.txt"
fi

(
  cd "${OUT_DIR}"
  sha256sum u-boot-ds211j.kwb > SHA256SUMS.txt
  sha256sum -c SHA256SUMS.txt
)

if [ -n "${SERIAL_DEV}" ] && command -v kwboot >/dev/null 2>&1; then
  echo "Starte RAM-Test per kwboot auf ${SERIAL_DEV} (DS211j vor Reboot einschalten)..."
  kwboot -t -B 115200 "${SERIAL_DEV}" -b "${OUT_DIR}/u-boot-ds211j.kwb"
fi

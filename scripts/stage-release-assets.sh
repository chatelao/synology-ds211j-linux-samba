#!/usr/bin/env bash
set -euo pipefail

STAGING_DIR="${1:?Usage: $0 <staging_dir> <output_dir>}"
OUTPUT_DIR="${2:?Usage: $0 <staging_dir> <output_dir>}"

FW_DIR="${STAGING_DIR}/firmware"
UBOOT_DIR="${STAGING_DIR}/uboot"

rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

# 1. Integrität der vorgelagerten Build-Artefakte gegen deren SHA256SUMS.txt prüfen
(cd "$FW_DIR" && sha256sum -c SHA256SUMS.txt)
(cd "$UBOOT_DIR" && sha256sum -c SHA256SUMS.txt)

# 2. Exakte Ziel-Assets übernehmen
cp -f "$FW_DIR/uImage"                    "$OUTPUT_DIR/uImage"
cp -f "$FW_DIR/rootfs.tar.gz"             "$OUTPUT_DIR/rootfs.tar.gz"
cp -f "$UBOOT_DIR/u-boot-ds211j.kwb"      "$OUTPUT_DIR/u-boot-ds211j.kwb"
if [ -f "$UBOOT_DIR/u-boot-chainload.uImage" ]; then
  cp -f "$UBOOT_DIR/u-boot-chainload.uImage" "$OUTPUT_DIR/u-boot-chainload.uImage"
fi

# 3. Format- & Architektur-Verifikation
mkimage -l "$OUTPUT_DIR/uImage" | grep -q "Load Address: 00008000"
python3 -c 'data = open("'"$OUTPUT_DIR"'/uImage", "rb").read(); assert b"\xd0\x0d\xfe\xed" in data, "FDT-Magic fehlt"'
mkimage -T kwbimage -l "$OUTPUT_DIR/u-boot-ds211j.kwb" >/dev/null
tar -tzf "$OUTPUT_DIR/rootfs.tar.gz" >/dev/null

# 4. Konsolidierte Release-SHA256SUMS.txt erzeugen
(
  cd "$OUTPUT_DIR"
  ASSETS="uImage rootfs.tar.gz u-boot-ds211j.kwb"
  [ -f u-boot-chainload.uImage ] && ASSETS="$ASSETS u-boot-chainload.uImage"
  sha256sum $ASSETS > SHA256SUMS.txt
  sha256sum -c SHA256SUMS.txt
)

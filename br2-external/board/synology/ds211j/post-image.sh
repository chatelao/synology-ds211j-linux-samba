#!/bin/sh
set -eu

BINARIES_DIR="$1"
ZIMAGE="${BINARIES_DIR}/zImage"
DTB="${BINARIES_DIR}/kirkwood-ds210.dtb"
ZIMAGE_DTB="${BINARIES_DIR}/zImage.kirkwood-ds210"
UIMAGE="${BINARIES_DIR}/uImage"

if [ ! -f "$ZIMAGE" ]; then
  echo "ERROR: ${ZIMAGE} fehlt" >&2
  exit 1
fi

if [ ! -f "$DTB" ]; then
  echo "ERROR: ${DTB} fehlt" >&2
  exit 1
fi

cat "$ZIMAGE" "$DTB" > "$ZIMAGE_DTB"

mkimage -A arm -O linux -T kernel -C none \
  -a 0x00008000 -e 0x00008000 \
  -n "Linux-6.6.63" \
  -d "$ZIMAGE_DTB" "$UIMAGE"

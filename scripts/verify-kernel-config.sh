#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <ds211j|qemu> <path/to/linux/.config>" >&2
}

if [ "$#" -ne 2 ]; then
  usage
  exit 1
fi

PROFILE="$1"
CONFIG_FILE="$2"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "[KCONFIG-VERIFY] FEHLER: Kernel-.config nicht gefunden: ${CONFIG_FILE}" >&2
  exit 1
fi

case "$PROFILE" in
  ds211j|qemu)
    ;;
  *)
    echo "[KCONFIG-VERIFY] FEHLER: Unbekanntes Profil '${PROFILE}' (erlaubt: ds211j, qemu)." >&2
    usage
    exit 1
    ;;
esac

FAILURES=0
CHECKS=0

require_y() {
  local sym="$1"
  CHECKS=$((CHECKS + 1))
  if ! grep -qx "CONFIG_${sym}=y" "$CONFIG_FILE"; then
    echo "[KCONFIG-VERIFY] FEHLER: CONFIG_${sym}=y fehlt in ${CONFIG_FILE}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}

require_disabled() {
  local sym="$1"
  CHECKS=$((CHECKS + 1))
  if grep -qE "^CONFIG_${sym}=[ym]$" "$CONFIG_FILE"; then
    echo "[KCONFIG-VERIFY] FEHLER: CONFIG_${sym} darf nicht aktiviert (=y/=m) sein in ${CONFIG_FILE}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}

COMMON_Y=(
  PREEMPT_NONE
  DEVTMPFS
  DEVTMPFS_MOUNT
  TMPFS
  TMPFS_POSIX_ACL
  EFI_PARTITION
  MD
  BLK_DEV_MD
  MD_AUTODETECT
  MD_RAID1
  EXT4_FS
  MQ_IOSCHED_DEADLINE
  SMB_SERVER
  NFSD
  NFSD_V3
  NETFILTER
  NF_TABLES
  NF_TABLES_INET
  IPV6
  NF_TABLES_IPV4
  NF_TABLES_IPV6
  NFT_CT
  NFT_REJECT
  NF_CONNTRACK
)

for sym in "${COMMON_Y[@]}"; do
  require_y "$sym"
done

if [ "$PROFILE" = "ds211j" ]; then
  DS211J_Y=(
    ARM_APPENDED_DTB
    ARM_ATAG_DTB_COMPAT
    SERIAL_8250
    SERIAL_8250_CONSOLE
    CACHE_FEROCEON_L2
    SATA_MV
    MV643XX_ETH
    MARVELL_PHY
    SPI_ORION
    MTD_SPI_NOR
    USB_EHCI_HCD
    USB_EHCI_HCD_ORION
    USB_PRINTER
    RTC_DRV_S35390A
  )
  DS211J_DISABLED=(
    MODULES
    CACHE_FEROCEON_L2_WRITETHROUGH
    SMB_SERVER_SMBDIRECT
    NFSD_V4
    CGROUPS
    SOUND
    DRM
    WIRELESS
  )
  for sym in "${DS211J_Y[@]}"; do
    require_y "$sym"
  done
  for sym in "${DS211J_DISABLED[@]}"; do
    require_disabled "$sym"
  done
else
  QEMU_Y=(
    ARM_AMBA
    SERIAL_AMBA_PL011
    SERIAL_AMBA_PL011_CONSOLE
    PCI
    PCI_VERSATILE
    SCSI
    BLK_DEV_SD
    SCSI_SYM53C8XX_2
    8139CP
    NFS_FS
    NFS_V3
  )
  for sym in "${QEMU_Y[@]}"; do
    require_y "$sym"
  done
fi

if [ "$FAILURES" -ne 0 ]; then
  echo "[KCONFIG-VERIFY] FEHLGESCHLAGEN: ${FAILURES} von ${CHECKS} Kconfig-Pruefungen fuer '${PROFILE}' fehlgeschlagen." >&2
  exit 1
fi

echo "[KCONFIG-VERIFY] OK (${PROFILE}: ${CHECKS}/${CHECKS} Pruefungen bestanden in ${CONFIG_FILE})"

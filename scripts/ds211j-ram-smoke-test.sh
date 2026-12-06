#!/usr/bin/env bash
# Zero-flash-write RAM smoke-test helper for Synology DS211j (UART / TFTP / kwboot)
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  ds211j-ram-smoke-test.sh verify-assets <asset_dir>
  ds211j-ram-smoke-test.sh kwboot [--dry-run] <u-boot.kwb> <serial_dev>
  ds211j-ram-smoke-test.sh print-tftp-guide [--nas-ip 192.168.1.50] [--server-ip 192.168.1.10] [--root-dev /dev/sda1]
  ds211j-ram-smoke-test.sh -h | --help

Subcommands:
  verify-assets     Verify SHA256SUMS.txt, uImage (load/entry + appended DTB), rootfs.tar.gz, and optional U-Boot images.
  kwboot            Validate .kwb header and RAM-boot DS211j over RP2040/USB-TTL UART (never writes to SPI flash).
  print-tftp-guide  Print copy-pasteable U-Boot TFTP RAM-boot/chainload commands and on-device Linux 6.6 checks.
EOF
}

cmd_verify_assets() {
  if [ "$#" -ne 1 ]; then
    echo "Usage: $0 verify-assets <asset_dir>" >&2
    exit 1
  fi

  local asset_dir="$1"
  if [ ! -d "$asset_dir" ]; then
    echo "[SMOKE] FEHLER: Verzeichnis nicht gefunden: ${asset_dir}" >&2
    exit 1
  fi

  if [ -f "${asset_dir}/SHA256SUMS.txt" ]; then
    echo "[SMOKE] Pruefe SHA256SUMS.txt..."
    (cd "$asset_dir" && sha256sum -c SHA256SUMS.txt)
  else
    echo "[SMOKE] Hinweis: Keine SHA256SUMS.txt in ${asset_dir} vorhanden; ueberspringe Pruefsummen-Check."
  fi

  local uimage="${asset_dir}/uImage"
  local rootfs="${asset_dir}/rootfs.tar.gz"
  local chainload="${asset_dir}/u-boot-chainload.uImage"
  local kwb="${asset_dir}/u-boot-ds211j.kwb"

  if [ ! -f "$uimage" ]; then
    echo "[SMOKE] FEHLER: ${uimage} fehlt!" >&2
    exit 1
  fi
  if [ ! -f "$rootfs" ]; then
    echo "[SMOKE] FEHLER: ${rootfs} fehlt!" >&2
    exit 1
  fi

  echo "[SMOKE] Pruefe uImage Header (Load/Entry 0x00008000) & Appended-DTB..."
  local uimage_info
  uimage_info=$(mkimage -l "$uimage")
  printf '%s\n' "$uimage_info"
  printf '%s\n' "$uimage_info" | grep -q "Load Address: 00008000"
  printf '%s\n' "$uimage_info" | grep -q "Entry Point:  00008000"
  python3 -c 'import sys; data = open(sys.argv[1], "rb").read(); assert b"\xd0\x0d\xfe\xed" in data, "FDT-Magic fehlt in uImage"' "$uimage"

  echo "[SMOKE] Pruefe RootFS-Archiv (${rootfs})..."
  tar -tzf "$rootfs" >/dev/null

  if [ -f "$chainload" ]; then
    echo "[SMOKE] Pruefe Chainload-U-Boot (${chainload})..."
    mkimage -l "$chainload"
  fi

  if [ -f "$kwb" ]; then
    echo "[SMOKE] Pruefe Kirkwood .kwb-Image (${kwb})..."
    mkimage -T kwbimage -l "$kwb"
    echo "[SMOKE] SICHERHEITSHINWEIS: u-boot-ds211j.kwb nutzt die ds109-DRAM-Konfiguration und ist auf DS211j"
    echo "[SMOKE]   NICHT hardwareverifiziert. Vor jedem SPI-Flash-Schreibvorgang zuerst im RAM testen (kwboot / TFTP-Chainload)!"
  fi

  echo "[SMOKE] OK: Alle vorhandenen Assets in ${asset_dir} erfolgreich verifiziert."
}

print_kwboot_checklist() {
  cat <<'EOF'
[SMOKE] Sicherheits-Checkliste fuer den RAM-Only UART-Boot (kein Flash-Schreibvorgang!):
  1. RP2040-UART-Bridge (115200 8N1, 3.3V TTL: GP0->RX, GP1<-TX, GND) anschliessen.
  2. In der gestarteten U-Boot-Konsole pruefen:
       => bdinfo      # Muss 128 MiB (0x08000000) RAM melden
       => sf probe    # Muss SPI-NOR-Flash erkennen (nur lesend pruefen!)
  3. Unter Linux erst ein vollständiges Backup aller /dev/mtd*-Partitionen anlegen,
     bevor jemals ueber ein Flash-Update nachgedacht wird.
EOF
}

cmd_kwboot() {
  local dry_run=0
  local positional=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run)
        dry_run=1
        shift
        ;;
      -*)
        echo "[SMOKE] FEHLER: Unbekannte Option fuer kwboot: $1" >&2
        exit 1
        ;;
      *)
        positional+=("$1")
        shift
        ;;
    esac
  done

  if [ "${#positional[@]}" -ne 2 ]; then
    echo "Usage: $0 kwboot [--dry-run] <u-boot.kwb> <serial_dev>" >&2
    exit 1
  fi

  local kwb_image="${positional[0]}"
  local serial_dev="${positional[1]}"

  if [ ! -f "$kwb_image" ]; then
    echo "[SMOKE] FEHLER: .kwb-Image nicht gefunden: ${kwb_image}" >&2
    exit 1
  fi

  echo "[SMOKE] Verifiziere Kirkwood .kwb-Header (${kwb_image})..."
  mkimage -T kwbimage -l "$kwb_image"

  if [ "$dry_run" -ne 1 ]; then
    if ! command -v kwboot >/dev/null 2>&1; then
      echo "[SMOKE] FEHLER: 'kwboot' (Paket u-boot-tools) ist nicht installiert!" >&2
      exit 1
    fi
    if [ ! -c "$serial_dev" ]; then
      echo "[SMOKE] FEHLER: Serielles Geraet '${serial_dev}' existiert nicht oder ist kein Character-Device!" >&2
      exit 1
    fi
  fi

  echo "[SMOKE] Befehl fuer RAM-Boot (DS211j direkt nach Start ausfuehren):"
  echo "  kwboot -t -B 115200 -b \"${kwb_image}\" \"${serial_dev}\""
  print_kwboot_checklist

  if [ "$dry_run" -eq 1 ]; then
    echo "[SMOKE] [DRY-RUN] Validierung abgeschlossen; kein serieller Transfer ausgefuehrt."
    return 0
  fi

  kwboot -t -B 115200 -b "$kwb_image" "$serial_dev"
}

cmd_print_tftp_guide() {
  local nas_ip="192.168.1.50"
  local server_ip="192.168.1.10"
  local root_dev="/dev/sda1"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --nas-ip)
        nas_ip="${2:?--nas-ip requires a value}"
        shift 2
        ;;
      --server-ip)
        server_ip="${2:?--server-ip requires a value}"
        shift 2
        ;;
      --root-dev)
        root_dev="${2:?--root-dev requires a value}"
        shift 2
        ;;
      *)
        echo "[SMOKE] FEHLER: Unbekannte Option fuer print-tftp-guide: $1" >&2
        exit 1
        ;;
    esac
  done

  cat <<EOF
========================================================================
Synology DS211j – Zerstoerungsfreier RAM-Only TFTP Smoke-Test (115200 8N1)
========================================================================
WARNUNG: Alle Befehle unten laden nur in den RAM (kein Flash-Write!).
Voraussetzung: RP2040-UART-Konsole (115200 Baud) & TFTP-Server (${server_ip}).

1) Option A: Linux-6.6-uImage direkt vom Stock-U-Boot aus dem RAM starten
------------------------------------------------------------------------
setenv ipaddr ${nas_ip}
setenv serverip ${server_ip}
setenv bootargs "console=ttyS0,115200 root=${root_dev} rw rootwait"
tftpboot 0x02000000 uImage
bootm 0x02000000

2) Option B: Neues U-Boot per TFTP-Chainload im RAM testen (ohne Flash)
------------------------------------------------------------------------
setenv ipaddr ${nas_ip}
setenv serverip ${server_ip}
tftpboot 0x01000000 u-boot-chainload.uImage
bootm 0x01000000
# Im neuen U-Boot (nur RAM):
#   bdinfo     (128 MiB DRAM pruefen)
#   sf probe   (SPI-Flash-Erkennung lesend pruefen)

3) On-Device Verifikations-Checkliste nach Linux-6.6-Boot
------------------------------------------------------------------------
# RAM-Budget (128 MB) & Page-Cache pruefen:
free -m

# Kirkwood-Hardware-Treiber, Feroceon L2, SATA, GbE, USB/Drucker, RTC & SPI pruefen:
dmesg | grep -Ei 'feroceon|sata_mv|mv643xx|orion-ehci|orion-spi|usblp|s35390a|mtd|spi-nor'

# SPI-Flash-Partitionen inspizieren & vor Aenderungen sichern:
cat /proc/mtd
dd if=/dev/mtd0 of=/tmp/mtd0-uboot-backup.bin bs=64k

# SATA-Laufwerke, Netzwerk, USB-Drucker (Samsung ML-1610), NFS & Firewall pruefen:
lsblk
ip -br addr
ls -l /dev/usb/lp0
showmount -e 127.0.0.1
nft list ruleset
EOF
}

if [ "$#" -lt 1 ]; then
  usage
  exit 1
fi

SUBCMD="$1"
shift

case "$SUBCMD" in
  verify-assets)
    cmd_verify_assets "$@"
    ;;
  kwboot)
    cmd_kwboot "$@"
    ;;
  print-tftp-guide)
    cmd_print_tftp_guide "$@"
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "[SMOKE] FEHLER: Unbekannter Befehl '${SUBCMD}'." >&2
    usage >&2
    exit 1
    ;;
esac

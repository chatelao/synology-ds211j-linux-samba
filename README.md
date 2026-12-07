# Synology DS211j Custom Firmware (Linux 6.6 LTS + musl) – GitHub Actions & QEMU CI

Dieses Repository baut eine minimale, monolithische Linux-6.6-LTS-Firmware (Buildroot + `musl`) fuer die **Synology DS211j** (Marvell Kirkwood `88F6281`, ARMv5, 128 MB RAM) und testet das binaer-identische ARMv5-Userspace vorab automatisiert in **QEMU (`qemu-system-arm`)**.

## Architektur der CI-Pipeline

1. **`lint-configs`**: Prueft alle Shell-Skripte per `shellcheck` und verifiziert kritische Kconfig-Vorgaben (`ksmbd`, `NFSDv3`, `MD_RAID1`, `EFI_PARTITION`, `NF_TABLES`).
2. **`build-and-test-qemu`**: Baut das ARMv5-`arm926t`/`musl`-Userspace gegen den QEMU-`versatilepb`-Kernel, prueft die aufgeloeste Kernel-`.config` per [`scripts/verify-kernel-config.sh`](scripts/verify-kernel-config.sh), injiziert einen ephemeren SSH-Testschluessel und prueft bei exakt **128 MB RAM** sowie 2 virtuellen SCSI-Disks automatisiert Boot, SSH-Login, **RAID-1 (`mdadm` Create, Degraded-Read, Rebuild `[UU]`)**, **NFSv3-Loopback (`/srv/data` rw inkl. `root_squash` & `/srv/media` ro)**, **SMB3 (`ksmbd`)**, **`rsyncd`**, **`p910nd`** sowie OOM-Freiheit.
3. **`build-ds211j-firmware`**: Baut nach erfolgreichem QEMU-Test das produktive DS211j-`uImage` (mit angehaengtem `marvell/kirkwood-ds210.dtb`) sowie `rootfs.tar.gz` samt `SHA256SUMS.txt`, verifiziert die aufgeloeste DS211j-Kernel-`.config` (inkl. `ARM_APPENDED_DTB`, `SATA_MV`, `MV643XX_ETH`, `SPI_ORION`, `USB_EHCI_HCD_ORION`, `USB_PRINTER`, `RTC_DRV_S35390A`) und testet das produktive RootFS erneut vollstaendig in QEMU.

## Hardware RAM-Only Smoke-Test (UART + TFTP / `kwboot`)

> **Wichtig:** `br2-external/configs/ds211j_uboot_defconfig` basiert auf dem Upstream-U-Boot-Board `ds109` und ist auf der **DS211j nicht hardwareverifiziert**. Niemals ungeprueft in den SPI-NOR-Flash schreiben — immer zuerst zerstoerungsfrei im RAM testen!

1. **RP2040 USB-zu-UART-Bridge** (`115200 8N1`, `3.3V TTL`): Firmware aus [`rp2040_uart_to_synology/`](rp2040_uart_to_synology/) auf den Pico flashen (Workflow *Compile RP2040 Sketch*).
2. **Release-Assets lokal vorab pruefen** (inkl. `SHA256SUMS.txt`, `Load/Entry 0x00008000`, Appended-DTB & `.kwb`-Header):
   ```bash
   ./scripts/ds211j-ram-smoke-test.sh verify-assets ./release-assets
   ```
3. **TFTP-Server & UART-Boot unter Windows starten (Release-Skript [`scripts/start-tftp-windows.ps1`](scripts/start-tftp-windows.ps1))** — laedt Tftpd64 Portable (`v4.74`, SHA-256-geprueft), prueft die Windows-Firewall fuer eingehendes UDP (Port 69) und fragt bei Bedarf nach einer Firewall-Freigabe, startet Tftpd64 im Read-Only-Modus (ohne DHCP/DNS/Syslog), erkennt die angeschlossene RP2040-UART-Bridge (`COMx`, `115200 8N1`), sendet die gewaehlten RAM-Only-U-Boot-Befehle (`uImage` oder `chainload`) inkl. TFTP-Erfolgspruefung vor `bootm` und oeffnet direkt die Live-UART-Konsole (`Ctrl+]` zum Trennen):
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1
   # Optional direkt mit COM-Port & Modus:
   powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1 -SerialPort COM4 -BootMode uImage
   # Optional nach dem Test die angelegte Firewall-Regel wieder entfernen:
   powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1 -RemoveFirewallRule
   ```
4. **TFTP RAM-Boot / Chainload-Befehle ausgeben** (startet `uImage` oder `u-boot-chainload.uImage` nur im RAM ohne Flash-Schreibvorgang + On-Device-Checkliste):
   ```bash
   ./scripts/ds211j-ram-smoke-test.sh print-tftp-guide --nas-ip 192.168.1.50 --server-ip 192.168.1.10
   ```
5. **U-Boot ueber UART in den RAM laden (`kwboot`)** — entweder mit dem selbstgebauten Image oder einem via [`scripts/import-bodhi-uboot.sh`](scripts/import-bodhi-uboot.sh) importierten U-Boot-Image:
   ```bash
   ./scripts/ds211j-ram-smoke-test.sh kwboot --dry-run ./release-assets/u-boot-ds211j.kwb /dev/ttyACM0
   ./scripts/ds211j-ram-smoke-test.sh kwboot ./release-assets/u-boot-ds211j.kwb /dev/ttyACM0
   ```

## Schnellstart

```bash
git init
git add .
git commit -m "Initial DS211j Buildroot + QEMU CI"
git branch -M main
git remote add origin https://github.com/<DEIN-USER>/<DEIN-REPO>.git
git push -u origin main
```

Anschliessend unter **Actions -> Build DS211j Firmware & Test in QEMU** den Lauf verfolgen und die fertigen Artefakte (`ds211j-firmware-linux66-musl`) herunterladen.

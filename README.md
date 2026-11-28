# Synology DS211j Custom Firmware (Linux 6.6 LTS + musl) – GitHub Actions & QEMU CI

Dieses Repository baut eine minimale, monolithische Linux-6.6-LTS-Firmware (Buildroot + `musl`) fuer die **Synology DS211j** (Marvell Kirkwood `88F6281`, ARMv5, 128 MB RAM) und testet das binaer-identische ARMv5-Userspace vorab automatisiert in **QEMU (`qemu-system-arm`)**.

## Architektur der CI-Pipeline

1. **`lint-configs`**: Prueft alle Skripte per `shellcheck` und verifiziert kritische Kernel-Flags (`ksmbd`, `NFSDv3`, `MD_RAID1`, `EFI_PARTITION`, `NF_TABLES`).
2. **`build-and-test-qemu`**: Baut das ARMv5-`arm926t`/`musl`-Userspace gegen den QEMU-`versatilepb`-Kernel, startet die Emulation mit exakt **128 MB RAM** und 2 virtuellen SCSI-Disks und prueft automatisiert Boot, **SMB (`ksmbd`)**, **`rsyncd`**, **NFSv3**, **`p910nd`** sowie OOM-Freiheit.
3. **`build-ds211j-firmware`**: Baut nach erfolgreichem QEMU-Test das produktive DS211j-`uImage` (mit angehaengtem `kirkwood-synology-ds211j.dtb`) sowie `rootfs.tar.gz` samt `SHA256SUMS.txt`.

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

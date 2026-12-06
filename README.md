# iOS 16 on the Redmi K40 / POCO F3 (alioth)

English · [中文](README.zh.md)

> **Issues and fixes are welcome.** Found a bug, have a question, or know how something should be fixed? Please
> open an [issue](https://github.com/xiongnemo/hakios-alioth/issues). A fix is welcome right there too: a
> description, a diff or an attached patch. We apply it by hand (behind a boot-arg if it changes how the phone
> behaves) and credit you by name: in the commit, in the [Thanks](#thanks) below and in the documentation of the
> switch it adds. Pull requests are turned off for this repository only because of how this port is developed, not
> because contributions are unwelcome: a patch in an issue gets the same care.
> Phones that differ from a stock K40 (a replacement screen, other non-original parts) are supported on a
> best-effort basis: we cannot test them here, so those fixes depend on your logs and tests.
> The repository's owner is very busy in real life, so issues are read about once every two days: expect a
> turnaround of roughly 48 hours.

The stock iOS 16.5 (20F66) user space on the Redmi K40 / POCO F3 (`alioth`, Snapdragon 870), running on the
open-source XNU kernel with our own boot loader and drivers. It is a port of [HakiOS](https://github.com/oosexgang/hakios-os)
to this phone, built on the Mi 10 port of the same SoC family
([hackios-xnu-kernel-umi](https://github.com/JopangJovan/hackios-xnu-kernel-umi)). HakiOS's own README, for the
project as a whole and its other phones, is [README.hakios.md](README.hakios.md); this phone's code is in
[devices/redmi-k40/](devices/redmi-k40/).

**Nothing is flashed.** The loader goes into RAM through `fastboot boot`, iOS runs from RAM for one session, and a
reboot brings the phone back to its own Android with its data untouched. The system image can also be kept on the
phone itself, as an Android DSU image -- a file Android keeps in its own storage, with no repartitioning (see What
works, Install) -- but starting iOS still takes the computer (a tethered boot). iOS sees the phone as an iPhone X
(`iPhone10,3`).

## Screenshots

Taken on the phone with the side button and volume up. Network names and the phone's own addresses are hidden.

### Games

OpenGL ES 1/2/3 games run on the Adreno 650 in their own process, each in a GPU address space of its own.

<p>
  <img src="docs/alioth/screenshots/games/minecraft-title.png" width="420" alt="Minecraft PE 1.2.10: title screen">
  <img src="docs/alioth/screenshots/games/minecraft-world-1.png" width="420" alt="Minecraft: in a world">
  <img src="docs/alioth/screenshots/games/minecraft-world-2.png" width="420" alt="Minecraft: in a world">
</p>

Minecraft PE 1.2.10: title screen, and in a world at 60 fps.

<p>
  <img src="docs/alioth/screenshots/games/terraria-title.png" width="420" alt="Terraria 1.2: title screen">
  <img src="docs/alioth/screenshots/games/terraria-world-1.png" width="420" alt="Terraria: in a world">
  <img src="docs/alioth/screenshots/games/terraria-world-2.png" width="420" alt="Terraria: in a world">
</p>

Terraria 1.2: title screen, and in a world at 60 fps.

<p>
  <img src="docs/alioth/screenshots/games/sims3-title.png" width="420" alt="The Sims 3 Ambitions: title screen">
  <img src="docs/alioth/screenshots/games/sims3-create-a-sim.png" width="420" alt="The Sims 3 Ambitions: Create a Sim">
  <img src="docs/alioth/screenshots/games/sims3-house.png" width="420" alt="The Sims 3 Ambitions: at home">
  <img src="docs/alioth/screenshots/games/sims3-house-2.png" width="420" alt="The Sims 3 Ambitions: at home">
  <img src="docs/alioth/screenshots/games/sims3-town.png" width="420" alt="The Sims 3 Ambitions: the town">
</p>

The Sims 3 Ambitions (OpenGL ES 1, PVRTC textures decoded on the CPU): title screen, Create a Sim, at home, the
town; 62 fps.

### Graphics

<p>
  <img src="docs/alioth/screenshots/graphics/gpu-check-summary.png" width="260" alt="GPU Check: summary">
  <img src="docs/alioth/screenshots/graphics/gpu-check-scenekit.png" width="260" alt="GPU Check: SceneKit and SpriteKit">
</p>

[GPU Check](https://github.com/xiongnemo/ios-gpu-check) tests every graphics capability a game may need, one at a
time: 81 of 83 passed when these were taken; the two left need Metal, which the port did not have then (see What
works for Metal now).

### System and settings

<p>
  <img src="docs/alioth/screenshots/system/settings.png" width="260" alt="Settings">
  <img src="docs/alioth/screenshots/system/about.png" width="260" alt="About">
  <img src="docs/alioth/screenshots/system/battery.png" width="260" alt="Battery">
  <img src="docs/alioth/screenshots/system/display.png" width="260" alt="Display and Brightness">
  <img src="docs/alioth/screenshots/system/wifi.png" width="260" alt="Wi-Fi">
  <img src="docs/alioth/screenshots/system/bluetooth-pairing.png" width="260" alt="Bluetooth pairing">
  <img src="docs/alioth/screenshots/system/bluetooth-connected.png" width="260" alt="Bluetooth connected">
</p>

Settings; About (iOS 16.5 as an iPhone X); Battery, from the phone's fuel gauge; Display & Brightness; Wi-Fi;
Bluetooth pairing with another phone, then connected.

### Bluetooth keyboard and mouse

<p>
  <img src="docs/alioth/screenshots/system/bluetooth-keyboard-notes.png" width="260" alt="Notes, typed on a Bluetooth keyboard, with the mouse pointer">
  <img src="docs/alioth/screenshots/system/bluetooth-keyboard-mouse.png" width="260" alt="Bluetooth: a keyboard and a mouse connected">
</p>

A Bluetooth LE keyboard and a Logitech MX Master 2S, paired in Settings: typing in Notes, and the mouse's pointer
(the white ring, AssistiveTouch's pointer as on an iPhone). Both show their battery level. Built in since
2026-11-30 (images built from then on; see [the boot-args](docs/alioth/boot-args.md#bluetooth-keyboards-and-mice)).

<p>
  <img src="docs/alioth/screenshots/system/usb-disk-filza.png" width="260" alt="Filza: a USB SSD's FAT32 partition, 22 items, 28.8 GB free">
  <img src="docs/alioth/screenshots/system/usb-disk-files-location.png" width="260" alt="Files, Browse: the USB SSD's FAT32 partition, OPENCORE, under Locations with the external-drive icon">
</p>

USB host (OTG) mass storage: a 128 GB SSD in a USB enclosure on a USB-C OTG adapter, its FAT32 partition mounted
read only (`usbmsc=1`) and browsed in Filza, a file manager from its own repository (2026-12-03; the NTFS partition
as well). In the Files app the disk shows up under Locations as a drive of its own, the way an iPhone shows one
(2026-12-04, right; `usb_live=1`, started by hand for now), but opening it does not list its items yet (Not yet).
One file name is hidden.

### Cellular (a community port, work in progress)

<p>
  <img src="docs/alioth/screenshots/community/baseband-cellular.png" width="260" alt="Settings, Cellular: cellular data on, the carrier Vivo, 4G in the status bar">
  <img src="docs/alioth/screenshots/community/baseband-about.png" width="260" alt="About: Carrier VIVO 54.1, the modem's firmware SDX55_RMTEFS_PACK">
</p>

Cellular through the K40's external SDX55 modem -- a SIM, 4G and mobile data -- on a contributor's own K40, with
their port built on kit-v1.7.2 (port and screenshots by `Otávio Henrique` ([@otaviomoraiis](https://t.me/otaviomoraiis) on Telegram),
2026-12-03). Merged into this repository on 2026-12-05, off by default. On our phone, which has no SIM, its first
run brought the modem up and connected iOS's CommCenter to it; a modem fault on the first data channel was
recovered by restarting the modem. Calls, SMS and mobile data with a SIM are not tried here yet. The device
identifiers in About are blacked out.

### NFC: reading cards

<p>
  <img src="docs/alioth/screenshots/nfc/bank.png" width="200" alt="NFC Reader: a bank card with two payment applications, eftpos and Visa Debit, its number masked">
  <img src="docs/alioth/screenshots/nfc/unionpay.png" width="200" alt="NFC Reader: a UnionPay card and the transaction log the card keeps, masked">
  <img src="docs/alioth/screenshots/nfc/amex.png" width="200" alt="NFC Reader: an American Express card from China, two applications, masked">
  <img src="docs/alioth/screenshots/nfc/jcb.png" width="200" alt="NFC Reader: a JCB credit card, masked">
  <img src="docs/alioth/screenshots/nfc/mastercard.png" width="200" alt="NFC Reader: a Mastercard with two applications, masked">
  <img src="docs/alioth/screenshots/nfc/t-union.png" width="200" alt="NFC Reader: a China T-Union card, its balance and rides">
  <img src="docs/alioth/screenshots/nfc/icoca.png" width="200" alt="NFC Reader: an ICOCA, its balance and rides with their fares">
  <img src="docs/alioth/screenshots/nfc/opal.png" width="200" alt="NFC Reader: an Opal card, its balance and the last tap">
  <img src="docs/alioth/screenshots/nfc/myki.png" width="200" alt="NFC Reader: a Myki card, its number only">
</p>

[NFC Reader](https://github.com/xiongnemo/ios-nfc-reader) reading real cards on the phone (2026-12-05): a bank card (both of its payment
applications), a UnionPay card (with the transaction log it keeps), American Express, JCB and Mastercard cards, a China T-Union card, an ICOCA, an Opal and a Myki. The phone's NFC chip, an NXP SN100, is driven by
this port's own NCI driver (`/dev/hakios-nfc`, on by default); the app only reads what a card shows to any reader.
Card numbers and ids, stations, terminals and dates are pixelated.

Other apps can read cards too, through Apple's Core NFC (`NFCTagReaderSession`: ISO 7816 and FeliCa tags): the
port has its own stand-in for iOS's nfcd, on by default (`corenfc=0` turns it off). NDEF sessions, ISO 15693
tags and the scanning sheet are not there yet.

### Accessibility

<p>
  <img src="docs/alioth/screenshots/accessibility/assistivetouch.png" width="260" alt="AssistiveTouch menu">
  <img src="docs/alioth/screenshots/accessibility/control-center.png" width="260" alt="Control Center with the AssistiveTouch button">
  <img src="docs/alioth/screenshots/accessibility/color-filters.png" width="260" alt="Color Filters: grayscale">
  <img src="docs/alioth/screenshots/accessibility/classic-invert.png" width="260" alt="Classic Invert on">
  <img src="docs/alioth/screenshots/accessibility/night-shift.png" width="260" alt="Night Shift">
  <img src="docs/alioth/screenshots/accessibility/auto-brightness.png" width="260" alt="Auto-Brightness">
</p>

AssistiveTouch and its menu; Control Center with the AssistiveTouch button; Color Filters; Classic Invert; Night Shift;
Auto-Brightness. Invert, Color Filters and Night Shift are done by the display engine's colour correction, as on an
iPhone, so screenshots do not show their colours: the screen does.

Tap to Wake (Settings > Accessibility > Touch) works as on an iPhone and starts off here: iOS has no proximity
sensor on this phone yet, so a touch in a pocket would wake it, and the side button does that until the switch is
turned on. iOS also knows the phone has no Home button: Accessibility shows a Side Button page, as on an iPhone X.

### Sensors

<p>
  <img src="docs/alioth/screenshots/sensors/sensor-check-light.png" width="260" alt="Ambient light and proximity">
  <img src="docs/alioth/screenshots/sensors/sensor-check-motion.png" width="260" alt="Motion sensors">
  <img src="docs/alioth/screenshots/sensors/sensor-check-power.png" width="260" alt="Battery, thermal state, microphone, cameras">
  <img src="docs/alioth/screenshots/sensors/sensor-check-display.png" width="260" alt="Orientation, volume buttons, display">
  <img src="docs/alioth/screenshots/sensors/sensor-check-touch.png" width="260" alt="Touch and haptics">
</p>

[Sensor Check](https://github.com/xiongnemo/ios-sensor-check) lists every sensor and hardware input an app can
reach, live: ambient light, accelerometer, gyroscope, device motion, battery, thermal state, microphone, cameras,
the display at 121 fps, touch and haptics.

### Apps from elsewhere: a Telegram client

<p>
  <img src="docs/alioth/screenshots/apps/nagram-chat-1.png" width="260" alt="Nagram (a Telegram client): a group chat">
  <img src="docs/alioth/screenshots/apps/nagram-chat-2.png" width="260" alt="Nagram: the same group chat">
</p>

[Nagram](https://github.com/NextAlone/Nagram-iOS), an open-source Telegram client, installed from its unsigned GitHub
release: the installer signs what it installs ad hoc, with the entitlements such an app needs (its app group, iCloud,
keychain), so it opens with its shared data, logs in and chats. Other people's names and pictures are hidden.

### GPS

<p>
  <img src="docs/alioth/screenshots/gps/system-check-gps.png" width="260" alt="System Check: GPS satellites, their signals and the fix">
</p>

[System Check](https://github.com/xiongnemo/ios-system-check)'s GPS tab: the satellites the modem's receiver sees
(GPS, BeiDou, GLONASS, Galileo, QZSS) with their signal strengths, its fix, and the same fix as iOS's location
services give it to apps. The position itself is hidden.

## What works

Each item has been checked on the phone.

| Area | |
|---|---|
| Display | 120 Hz (the panel's TE every 8.2 ms); brightness; dark mode; rotation |
| Accessibility | AssistiveTouch (the button, its menu, Control Center from it); Bold Text; Smart and Classic Invert; Color Filters (grayscale, the colour-blindness filters, tint); Night Shift; Auto-Brightness from the ambient light sensor. The colour effects are made by the display engine's colour correction, as on an iPhone |
| Graphics | The compositor and applications on the Adreno 650 through Mesa (freedreno): OpenGL ES 1, 2 and 3, GLKit, SceneKit, SpriteKit, Core Image; PVRTC textures decoded on the CPU; a GPU address space per process; a hung GPU is reset after about 2 s |
| Metal | Installed apps get a Metal device (this port's own driver, on the Adreno 650): Map draws with Metal at about 60 fps; SceneKit, SpriteKit, Core Image and Flutter run on it; System Check passes 95 of its 98 Metal tests (the one failure: no Metal plug-in published on the accelerator service, by design) |
| Modem and GPS | The external Snapdragon X55 modem is booted by the kernel over PCIe (MHI, Sahara, QRTR, QMI). GPS, BeiDou, GLONASS, Galileo and QZSS fixes go into iOS's location services, for every app; with assistance (network time, XTRA orbits, a Wi-Fi position) the first fix comes in 41–63 s. About shows the IMEI; Settings has its Cellular row. The cellular code (a community port, above) is merged, off by default; no SIM in our phone |
| Input | Touch screen with multitouch, power and volume buttons, vibration; Tap to Wake as on an iPhone (off by default here). Replacement (non-original) screens are best effort: one with a FocalTech touch part works with [`touch_crc0=1`](docs/alioth/boot-args.md) |
| Sound | Speakers (CS35L41), microphone (Voice Memos records) |
| Wi-Fi | Joins the network configured at build time, 5 GHz preferred; networks can also be chosen and switched in Settings > Wi-Fi (scan, password, switch: [SunStarJ](https://github.com/SunStarJ)'s work), and a package can be built with no network in it (`wifi_file=0`) |
| Bluetooth | Discoverable, scan, pairing, Bluetooth audio to speakers and headphones; Bluetooth LE keyboards and mice (pairing, typing, the pointer, their battery level) |
| Cameras | Camera.app preview and photos: the main camera (IMX582, autofocus) and the front one (S5K3T2); the ultra-wide (IMX355) or the macro (S5K5E9) as the back camera instead, chosen at boot |
| Flashlight | From Control Center |
| Power | Battery level and charging; the cores' and the GPU's speed follow the load; the panel sleeps with the screen off |
| Sensors | Ambient light, accelerometer, gyroscope, device motion, compass (true north with location) through the sensor DSP |
| Location | The modem's GPS (above), and Wi-Fi positioning through Apple's location service |
| NFC | Reading cards: the phone's NXP SN100 through this port's own NCI driver (`nfc=2`, on by default since 2026-12-05) and the [NFC Reader](https://github.com/xiongnemo/ios-nfc-reader) app -- bank cards (EMV, every payment application on the card), China T-Union, Japan's IC cards (Suica, ICOCA, PASMO ... with station names), Opal, and Myki's number; each read from a real card (screenshots above). Read only: no card emulation, no payments (no Apple Pay), no writing to tags. Other apps read cards through Apple's Core NFC (`NFCTagReaderSession`: ISO 7816 and FeliCa tags), served by this port's stand-in for nfcd (on by default; `corenfc=0` turns it off) |
| USB | The PC sees an iPhone: pairing ("Trust This Computer", asked again at every boot), files over AFC. USB host (OTG): wired keyboards and mice, through an adapter or a hub, plugged in and out while iOS runs -- typing, the pointer, Caps Lock's light, the volume keys; the phone switches between host and device by itself (`usb=3`). USB disks (`usbmsc=1`, read only): FAT32, NTFS, exFAT, HFS+ and APFS partitions mounted when plugged in -- a 128 GB SSD behind a hub, its FAT32 and NTFS read on 2026-12-03; a file manager such as Filza browses them (screenshots above); in the Files app a disk appears in "On My iPhone" (its folders) and, with `usb_live=1` started by hand, under Locations as a drive of its own, but neither lists its items yet (Not yet) |
| Install | The system image on the phone's own storage as an Android DSU image: installed from Android (`gsi_tool`, root), unencrypted on the storage, no repartitioning, nothing of Android's moved, removed again with `gsi_tool wipe`; the loader reads it in 2.3 s instead of the 2.3 GB upload. The boot is still tethered: the loader itself goes in from the computer with `fastboot boot`. On the development phone with its tools; the kit's `start.bat` does not use it yet |
| Apps | Unsigned, decrypted IPAs install from the PC at boot or with the on-phone installer; an app's data (a login, say) can be saved to the PC and is put back when it is installed at the next boot |
| Terminal | [Term](https://github.com/xiongnemo/ios-terminal) (ours, Termux-like) or NewTerm, with bash and the Procursus packages in `/var/jb`: `apt update`, `apt install`, the usual command-line tools. With the HFS+ data volume below the prefix and what apt installs stay between boots. In images built with `JB_ROOT=1` (first run 2026-12-03) |
| Data on the phone | With the DSU install, iOS's data volume (`/private/var`) can be an HFS+ volume on the phone's own storage instead of a RAM disk: about 48 GiB (Settings shows 52 GB), journaled, kept as it is written -- photos, apps and their data are there after a restart, with no save step. Off by default (`var_hfs=`, [boot-args](docs/alioth/boot-args.md#persistence-ios-s-data-on-android-s-dsu)); the first runs were on 2026-12-02, the kit does not use it yet |

<p align="center">
  <img src="docs/alioth/screenshots/system/about-data-volume.png" width="420" alt="Settings, About: Capacity 52 GB, Available 50.37 GB, Photos 1 -- the HFS+ data volume after a restart">
</p>

Apps written for this port: [System Check](https://github.com/xiongnemo/ios-system-check) (GPU Check, Sensor Check and
Motion Test in one, with Metal and GPS tabs), [Map](https://github.com/xiongnemo/ios-map) (OpenStreetMap) and
[Term](https://github.com/xiongnemo/ios-terminal) (a terminal in the manner of Termux: extra keys, sessions, the
package manager's bash) and [NFC Reader](https://github.com/xiongnemo/ios-nfc-reader) (bank and transit cards). Their IPAs are on each repository's Releases page.

## Not yet

- The system's own programs (the home screen, the compositor) draw with OpenGL ES, not Metal; Apple's Maps and Measure
  are left out of the system image.
- **iOS's data on the storage by default**: the HFS+ data volume (What works, "Data on the phone") needs the DSU install and is still switched on by hand (`var_hfs=`); without it the data volume is a RAM disk, empty at every boot. Not yet in the kit.
- **Starting without a computer** (an untethered boot): not yet. The loader would have to start from the phone's own
  boot partition, and the one free for it is the other A/B slot's -- but on this phone a switch of slots also moves
  the boot firmware to the other slot, whose firmware is not installed here.
- USB disks in the Files app: a disk shows up under Locations as a drive of its own (2026-12-04, `usb_live=1`, started by hand) and "On My iPhone" lists its folders, but a disk's items are not listed: under the reads of Files' extension the drive drops off USB, the blocker now; mounting it by itself when it is plugged in is still to do. Filza browses the disks. Writing to them (`usbmsc_write=1`) not tried. A disk's Location left from an earlier boot is removed at the next start.
- Cellular with a SIM (calls, SMS, mobile data) on our phone: the code is merged (above), but there is no SIM here to try it. NFC beyond reading cards: card emulation, Apple Pay, NDEF and ISO 15693 in Core NFC. The fingerprint sensor, the proximity sensor.
- Power: with the screen off the panel sleeps and the GPU is powered off, but the display engine stays powered and the
  cores have no deep idle yet: about 450 mA from the battery with the screen off (2026-12-05), about 10 hours from full.

How each part works, what was measured and what comes next: [docs/alioth/status.md](docs/alioth/status.md).
The boot-args -- which are on by default, which are in the daily line, and the ones that stay off until given: [docs/alioth/boot-args.md](docs/alioth/boot-args.md).

## The phone it is developed on

This port is developed and tested on one phone, and parts of it are still fitted to that phone rather than read from
yours:

| | |
|---|---|
| Model | Redmi K40, `M2012K11AC` (China), `hwc=CN`, SKU `nfc` |
| Memory, storage | 12 GB RAM, 256 GB UFS |
| Android on it | PixelOS 17.0 (Android 17, the build of 2026-11-12) |
| Modem firmware | `2.5.c1-gl-21664.3-0307_0159_075a1c585d` (Android's baseband version) |
| `reserved-memory` | as in [`prebuilt/device-tree.dtb`](devices/redmi-k40/prebuilt/device-tree.dtb): `removed_region@80b00000` (0x5300000 long), then `pil_gpu_region@8681a000`, `pil_slpi_region@88c00000`, `pil_adsp_region@8bb00000` among the others |

What is fitted to this phone so far:

- The device tree the boot stage hands the kernel is this phone's (`devices/redmi-k40/prebuilt/device-tree.dtb`), not
  your phone's.
- Three drivers put their firmware at addresses taken from this phone's `reserved-memory`: the GPU's zap shader
  (`pil_gpu_region`, `0x8681a000`), the sensor DSP (`pil_slpi_region`, `0x88c00000`) and the audio DSP
  (`pil_adsp_region`, `0x8bb00000`). Firmware can move these regions: on an 8 GB K40 with HyperOS 1.0 global firmware
  every region from `pil_camera_region` up is `0x5c00000` higher, and the GPU stalled at its start until it was given
  the right address ([#1](https://github.com/xiongnemo/hakios-alioth/issues/1)). Taking them from your own phone is
  planned.

To compare yours, in Android: `adb shell ls /proc/device-tree/reserved-memory/` lists the regions with their
addresses (no root needed); with root, `adb shell su -c 'cat /sys/firmware/fdt' > fdt.bin` gives the whole tree
(`dtc -I dtb -O dts fdt.bin`).

**If you try it on your own phone and something goes wrong, please
[open an issue](https://github.com/xiongnemo/hakios-alioth/issues).** Say which phone it is (model, RAM, region,
Android and firmware version) and what happened, and attach your `reserved-memory` list. Leave out anything personal:
the serial number, IMEI, Wi-Fi names and passwords, Bluetooth and MAC addresses.

## Getting a package you can boot

> The kits: [Releases](https://github.com/xiongnemo/hakios-alioth/releases) (`alioth-kit-<version>.zip`). Built by
> [the kit workflow](.github/workflows/kit.yml) from a tag `kit-v<version>`.

A bootable package has two halves, and only one of them can be published.

**What GitHub Actions builds** (from this repository's sources alone, published on the Releases page as
`alioth-kit-<version>.zip`):

| Folder | What is in it |
|---|---|
| `kernel/` | The XNU kernel with this phone's drivers |
| `userland/` | Our programs and libraries for iOS (OpenGL ES on Mesa, the USB daemon, the IPA installer and the rest), Mesa's OSMesa library, and the apps written for this port |
| `boot/` | The UEFI stage for this phone (Project Silicium) and its boot shim |
| `assemble/` | The scripts that make the other half on your computer, and `start.bat` |

**What is made on your computer**, because it cannot be redistributed: the system image (Apple's iOS files), the
phone's firmware (the vendor's), the loader's iPhone identity (taken from Apple's device tree) and your Wi-Fi password.

What you need: a Redmi K40 / POCO F3 with its bootloader unlocked, USB debugging on and root in Android (Magisk or the
like: the DSPs' firmware, the Bluetooth firmware and the sensors' calibration are readable by root only; nothing is
written to the phone); a PC with Windows 10 or 11 and WSL, or Linux; about 15 GB of free disk space; an Internet
connection. Your phone may differ from the one this is developed on: see
[The phone it is developed on](#the-phone-it-is-developed-on) above.

1. Download the kit from the Releases page and unpack it.
2. With the phone in Android and connected, run `assemble.bat` (or `assemble/assemble.sh` on Linux). It
   - downloads the iOS 16.5 IPSW for the iPhone X (`iPhone10,3`) from Apple's public servers and builds the system
     image from it, without decrypting or circumventing anything;
   - pulls the firmware the drivers need (GPU, audio, Wi-Fi, Bluetooth, sensors, cameras) from the phone's own Android;
   - asks for the Wi-Fi network iOS should join;
   - makes the loader's identity from the IPSW and builds the boot image;
   - writes the package folder, `ios-alioth-k40/`.
3. Run `start.bat` in that folder with the phone in Android. Nothing is flashed; a reboot brings Android back.

Keep the package to yourself: it holds Apple's files, the vendor's firmware and your Wi-Fi password.

## Not in this repository

Apart from the screenshots above, no file of iOS: you build the system image from your own copy of the iOS 16.5
IPSW. No vendor firmware either (it is pulled from your own phone), and no keys, certificates or activation. Signing
in to an Apple account is not possible and not a goal.

## Thanks

[HakiOS](https://github.com/oosexgang/hakios-os) (the kernel, loader and user space this is built on),
[hackios-xnu-kernel-umi](https://github.com/JopangJovan/hackios-xnu-kernel-umi) (the Mi 10 port),
[Project Silicium](https://github.com/Project-Silicium/Mu-Silicium) (the UEFI stage), [ios-alioth](https://github.com/MrMoxing/ios-alioth)
(the first boot package for this phone, which this started from), FFT-infra's QcomXnuUsbDebug (the USB device driver)
and [Mesa](https://mesa3d.org/) (freedreno).

Cellular on this phone: `Otávio Henrique` ([@otaviomoraiis](https://t.me/otaviomoraiis) on Telegram), whose SDX55 port (on kit-v1.7.2, from the
Mi 10 / Mi 10S cellular bridge) is merged here (2026-12-05, off by default), the screenshots above included.

Touch on a replacement screen with a FocalTech part: [@areltiyan](https://github.com/areltiyan), who found that its reports carry 00 00 where the
CRC belongs and wrote the fix (`touch_crc0`, [issue #4](https://github.com/xiongnemo/hakios-alioth/issues/4)).

Wi-Fi networks chosen and switched in Settings: [SunStarJ](https://github.com/SunStarJ).

Reports that moved this port forward: [@Potato4096](https://github.com/Potato4096) ([issue #1](https://github.com/xiongnemo/hakios-alioth/issues/1): USB host mode, for a phone whose touch panel had died), [@Sucharek233](https://github.com/Sucharek233) ([issue #2](https://github.com/xiongnemo/hakios-alioth/issues/2): a mainline Linux port with a working modem, pointers for cellular) and [@jiesenx](https://github.com/jiesenx) ([issue #3](https://github.com/xiongnemo/hakios-alioth/issues/3): the first replacement FocalTech screen, whose logs got its touch working).

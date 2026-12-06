# Technical status

English · [中文](status.zh.md)

State of the Redmi K40 / POCO F3 (`alioth`, Snapdragon 870 / SM8250) port as of December 2026. Every "works" here
was checked on the phone; numbers are measurements from it.
The boot-args added in November are listed in [boot-args.md](boot-args.md): the code's own defaults since November 26, the haptics' defaults, the daily line since November 29 (`devices/redmi-k40/boot.args`), and the ones that stay off until given.

## How it boots

1. From Android, `adb reboot bootloader`, then `fastboot boot` of one image: a boot shim, the UEFI stage for this
   phone, our loader and the phone's device tree. The stock bootloader runs it from RAM; nothing is written.
2. The loader speaks fastboot over USB (its own DWC3 driver, about 40 MB/s). It takes the system image into RAM --
   over USB (`fastboot stage`, 2.3 GB in about 56 s), or from the phone's own storage where it is installed as an Android
   DSU image (`oem dsu load`, 2.3 s) -- and then the payload: kernel, root disk and arguments.
3. XNU (`xnu-8796.121.2` with the HakiOS patch and this phone's drivers) starts on seven cores
   (`bootcpu=7 cpus=7`). The eighth stays with the loader, which keeps its USB link during development runs:
   the kernel log, screenshots and the end of a run. In the release the USB controller goes to iOS instead.
4. The root disk holds our programs, launchd jobs and the phone's firmware. The system image is the stock iOS 16.5
   (20F66) file system for the iPhone X, built from the IPSW, mounted read-only. The data volume is a RAM disk (or, with the DSU install and `var_hfs=`, an HFS+ volume on the storage).
5. When a run ends the kernel hands the hardware back and returns to the loader; a reboot starts Android.

The one-click release does all of this from a PC script; development runs do it step by step.

## Kernel drivers

| Part | How | State |
|---|---|---|
| Display | DSI video panel 1080 x 2400 at 120 Hz. iOS's frames go straight to the display engine: page flips of pipe VIG0 between two scan-out slots in the display's reserved memory, scaled from 1125 x 2436 by the engine (no CPU copy). Frames are paced on the panel's TE (8.24 ms). The colour correction block (DSPP PCC) does Invert Colors, Color Filters and Night Shift. Brightness by DCS. With the screen off the panel is put to sleep (DCS) and the frame clients wait. | Works |
| GPU | Adreno 650 brought up by the kernel itself: GMU, SMMU page tables, ring buffer, the SQE microcode from the phone's firmware; 370–670 MHz, chosen every 50 ms from its busy time and voted to the GMU. Mesa's freedreno talks to it through an msm-style interface (buffers, submissions, fences, IOSurface import). Every client has its own GPU address space: before a client's commands the core is let go idle and the SMMU context gets that client's tables. | Works |
| Touch, keys, haptics | FocalTech touch controller with multitouch; power and volume keys from the PMIC; vibration motor. While the panel sleeps a touch does what iOS's Tap to Wake says (`touch_wake=3`, the default since 2026-12-05): the setting off, nothing; on, a tap wakes the phone | Works |
| Sound | The audio DSP started and driven over APR; two CS35L41 amplifiers; the WCD938x codec's microphone over SoundWire | Works |
| Wi-Fi | PCIe and MHI to the Qualcomm Wi-Fi chip, its firmware, Linux's ath11k under a compatibility layer; joins WPA2 networks, prefers 5 GHz; Settings scans, joins and switches networks through iOS's own wifid ([SunStarJ](https://github.com/SunStarJ)) | Works |
| Bluetooth | HCI over UART at 921600 baud, firmware and NVM loaded; iOS's own bluetoothd on top | Works, including audio |
| Cameras | Titan 480 IFE-lite path into memory, power through the PM8008; four sensors (IMX582 wide, S5K3T2 front, IMX355 ultra-wide, S5K5E9 macro) with colour tuning made from Android's files | Works; one back camera per boot |
| Flashlight | PM8150L flash module | Works |
| Sensors | The sensor DSP (SLPI) started; FastRPC and its sensor service: ambient light, accelerometer, gyroscope, magnetometer, rotation vector, orientation | Works |
| Battery | The fuel gauge: level and charging state | Works |
| USB | DWC3 in device mode: a serial port for development, or an iPhone with Apple's usbmux for the PC (pairing, AFC; "Trust This Computer?" at every boot); in host mode (OTG) libpayload's xHCI stack with HID keyboards and mice, hubs, LEDs and media keys, the role chosen by what is on the port (`usb=2`/`usb=3`) | Works, the cable pulled and put back too |
| CPU | Frequency scaling by load (every 20 ms, full speed at a touch) and thermal limits on seven cores | Works |
| Modem | The external SDX55 over PCIe: powered on from the PMIC and GPIOs, its boot loader fed over MHI's BHI (MSI on first, or its PBL refuses the image), then Sahara (12 images), mission mode, QRTR (64 services), the AP's TFTP server for its configuration files, DMS (the IMEI, kept off every log) and online. A launchd job answers CoreTelephony in CommCenter's place, so About shows the IMEI and Settings its Cellular row. Boot-args `dt_baseband=1 mdm_step=6 mdm_msi=1 mdm_loc=1 mdm_opmode=0 mdm_listen=86400`; it needs the phone's modem partitions and the modem configuration from Xiaomi's ROM, which a kit package does not copy yet. Cellular (a community port, merged 2026-12-05, off by default): `dt_baseband=1 mdm_step=6 mdm_msi=1 mdm_irq=1 mdm_cc=1 sbx=2`; on our phone, without a SIM, the modem comes up and CommCenter connects | Works without a SIM |
| GPS | QMI LOC: a GNSS session of our own (GPS, BeiDou, GLONASS, Galileo, QZSS), with the time, XTRA predicted orbits and a Wi-Fi position injected; the fixes go to iOS's location services (CoreLocation's simulation path), the satellites to apps through `sysctl kern.hakios.gnss`. First fix: 716 s with no help, 41–63 s with all of it | Works |
| NFC | The NXP SN100 (NCI 2.0, firmware 10.36) on I2C, done by hand on its GPIOs at 100 kHz: the vendor's handshake, then polling for NFC-A, NFC-B and NFC-F only while a program waits, ISO-DEP and FeliCa frames with NCI credits; `/dev/hakios-nfc` for apps (`nfc=2`, on by default since 2026-12-05). The app: [NFC Reader](https://github.com/xiongnemo/ios-nfc-reader). Core NFC for other apps: `corenfc_server`, a stand-in for iOS's nfcd under the stock Mach service name, answers `NFCTagReaderSession` (ISO 7816 and FeliCa tags) over `/dev/hakios-nfc` (on by default since 2026-12-05; `corenfc=0` off) | Works (reading cards; Core NFC tag sessions) |
| Fingerprint, proximity | — | Not started |
| USB storage (OTG) | Mass storage on the host stack, read only (`usbmsc=1`): FAT32 and NTFS (Apple's own drivers), exFAT (ours, read only), HFS+ and APFS, mounted when plugged in; Filza browses them. In the Files app a disk appears in "On My iPhone" and, with `usb_live=1` (by hand for now), under Locations as a drive of its own, through iOS's user-space file system service | Works read only (Filza); Files lists no items yet: the drive drops off USB under the reads of Files' extension |

## User space

- **OpenGL ES.** `EAGLContext` is ours, on Mesa (OSMesa with freedreno), both for the compositor (backboardd) and,
  in their own process, for apps: ES 1, 2 and 3, `CAEAGLLayer` frames handed to the compositor as IOSurfaces without
  a copy, sharegroups, GLKit's texture loader, Core Video texture caches. iPhone-only formats are filled in: PVRTC
  textures are decoded on the CPU, the APPLE multisample and BGRA extensions are provided. Presents are capped at
  62 per second, as on a 60 Hz iPhone.
- **Libraries injected into SpringBoard, backboardd and apps** fill the gaps between an iPhone and this phone:
  the ambient light sensor as a HID service for automatic brightness, device motion and heading for Core Motion and
  Core Location (true north from the WMM2025 magnetic model), rotation, the camera's sensor selection.
- **Apps without signatures** install through LaunchServices: from the PC at every boot, or with an on-phone
  installer.
- **Accessibility**: iOS's accessibility bundles are in the system image, so AssistiveTouch, Bold Text and the rest work; the display's colour settings (Invert, Color Filters, Night Shift) reach the display engine's colour correction through the framebuffer driver, as on an iPhone.
- **USB as an iPhone**: our usbmux daemon carries the PC's connections to lockdownd and the services it starts.
- **Core NFC**: `corenfc_server` stands in for iOS's nfcd under its Mach service name and answers apps' tag reader sessions with CoreNFC's own XPC interfaces, over the port's NFC driver (on by default; `corenfc=0` off).
- **The device tree iOS reads** comes from the loader. Since 2026-12-05 it has an iPhone X's `/buttons`
  (home-button-type 2: no Home button, the side button) and a `multi-touch` node with `ttw-supported`, so
  MobileGestalt answers HomeButtonType 2 and DeviceSupportsTapToWake yes, and Settings shows Tap to Wake and a Side
  Button page (`dt_buttons=0` on the loader's line: neither node). On the kept data volume MobileGestalt's answer
  cache is removed at every boot, so a newer loader's tree counts at once.
- **Logs kept on the phone**: `logsave` keeps the whole console in `/private/var/log/hakios` (kept data volume); with
  `logsave_rotate=N` in segments of N MB, packed to `.gz` while the phone is idle (2026-12-05: 21 older files packed
  in one idle spell).

## Measurements

| What | Value |
|---|---|
| Panel refresh | 120 Hz (TE every 8.24 ms), 121.4 frames a second measured in an app |
| Scrolling with a finger down | about 75 % of frames at the 120 Hz pace, the rest about 16 ms |
| Compositor CPU time per frame | about 3.1 ms |
| Minecraft PE 1.2.10 / Terraria 1.2 / The Sims 3 Ambitions | 60.6 / 60.6 / 62 frames a second (62 is the cap) |
| System Check | GPU tab 83 of 83; Metal tab 95 of 98 (the one failure: no Metal plug-in published on the accelerator service, by design; 2 skipped) |
| GPU address spaces | 6 clients, 33 012 switches in 25 minutes, none refused, no SMMU fault; a present costs the same 0.2–0.5 ms as without |
| Wi-Fi throughput (TCP, the phone and a computer on the same 5 GHz network) | phone to computer 309–426 Mbit/s, computer to phone 112–181 Mbit/s; ping 2–3 ms on average. With `wifi_he=1` (Wi-Fi 6, on by default since November 26) the access point sends HE MCS 9 on two streams at 80 MHz instead of VHT; TCP stays the same |
| System image | 2.6 GB, in RAM for the whole session (with the legal documents and the Chinese keyboard's language data since November 23) |
| Memory for iOS | 11 GB of a 12 GB phone (the whole free block from 0xc0000000; the rest is firmware's and the loader's); with the bundled apps installed iOS still has about 5.5 GB available, and the data volume (sized by memory) can grow to about 8 GB. 6 and 8 GB phones get their own largest block (not tried on one). |
| Battery current with the frequency scaling and the panel sleep (on USB, so differences only) | home screen at rest 239 → 147 mA, Minecraft 443 → 296 mA, screen off about 180 mA less; frame rates and the scrolling pace unchanged |
| Wakeups of our drivers' threads at rest (home screen, the modem's GNSS session on) | about 7,900 a second as shipped; about 2,000 with the polling boot-args of November 22–24 (`idle_set=1`, on by default since November 26, turns them on: `glink_idle`, `glink_follow`, `wifi_idle`, `sound_idle`, `bt_idle`, `mdm_idle`, `wifi_wq_idle`, `haptic_idle`, `sound_feed_wait`, `net_idle`, `mic_idle`, `torch_idle`; `idle_set=1` turns all of them on at their measured values), each thread waiting for its own event instead of looking every few milliseconds; Wi-Fi throughput, sound, Bluetooth and the modem's traffic the same |
| All kernel threads' wakeups at rest with the boot-args of November 25–26 (in the daily line since November 29; the census 10 minutes after Wi-Fi joined) | 4,027 a second with the daily line (`idle_set=1` on); 2,079 with `umi_wifi_irq=2 wifi_idle=50 wifi_mon_ms=100 mdm_irq=1` (Wi-Fi and the modem by their interrupts); 1,585 with `glink_irq=1` too (the two DSPs' doorbell interrupt); 1,417 with `bt_irq=1` too (the Bluetooth UART's interrupt). Measured one at a time on top: `gov_idle=100` (the CPU governor 47.8 → 11.1), `gpugov_idle=1` (the GPU governor 19.6 → 1.2), `sound_pause=10` (the sound feeder and the audio DSP's link 150 → 2). Ping, throughput, sound, Bluetooth, the light sensor and GNSS the same. All of them are in the daily line (`devices/redmi-k40/boot.args`) since November 29, after the line was trimmed |
| Boot from the PC | about 3 minutes with the system image over USB; with it installed as a DSU image the loader reads it in 2.3 s (2.3 GB, about 960 MB/s) |
| Battery with the screen off (unplugged, locked for 25 minutes, 2026-12-05) | 447 mA median, about 10 hours from full. The cores sit at their lowest speed, but the CPU governor's nap (`gov_idle`) never came (0 of about 2,900 looks a minute) and the cores never go deeper than their idle wait (deep idle: Next) |

## Known problems

| Problem | Cause, as far as known |
|---|---|
| iOS's data between boots | The data volume is a RAM disk by default. With the DSU install it can instead be an HFS+ volume on the phone's storage, kept as it is written (`var_hfs=`, since December 2; README, "Data on the phone"); an older way, with the DSU install and `ufs=2 ufs_write=1 var_store=1 var_save_ms=180000` it is packed into the DSU's `userdata_gsi` when a run ends in order and put back at the next boot (December 2: a screenshot came back byte for byte; 656 MB in about 165 s, through the loader at about 4 MB/s); not yet in the kit. Without it, settings, photos and apps are gone after a reboot. The release's start script installs its apps again at every boot, and an app's data (a login, say) can be kept on the computer: `保存应用状态.bat` saves it while iOS runs, and the next boot puts it back. |
| A GPU hang | Detected and recovered (`gpu_recover=1`, the daily default): the GPU is reset and the screen carries on. |
| Power with the screen off | The panel sleeps and the cores and the GPU drop to their lowest speed, but the GPU is not put to sleep and the display engine keeps its clocks. |
| USB after re-plugging | Fixed: a race in select() panicked the kernel at the unplug; the controller's EP0 stayed dead or answered wrongly after a replug (the controller is now restarted when the computer resets it in vain); the old session's data and a waiting write leaked into the new one; and about half the time the first packet one way or the other was dropped as a repeat, because the data endpoints kept the DATA0/DATA1 sequence of the session before (they are initialized again at every configuration now). Verified with the cable pulled by hand, quick and slow, in test runs and the release: the computer lists the iPhone again about 10 s after it is back, still trusted. |
| Wi-Fi at times does not join | Once in a day of boots the access point deauthenticated the phone over and over (reason 6, "class 2 frame from a nonauthenticated station") and the session stayed offline. Since then the network is tried again by itself (after 5, 10, 20, 40, 60 s, then every minute), and after a loss in 2 s. |
| Wi-Fi receives slower than it sends | The access point sent to the phone with one spatial stream: our association request said "one receive chain" (SM power save static, the driver's value as it was; Linux's mac80211 always rewrites it). `wifi_mimo=1` says "off" and the access point uses two streams. The rest of the gap is the network's: the phone's own Android on the same chip and access point receives 185–245 and sends 472–483 Mbit/s, the same ratio, and the receive keeps the cores ~90 % idle. |
| GPS without its Wi-Fi seed | From November 21 the seed position was refused in 7 of 8 boots (locationd takes the bundle's authorization back right after Location Services are switched on; once it came back by itself), so a first fix had no position to start from. `gnss_seed_auth=30` (on by default since November 26) waits for Location Services and authorizes again: the seed (±35 m) reaches the modem. |
| Settings > General > Legal & Regulatory and the Chinese keyboard crashed | Fixed in the system image (November 23): the legal documents (`/System/Library/ProductDocuments`, 7 MB) and the Chinese keyboard's language data (LinguisticData for zh-Hans, 116 MB) had been left out of it. Pinyin now gives its candidates and next-word predictions. |
| A game asked for notifications at every boot | The answer was kept in the data volume, which is in RAM. Third-party apps' notification requests are now answered "not allowed" without the question, as a "Don't Allow" would be (`notify_ask=1` asks as before). |
| AssistiveTouch's Home did nothing | iOS presses it through a virtual HID device (IOHIDUserDevice) that this kernel cannot make. `at_home=1` (on by default since November 26) sends it as the home button instead: the menu's Home goes home. |

## Next

- **GPU address spaces switched in the ring**: today each switch to another app's page tables drains the GPU first,
  under the GPU lock; switching them in the command stream (CP_SMMU_TABLE_UPDATE) would take that wait away.
- **Power**: the cores' deep idle states (PSCI CPU_SUSPEND) are written (`cpu_suspend=MASK`, off) and wait for
  their first boot; the screen-off draw was 447 mA on 2026-12-05 (unplugged).
- **Wi-Fi**: WPA2-Enterprise (802.1X, eduroam) is written, through iOS's own eapolclient, and is being tried on a
  real network; the image's network file can now name up to four networks, tried in order.
- **Persistent install**: the system image is on the phone as an Android DSU image (December 2: installed with
  `gsi_tool` through a pipe -- SELinux lets gsid read a pipe of the root shell, not a file of `/data/local/tmp` --
  padded to 4 GiB, with a 48 GiB writable `userdata_gsi` beside it; unencrypted on the storage, as libfiemap writes it
  beneath the encryption; one extent; no repartitioning). The data volume on `userdata_gsi` works since
  then (HFS+, `var_hfs=`); next: on by default and in the kit. Starting without a computer is not possible this way yet: the free boot partition is the other
  A/B slot's, and on this phone's bootloader a slot switch also swaps every `_a`/`_b` pair's partition type GUIDs
  and the UFS boot LUN -- the boot firmware moves to slot b, which is not installed here. (A switch of the boot entries'
  flags alone was tried: the bootloader refused it, and its own switch back then swapped the GUIDs the wrong way round,
  so that nothing booted until the unit's partition table was written back from a copy.)
- **Newer iOS**: staying on 16.5 for now. iOS 17 and 18 run on CPUs without pointer authentication in other
  projects, but none has Wi-Fi, Bluetooth and a stable Settings yet on this kind of phone.
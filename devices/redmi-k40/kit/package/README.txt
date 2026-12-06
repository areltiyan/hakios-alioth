iOS 16.5 on the Redmi K40 / POCO F3 (alioth) -- a RAM-only boot package
=======================================================================

How to use
----------
1. Boot the phone into Android, turn on USB debugging and connect it to this PC (the bootloader must be unlocked).
2. Double-click start.bat (or 启动.bat). It reboots the phone into its bootloader, puts our loader into RAM with
   "fastboot boot", sends the system image (about 2.3 GB, a minute and a half over USB) and the kernel, and starts iOS.
3. To go back to Android, restart the phone (hold the power button). Restarting from within iOS returns to our
   loader's screen instead; hold the power button there.

启动-超广角.bat / 启动-微距.bat: the same, with the ultra-wide or the macro camera as Camera.app's back camera.

start-nobaseband.bat: the same boot, with the baseband driver left out (its arguments are removed from the
kernel's command line). If a baseband change stops the system from booting, this one still starts iOS -- without
cellular -- and shows whether the modem driver is what hung the boot.

With start.bat nothing on the phone is flashed, erased or written; Android and its data are untouched. iOS keeps its
own data in RAM, so every boot starts fresh. apps\: IPAs installed at every boot (see apps\说明.txt). To keep iOS's
data between boots instead, see "Keeping iOS's data (optional)" below.

Keeping iOS's data (optional)
-----------------------------
dsu.bat install puts the system image and a data area for iOS on the phone as Android's own "Dynamic System" (DSU)
files in /data: no partition is changed and nothing of Android's moves. start-keep-data.bat (启动-保留数据.bat) then
boots iOS with the system image read from there -- seconds instead of 2.3 GB over USB -- and /private/var on the data
area: settings, apps and photos stay between boots. start.bat still boots from RAM as before and never uses the DSU.

What it needs:
- root in Android (Magisk; other root solutions are untested);
- an Android that has DSU (dynamic partitions + gsi_tool): run "dsu.bat status" first. Verified only on PixelOS so
  far; stock MIUI / HyperOS are not verified;
- free space in /data, about: 16 GiB data area -> 32 GiB free, 32 GiB -> 48 GiB, 48 GiB -> 64 GiB (the data area,
  4 GiB for the system image, and the larger of 10 GiB left for Android or the 2.3 GB copy plus the super partition
  that Android's gsid keeps free; dsu.bat status prints the numbers for your phone);
- the phone in Android, connected, as for start.bat.

Privacy, plainly: iOS's data -- photos, messages, Wi-Fi passwords, the keychain, app data, kept logs -- is stored
UNENCRYPTED on the phone's flash. Root in Android, an unlocked bootloader (which this port needs anyway) or EDL is
enough to read it, without any password. An iOS passcode does not encrypt it. Use this only if that is acceptable.
Removing the DSU does not guarantee the data is erased; a factory reset does. Android's own data stays encrypted.

Do not:
- use Android's Developer options > DSU Loader / "Dynamic System", or tap Discard / Restart on a Dynamic System
  notification: either deletes this DSU (and iOS's data with it) or makes Android try to boot it;
- reinstall unless you want to start over: every install makes a new, empty data area.
A factory reset removes the DSU.

Commands (each also takes -DryRun: it prints what it would run and sends nothing to the phone):
    dsu.bat status          (DSU状态.bat)      root, DSU support, what is installed, free space; reads only
    dsu.bat install         (安装DSU.bat)      asks for the data area's size (-DataGiB 16|32|48), checks root, DSU
                                               and space, copies system.apfs to the phone (SHA-256 checked), installs
                                               it with gsi_tool and turns it off for Android's own boots at once; a
                                               few minutes. If the install fails it is cancelled and wiped there.
                                               -SystemOnly: the system image only (fast boots), iOS's data stays in
                                               RAM, nothing personal on the flash
    start-keep-data.bat     (启动-保留数据.bat) checks the DSU from Android, has the loader read the system image from
                                               it and compare its CRC-32 with boot\system.apfs.crc32, then boots with
                                               the data area. If anything does not match it says why and boots from
                                               RAM as start.bat does; the kept data stays untouched on the phone
    dsu.bat reset-data                         empties iOS's data: the next keep-data boot makes a new volume (not an
                                               erase: old blocks may still be readable)
    dsu.bat remove          (删除DSU.bat)      removes the system image and the data area (gsi_tool wipe)
Logs: keep-data boots turn the kept console logs off (logsave=0), since they would be stored unencrypted too;
"start-keep-data.bat -KeepLogs" keeps them (up to 1 GB, /private/var/log/hakios).
After assembling a new package the DSU still holds the old system image: start-keep-data.bat notices (CRC-32) and
boots from RAM. To use the new one: dsu.bat update -- the loader writes the new system image into the installed DSU
(only over the image's own place), reads it back and checks it, then the phone goes back to Android; iOS's data
stays. (dsu.bat remove + dsu.bat install also works, and starts iOS's data from nothing.)

By hand (what start.bat does), with the phone in its bootloader:
    fastboot boot boot\alioth-boot.img          the loader, in RAM; it answers "getvar product" with xnuloader
    fastboot oem ramdisk                        the next file staged is the system disk ...
    fastboot stage boot\system.apfs             ... the system image (2.3 GB, about 96 s)
    fastboot stage boot\run-payload.bin         the kernel, the root disk and the kernel's arguments
    fastboot oem run
The system image has to be staged first, on its own disk: with "oem ramdisk none" only the payload's small root
disk is there, and the kernel stops at "Process 1 exec of /sbin/launchd failed". start.bat also sets the clock
(epoch=) and the apps' token in the payload's arguments before staging it; by hand iOS starts with an old clock.

What works and what does not: https://github.com/xiongnemo/hakios-alioth (说明.txt has the same in Chinese).

This package was made on your computer from Apple's iOS files, the vendor's firmware from your phone and your
Wi-Fi password (boot\run-payload.bin): keep it to yourself.

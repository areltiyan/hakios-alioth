#!/bin/bash
# Build the user-space side of the bring-up.
#
#   hello            one raw-syscall program; as a RAM disk on its own it boots through mockfs
#   root.apfs        the small image: our init and test programs, etc/rc, and the launchd jobs
#                    (LaunchDaemons/), an APFS container (../tools/apfs/mkapfs.py). It travels in
#                    the payload next to the kernel (the second RAM disk, /dev/md1) and is mounted
#                    on /redwood. Rebuilt every time.
#                      RC=<file>    etc/rc: rc.launchd (default) hands process 1 to the iOS launchd
#                                   after init's checks; rc.ios runs a few iOS programs and halts
#                      JOBS="..."   labels of the stock iOS launchd jobs to load (default: IOS_JOBS)
#                      REST=1       ... and the rest of them, started only when asked for (see mkjobs.py)
#                      WIFID=0      without wifid, iOS's Wi-Fi daemon, which is in by default (see below)
#                      OSLOG="..."  labels of the jobs whose os_log output goes to the console ("all": every
#                                   one of JOBS; default: only the window server, which says little)
#                      INJECT="..." the programs started with a library of ours, "LIBRARY NAME..." per line
#                                   (default: src/inject.c in backboardd, src/inject_sb.c in SpringBoard,
#                                   src/inject_media.c in mediaserverd);
#                                   init hands the list to the kernel (etc/inject.conf -> sysctl kern.exec_inject)
#                      STOREFRONT=1 ... and src/inject_store.c inside appstored: the storefront answered,
#                                   and a bag request watched for (an experiment; see that file)
#                      EXTRA="..."  more programs for /redwood/bin (files on this machine): one-off
#                                   diagnostics, which a file given as RC_JOBS can then run
#                      EXTRA_SHARE="..." directories on this machine to copy whole into /redwood/share,
#                                   each under its own name: the data a one-off diagnostic reads, when it
#                                   needs more than a program (tools/air/intrincheck.py --emit writes such
#                                   a directory). This goes into the boot volume, which every recipe
#                                   carries and which the flash recipe puts in RAM, so its size is paid
#                                   for at every boot -- a few megabytes, not more
#                      RC_JOBS=<file> what the job com.hakios.demo runs: rc.jobs (default), or
#                                   rc.jobs.unlock, which also swipes the lock screen away (for the phone,
#                                   where nothing else can touch the screen yet).
#                                   A job list cannot assume a shell. iOS 16.5's own root has none at all
#                                   -- /bin is df and ps, and nothing else -- so a line beginning /bin/sh
#                                   fails with "No such file or directory" and status 127 on a flash-root
#                                   boot. The /var/jb/bin/sh that rc.jobs.jb and rc.jobs.sileo run is the
#                                   package manager's prefix, which only a JB=1 image carries. And init
#                                   runs these lines itself (src/init.c, run_command): words split on
#                                   blanks, no quoting, no variable assignment, no redirection beyond a
#                                   trailing ">> FILE" and "&". So a program that needs a value passed to
#                                   it needs an option for it, not an environment variable -- which is why
#                                   air_run grew --buffer.
#                      GL=1         with an OpenGL ES implementation for the window server: Mesa
#                                   (tools/mk-mesa.sh fetches and builds it) behind src/eagl.c, as
#                                   lib/libOSMesa.8.dylib (15 MB) and lib/libhakios.gl.dylib. Where the
#                                   kernel has started the phone's GPU, CoreAnimation then draws with its
#                                   OpenGL ES renderer, by that GPU (boot-arg gpu=1); anywhere else -- QEMU,
#                                   no boot-arg, no firmware in ../fw-gpu -- the library is not even loaded
#                                   and nothing changes (src/inject.c, opengl_es()).
#                                   GL=test: only the library and bin/gl_test (a triangle, src/gl_test.c;
#                                   RC_JOBS=rc.jobs.gltest runs it); the window server stays as it is.
#                      ADSP=1       with the audio DSP's firmware from ../fw-audio in fw/ (20 MB; for the
#                                   kernel's adsp_step=N, bsd/dev/hakios.adsp.c, which runs before the root is
#                                   mounted). Not beside GL=1: the two do not fit the 64 MB the loader takes with
#                                   the kernel. adsp=1 needs none of it: the system image has the firmware in /fw.
#                      MODEM=1      stage checked local MPSS firmware from ../fw-modem in system.apfs /fw.
#                                   With ../fw-modem/sdx55m (the Redmi K40's external SDX55): its images and
#                                   partition copies in /fw/sdx55m (bsd/dev/alioth_mdm.c). Never with SHARE=1.
#                                   This does not start the modem; the XNU MPSS driver is still required.
#   system.apfs      the system image, the root filesystem (the resident RAM disk, /dev/md0), an
#                    APFS container: the part of iOS 16.5 chosen by ../sysimage/select-system.py at
#                    its real paths, the dyld shared cache, and src/stage0.c as /sbin/launchd (the
#                    real one is /sbin/launchd.ios). 2.5 GB; upload once per loader session with
#                    `xl ramdisk userland/system.apfs`. Rebuilt when missing, when its inputs
#                    (stage0, the manifest, the cryptex files) are newer, or with SYSTEM=1 (after
#                    changing the recipe below).
#   flashboot.apfs   FLASHBOOT=1: the RAM part of a boot whose root is the iOS volume on the phone's
#                    flash (see below); with CRYPTEXES=flash the boot volume alone, the cryptexes being
#                    on the flash. FLASHBOOT=1 also decides what goes into root.apfs: the job list is
#                    then made for the whole iOS volume (mkjobs.py --root-volume), so it holds daemons
#                    -- fairplayd, identityservicesd, passd ... -- that the system image has not got.
#                    That root.apfs is for a flash boot; a RAM boot wants one built without FLASHBOOT=1,
#                    or launchd will fail to start those few when something asks for them.
#
#   PREBUILT=1       do not compile anything: take our programs from ../prebuilt/userland (this is also
#                    what happens when the cross toolchain is not set up, see ../xnu-deps/setup.sh);
#                    the images are then made of them and of the iOS files alone (python3)
#                      PREBUILT_DIR=<dir>  take them from there instead (the published kit's userland/:
#                                          devices/redmi-k40/kit/assemble.sh)
#   COMPILE_ONLY=1   compile the programs into obj/ and stop: no image, no firmware (the kit's build in GitHub
#                    Actions, devices/redmi-k40/kit/build-kit.sh)
#   CHECK=1          check every image (every container) as it is made: apfsck has to find it clean and
#                    the kernel's apfs_lib has to read every volume back as the directory it was made of
#                    (../tools/apfs/check-image.sh; the system image takes a few minutes more)
set -e
# (2026-11-20, issue #1) the images' files with the same modes whatever the computer's umask: under 002 every staged file
# came out group-writable (the job plists 0664, which launchd skipped; mkjobs.py sets those 0644 since ec53f55), and
# iOS's daemons refuse group-writable configuration
umask 022
cd "$(dirname "$(readlink -f "$0")")"
source ../xnu-env.sh

CC="xnu-clang -arch arm64 -Os -static -nostdlib -ffreestanding -fno-stack-protector -fno-builtin -Wall -Wextra"
LD="-Wl,-e,_start -Wl,-pagezero_size,0x100000000"
DYN="xnu-clang -arch arm64 -isysroot ${THEOS:-$HOME/theos}/sdks/iPhoneOS16.5.sdk -O1"
IOS=../sysimage
CACHE=$IOS/20F66__iPhone10,3_6
# sysimage/rootfs and sysimage/cryptex must be this copy's own directories of hard links, the way
# tools/new-workspace.sh makes them. A symlink to another copy's tree makes sysroot a symlink too, because
# cp -a does not follow one, and then every rm -rf and mv below edits the shared extraction in place. That
# happened on 19 October 2026: 491 LaunchDaemons, NanoLaunchDaemons, LaunchAngels, xpc/launchd.plist and
# private/var went out of the main copy's tree, and only the hard links in the other copies still held them.
for d in rootfs cryptex cryptex-app; do
	[ -L $IOS/$d ] || continue
	echo "build.sh: sysimage/$d is a symlink to $(readlink $IOS/$d)" >&2
	echo "build.sh: it has to be a directory of this copy's own: rm it and cp -al the original over," >&2
	echo "build.sh: as tools/new-workspace.sh does. Building against a link damages the shared tree." >&2
	exit 1
done
# The stock iOS jobs given to launchd, roughly in the order they were brought up.
IOS_JOBS=${JOBS-"
	com.apple.notifyd com.apple.cfprefsd.xpc.daemon com.apple.cfprefsd.xpc.daemon.system com.apple.logd
	com.apple.syslogd com.apple.distnoted.xpc.daemon com.apple.diagnosticd com.apple.fseventsd
	com.apple.containermanagerd com.apple.containermanagerd.system com.apple.runningboardd
	com.apple.backboardd com.apple.mobile.usermanagerd com.apple.mobilegestalt.xpc com.apple.lsd
	com.apple.powerd com.apple.analyticsd com.apple.logd_helper
	com.apple.iconservices.iconservicesagent com.apple.pluginkit.pkd
	com.apple.FileCoordination com.apple.FileProvider
	com.apple.diskarbitrationd com.apple.storagedatad com.apple.storagekitd
	com.apple.filesystems.userfsd com.apple.filesystems.userfs_helper com.apple.filesystems.livefileproviderd
	com.apple.SpringBoard
"}
# iOS's own Wi-Fi daemon, for Settings to have a Wi-Fi to show: the kernel answers it in
# bsd/dev/hakios.apple80211.c. With the radio (wifi=1) Settings then shows Wi-Fi on, the network joined and the
# networks the radio hears. Scans and associations use the Apple80211 station queue; see
# devices/redmi-k40/tools/test-wifi-settings.py and docs/alioth/wifi-settings.md for validation.
# It is in by default now, because it costs nothing where there is no radio at all: in QEMU it comes up, talks
# to itself about country codes and sits there -- 114 processes started against 119 without it, no crash, never
# restarted -- and it answers what the rest of the system keeps asking for anyway. com.apple.wifi.manager, which
# wifid registers itself rather than declaring in its plist, fell from 30 failed lookups a session to 3,
# com.apple.private.corewifi-xpc from 1 to none, and the session's whole failed-lookup count from 331 to 305.
# (Count a QEMU run log with its duplicate lines removed: run-ios.sh prints launchd's log twice.)
# WIFID=0 leaves it out.
[ "${WIFID-1}" != 0 ] && IOS_JOBS="$IOS_JOBS com.apple.wifid"
# UMI's optional QCA6390 H4 endpoint is enabled in XNU with umi_bt=1.
[ "${BLUETOOTH-0}" != 1 ] || IOS_JOBS="$IOS_JOBS com.apple.bluetoothd com.apple.BlueTool"
# BTLE (with BLUETOOTH=1; on unless BTLE=0 since 2026-11-30 evening, the phone's owner, after a BLE keyboard and mouse
# worked; off before): BTLEServer too (job com.apple.BTServer.le, Mach service of that name), the
# daemon of Bluetooth LE accessories -- BLE keyboards and mice (HID over GATT) among them. Without it bluetoothd's
# lookup of com.apple.BTServer.le fails, and a BLE mouse paired in Settings is "Connected" for a moment, then dropped
# (2026-11-30, run 005858: three LE connections, then bluetoothd's own Disconnect). mkjobs.py's DENY ("BTServer")
# keeps it out of REST=1; named here it is in. Its input reaches iOS through src/inject_bthid.c (bt_hid).
[ "${BLUETOOTH-0}" = 1 ] && [ "${BTLE-1}" != 0 ] && IOS_JOBS="$IOS_JOBS com.apple.BTServer.le"
# AudioSession and CoreHaptics need mediaserverd; its AVAudioSession setup waits for NanoRegistry's
# paired-device Mach service. Keep both jobs in every image so the server and its clients can start.
IOS_JOBS="$IOS_JOBS com.apple.mediaserverd com.apple.nanoregistryd"
# lockdownd: what a computer talks to through usbmux (usb=3, src/usbmux.c), on 127.0.0.1:62078
IOS_JOBS="$IOS_JOBS com.apple.mobile.lockdown"
# CommCenter only starts when the DT has /baseband (mdm_cc=1 -> mav17); callservicesd serves TelephonyUtilities
[ "${COMMCENTER-1}" != 0 ] && IOS_JOBS="$IOS_JOBS com.apple.CommCenter com.apple.telephonyutilities.callservicesd"
# The programs (file names) started with a library of ours inside them: "LIBRARY NAME..." per line
# (src/inject.c is libhakios.dylib, src/inject_sb.c is libhakios.sb.dylib, src/inject_media.c is
# libhakios.media.dylib, src/inject_ui.c is libhakios.ui.dylib). A NAME "*SUFFIX" is every program in a
# directory whose name ends in SUFFIX: "*.app *.appex", all applications and app extensions.
# What Sileo runs from /bin (see the package manager's prefix below): the system image's /bin, or the
# boot volume's bin, bound over the iOS volume's /bin when that is the root (src/init.c, flash_root).
SILEO_BIN="chmod cp mkdir mv rm"
# (libhakios.tweaks is the tweak loader of the package manager's prefix, src/inject_tweaks.c: in
# SpringBoard the library above opens it, here it is named for the programs that have no library of
# ours -- Settings, where a tweak's own pane belongs. Add a program's name to have tweaks in it.)
INJECT=${INJECT-"/redwood/lib/libhakios.dylib backboardd containermanagerd containermanagerd_system
/redwood/lib/libhakios.sb.dylib SpringBoard
/redwood/lib/libhakios.np.dylib SpringBoard
/redwood/lib/libhakios.media.dylib mediaserverd
/redwood/lib/libhakios.app.dylib Sileo
/redwood/lib/libhakios.tweaks.dylib Preferences
/redwood/lib/libhakios.prefs.dylib Preferences
/redwood/lib/libhakios.ui.dylib *.app *.appex
/redwood/lib/libhakios.at.dylib assistivetouchd
/redwood/lib/libhakios.pb.dylib PosterBoard
/redwood/lib/libhakios.search.dylib searchd
/redwood/lib/libhakios.lsd.dylib lsd
/redwood/lib/libhakios.mad.dylib apsd
/redwood/lib/libhakios.fpd.dylib fileproviderd
/redwood/lib/libhakios.uvfs.dylib UVFSService"}
[ "${BLUETOOTH-0}" != 1 ] || INJECT="$INJECT
/redwood/lib/libhakios.bluetooth.dylib bluetoothd
/redwood/lib/libhakios.bthid.dylib BTLEServer bluetoothd"
# STOREFRONT=1: and a library of ours inside appstored as well (src/inject_store.c). It is not in the
# list above because it changes what the daemon believes: AMS's account is made to answer with the
# storefront Apple's bag server returned for this device, which is how the App Store is asked whether
# a storefront is the only thing it is missing. It also writes down whether a bag request is ever
# built at all. For an experiment, not for an image anybody else boots.
[ -n "$STOREFRONT" ] && INJECT="$INJECT
/redwood/lib/libhakios.store.dylib appstored AppStore
/redwood/lib/libhakios.fairplay.dylib fairplayd.H2"
mkdir -p obj

if [ -z "$PREBUILT" ] && ! command -v ld64 >/dev/null; then PREBUILT=1; fi
if [ -n "$PREBUILT" ]; then
	echo "build.sh: not compiling, using the programs in ${PREBUILT_DIR:-prebuilt/userland}"
	for f in ${PREBUILT_DIR:-../prebuilt/userland}/*; do
		# keep a file that did not change (and its time stamp): system.apfs depends on stage0
		cmp -s "$f" "obj/$(basename "$f")" || cp "$f" obj/
	done
	cp obj/hello hello
else
	$CC $LD -o hello src/hello.c
	$CC -Ilibmini -c libmini/mini.c -o obj/mini.o
	$CC -c libmini/start.S -o obj/start.o
	for prog in init child stage0 var_store; do
		$CC -Ilibmini $LD -o obj/$prog.new src/$prog.c obj/mini.o obj/start.o
		# keep the old file (and its time stamp) when nothing changed: system.apfs depends on stage0
		cmp -s obj/$prog.new obj/$prog && rm obj/$prog.new || mv obj/$prog.new obj/$prog
	done
fi

# --- the small image ------------------------------------------------------------------------------
rm -rf root
mkdir -p root/sbin root/bin root/etc root/share root/LaunchDaemons
cp obj/init root/sbin/init
cp obj/child root/bin/child
# The data volume into the flash and back (src/var_store.c), and the job that saves it when a run
# ends: the program and its job together, away from the iOS job list below, which several working
# copies are editing at once.
[ -f obj/var_store ] && cp obj/var_store root/bin/
cp com.hakios.varstore.plist root/LaunchDaemons/
echo "Darwin on hakios: image built $(date '+%Y-%m-%d %H:%M')" > root/etc/motd
# 300000 bytes, byte i = (i*31 + (i>>8)) & 0xff; init verifies it through read() and mmap()
python3 -c "import sys; sys.stdout.buffer.write(bytes((i*31 + (i>>8)) & 0xff for i in range(300000)))" > root/share/pattern.bin
# EXTRA_SHARE: whole directories of data for a one-off diagnostic, each under its own name. Here and
# not in root/bin, because what goes in is not a program: a generated test suite is modules and the
# bytes they read, and the job list runs it by its own run.sh. -L so that a directory assembled out
# of symbolic links arrives as files, since the image is made from this tree and not from the links'
# targets.
for d in $EXTRA_SHARE; do
	[ -d "$d" ] || { echo "build.sh: EXTRA_SHARE: $d is not a directory"; exit 1; }
	cp -rL "$d" root/share/
done
if [ -d $IOS/rootfs/usr/lib ]; then
	if [ -z "$PREBUILT" ]; then
		# ordinary dynamically linked programs of our own, built against the iOS SDK
		$DYN -o obj/hello_dyn src/hello_dyn.c
		if [ "${BLUETOOTH-0}" = 1 ]; then
			$DYN -fblocks -framework CoreFoundation -framework IOKit -o obj/umi_bluetool src/umi_bluetool.c
			$DYN -dynamiclib -install_name /redwood/lib/libhakios.bluetooth.dylib -framework CoreFoundation -framework IOKit -o obj/libhakios.bluetooth.dylib src/inject_bluetooth.c
			$DYN -dynamiclib -install_name /redwood/lib/libhakios.bthid.dylib -framework CoreFoundation -framework IOKit -o obj/libhakios.bthid.dylib src/inject_bthid.c
		fi
		$DYN -framework CoreFoundation -o obj/svc_test src/svc_test.c
		$DYN -Wno-four-char-constants -framework CoreFoundation -framework IOSurface -o obj/surf_test src/surf_test.c
		$DYN -o obj/rwtouch src/rwtouch.c
		$DYN -framework CoreFoundation -framework AudioToolbox -framework AVFoundation -lobjc -o obj/sound_test src/sound_test.c
		$DYN -framework CoreFoundation -lMobileGestalt -o obj/mg_test src/mg_test.c
		$DYN -framework CoreFoundation -framework AVFoundation -lobjc -o obj/torch_test src/torch_test.c
		$DYN -O2 -o obj/camera_test src/camera_test.c src/camera_isp.c
		# the preview render of src/camera_isp.c timed on a made-up frame, its pictures kept to compare (NEON vs C)
		$DYN -O2 -o obj/isp_bench src/isp_bench.c src/camera_isp.c
		$DYN -fobjc-arc -framework Foundation -framework AVFoundation -o obj/camera_avtest src/camera_avtest.m
		# (the microphone as an application records: allowed to, by an entitlement, if ldid is there)
		$DYN -framework CoreFoundation -framework AVFoundation -lobjc -o obj/record_test src/record_test.c &&
			{ ${LDID:-ldid} -Ssrc/record_test.entitlements obj/record_test 2>/dev/null ||
			  echo "build.sh: no ldid: record_test is unsigned, and the system may not let it record"; }
		$DYN -o obj/cpu_test src/cpu_test.c
		$DYN -framework CoreFoundation -framework IOSurface -o obj/cow_test src/cow_test.c
		$DYN -framework CoreFoundation -framework CoreGraphics -framework IOSurface -o obj/cg_test src/cg_test.c
		# what iOS here believes about Metal, and what CoreImage does without it (src/metal_test.m);
		# OpenGLES for the CIContext made over an EAGLContext, which is deprecated and the point
		$DYN -fobjc-arc -Wno-deprecated-declarations -framework Foundation -framework CoreGraphics \
			-framework CoreImage -framework IOKit -framework Metal -framework OpenGLES \
			-lMobileGestalt -o obj/metal_test src/metal_test.m
		$DYN -o obj/shm_test src/shm_test.c
		$DYN -o obj/apfs_mmap_test src/apfs_mmap_test.c
		$DYN -o obj/vol_ls src/vol_ls.c
		# commands from the computer over the USB serial port of usb=2 (bsd/dev/hakios.usb.c)
		$DYN -o obj/usbsh src/usbsh.c
		# the phone's side of Apple's usbmux over usb=3's iPhone-shaped port (bsd/dev/hakios.usb.c)
		$DYN -framework CoreFoundation -lMobileGestalt -o obj/usbmux src/usbmux.c
		# (12-02) a USB disk's partitions in the Files app, with usbmsc=1 (bsd/dev/hakios.usbmsc.c)
		$DYN -o obj/usbmount src/usbmount.c
		# (12-03) the whole console kept in files on the data volume (the kernel's kern.hakios.conslog; logsave=0 off)
		$DYN -o obj/logsave src/logsave.c -lz
		# (12-02) the package manager's prefix unpacked from this image's jb.tar.xz (src/init.c runs it, JB_ROOT=1)
		$DYN -lcompression -o obj/jbunpack src/jbunpack.c
		$DYN -framework CoreFoundation -framework CoreGraphics -framework ImageIO -o obj/snap_test src/snap_test.c
		$DYN -framework CoreFoundation -framework CoreGraphics -framework CoreText -o obj/font_test src/font_test.c
		$DYN -fobjc-arc -framework Foundation -framework SystemConfiguration -o obj/net_test src/net_test.m
		# (the account database answers only a client with the entitlements its own daemons hold: src/store_test.m)
		$DYN -fobjc-arc -framework Foundation -framework Accounts -o obj/store_test src/store_test.m &&
			{ ${LDID:-ldid} -Ssrc/store_test.entitlements obj/store_test 2>/dev/null ||
			  echo "build.sh: no ldid: store_test is unsigned, and accountsd will not show it the accounts"; }
		# (12-04) does iOS's own LiveFS server (userfsd) take this port's USB disk -- asked as diskarbitrationd would,
		# with the entitlement userfsd checks its clients for (src/livefs_probe.m)
		$DYN -fobjc-arc -framework Foundation -o obj/livefs_probe src/livefs_probe.m &&
			{ ${LDID:-ldid} -Ssrc/livefs_probe.entitlements obj/livefs_probe 2>/dev/null ||
			  echo "build.sh: no ldid: livefs_probe is unsigned, and userfsd will not answer it"; }
		# ... and usbmount's helper for usb_live=1, a partition in / out of Files as a Location (src/livefs_auto.m;
		# the same entitlements)
		$DYN -fobjc-arc -framework Foundation -o obj/livefs_auto src/livefs_auto.m &&
			{ ${LDID:-ldid} -Ssrc/livefs_auto.entitlements obj/livefs_auto 2>/dev/null ||
			  echo "build.sh: no ldid: livefs_auto is unsigned, and userfsd will not answer it"; }
		# ... and the stand-in for livefileproviderd (LIVEFS=1 images use it: src/livefs_mounter.m)
		$DYN -fobjc-arc -framework Foundation -o obj/livefs_mounter src/livefs_mounter.m &&
			{ ${LDID:-ldid} -Ssrc/livefs_mounter.entitlements obj/livefs_mounter 2>/dev/null ||
			  echo "build.sh: no ldid: livefs_mounter is unsigned"; }
		# (12-05) the stand-in for nfcd's Core NFC service over the port's NFC reader (src/corenfc_server.m, the job
		# com.hakios.corenfc, boot-arg corenfc=1; the reader's ioctls from the kernel's own bsd/sys/hakios.nfc.h), and a
		# client of it with Core NFC's public API, as an application has it (src/corenfc_probe.m, its Info.plist embedded)
		# (12-06: + src/ndef.c, the NDEF reader sessions' tag formats, corenfc_ndef=1)
		$DYN -fobjc-arc -framework Foundation -I../devices/redmi-k40/overlays/xnu/files/bsd/sys -o obj/corenfc_server \
			src/corenfc_server.m src/ndef.c &&
			{ ${LDID:-ldid} -Ssrc/corenfc_server.entitlements obj/corenfc_server 2>/dev/null ||
			  echo "build.sh: no ldid: corenfc_server is unsigned"; }
		$DYN -fobjc-arc -framework Foundation -framework CoreNFC -sectcreate __TEXT __info_plist src/corenfc_probe-Info.plist \
			-o obj/corenfc_probe src/corenfc_probe.m &&
			{ ${LDID:-ldid} -Ssrc/corenfc_probe.entitlements obj/corenfc_probe 2>/dev/null ||
			  echo "build.sh: no ldid: corenfc_probe is unsigned"; }
		# (with an entitlement for "battery_test open URL", if ldid is there: src/battery_test.c)
		$DYN -framework CoreFoundation -framework IOKit -lsqlite3 -o obj/battery_test src/battery_test.c &&
			{ ${LDID:-ldid} -Ssrc/battery_test.entitlements obj/battery_test 2>/dev/null ||
			  echo "build.sh: no ldid: battery_test is unsigned, and SpringBoard will not open URLs for it"; }
		# (the keychain answers only a program that has a keychain access group: signed with one, if ldid is there)
		$DYN -framework CoreFoundation -framework Security -o obj/keychain_test src/keychain_test.c &&
			{ ${LDID:-ldid} -Ssrc/keychain_test.entitlements obj/keychain_test 2>/dev/null ||
			  echo "build.sh: no ldid: keychain_test is unsigned, and the keychain will refuse it (-34018)"; }
		# (and wifid's way of keeping a network's password, by wifid's name: src/wifipw_test.c)
		$DYN -framework CoreFoundation -framework Security -o obj/wifipw_test src/wifipw_test.c &&
			{ ${LDID:-ldid} -Ssrc/wifipw_test.entitlements obj/wifipw_test 2>/dev/null ||
			  echo "build.sh: no ldid: wifipw_test is unsigned, and the keychain will refuse it (-34018)"; }
		# applications from IPAs, past installd (src/ipainstall.m; the job com.hakios.apps): lsd registers them only
		# for a caller with its entitlements, and its Info.plist lets it fetch IPAs from the computer over http;
		# src/adhoc_sign.c signs what it installs (an unsigned/decrypted app's entitlements, 2026-11-15)
		$DYN -fobjc-arc -framework Foundation -framework MobileCoreServices -lz \
			-sectcreate __TEXT __info_plist src/ipainstall-Info.plist -o obj/ipainstall src/ipainstall.m \
			src/adhoc_sign.c &&
			{ ${LDID:-ldid} -Ssrc/ipainstall.entitlements obj/ipainstall 2>/dev/null ||
			  echo "build.sh: no ldid: ipainstall is unsigned, and lsd will not register applications for it"; }
		# Location Services' own switch on at every boot (src/loc_enable.m, the job com.hakios.location): nothing sets
		# this phone up, and without it Settings has no Location Services and no application gets a location; it
		# is locationd's "big switch" entitlement that lets it
		$DYN -fobjc-arc -framework Foundation -framework CoreLocation -lsqlite3 -o obj/loc_enable src/loc_enable.m &&
			{ ${LDID:-ldid} -Ssrc/loc_enable.entitlements obj/loc_enable 2>/dev/null ||
			  echo "build.sh: no ldid: loc_enable is unsigned, and locationd will not take the switch from it"; }
		# the SDX55 modem's GNSS fixes (kern.hakios.gnss) into location services through CoreLocation's location
		# simulation (src/gnss_feed.m, the job com.hakios.gnss); locationd takes them only with its entitlement
		$DYN -fobjc-arc -framework Foundation -framework CoreLocation -o obj/gnss_feed src/gnss_feed.m &&
			{ ${LDID:-ldid} -Ssrc/gnss_feed.entitlements obj/gnss_feed 2>/dev/null ||
			  echo "build.sh: no ldid: gnss_feed is unsigned, and locationd will not take its locations"; }
		# where a process's time goes, from the outside (src/psample.c: processor time per process and per thread,
		# stacks sampled through the task port): lldb-19 dies attaching to an application with ~900 libraries
		$DYN -Wall -o obj/psample src/psample.c &&
			{ ${LDID:-ldid} -Ssrc/psample.entitlements obj/psample 2>/dev/null ||
			  echo "build.sh: no ldid: psample is unsigned, and it gets no other process's task port"; }
		# CoreTelephony's service in CommCenter's place, for the modem's IMEI in Settings' About (src/hk_telephony.m);
		# its job com.hakios.telephony goes only into test roots (work/wsl/mkroot-variant.sh TELEPHONY=1)
		$DYN -fobjc-arc -framework Foundation -framework CoreTelephony -o obj/hk_telephony src/hk_telephony.m
		# and its face on the phone, the application IPA 安装 (src/installer: it asks, the service does)
		$DYN -fobjc-arc -framework UIKit -framework Foundation -framework UniformTypeIdentifiers \
			-o obj/IPAInstaller src/installer/main.m
		# our library for inside stock iOS programs (the jobs in INJECT are started with it)
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.dylib -framework CoreFoundation -framework IOKit -lobjc \
			-o obj/libhakios.dylib src/inject.c
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.sb.dylib -framework CoreFoundation -framework IOKit -lobjc \
			-o obj/libhakios.sb.dylib src/inject_sb.c
		# ... the tweak loader of the package manager's prefix (src/inject_tweaks.c): it goes into a
		# program either as the one library the kernel inserts or opened by a library of ours
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.tweaks.dylib -framework CoreFoundation -lobjc \
			-o obj/libhakios.tweaks.dylib src/inject_tweaks.c
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.prefs.dylib -framework CoreFoundation -lobjc \
			-o obj/libhakios.prefs.dylib src/inject_prefs.c
		# ... and inside an application, to say what killed it (src/inject_app.c)
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.app.dylib -lobjc \
			-o obj/libhakios.app.dylib src/inject_app.c
		# ... and inside every application and app extension, to keep CoreImage off an OpenGL ES that does
		# not work there (src/inject_ui.c)
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.ui.dylib -lobjc -weak_framework CoreVideo \
			-o obj/libhakios.ui.dylib src/inject_ui.c
		# ... and inside assistivetouchd, so that AssistiveTouch's Home presses the home button: iOS presses it
		# through an IOHIDUserDevice this kernel cannot make (src/inject_at.c; boot-arg at_home, on by default since 2026-11-26; =0 off)
		$DYN -dynamiclib -install_name /redwood/lib/libhakios.at.dylib -lobjc -o obj/libhakios.at.dylib src/inject_at.c
		# ... and inside PosterBoard: in a RAM boot it has no container, its wallpaper store's base is the shared
		# Application Support and its store reset wipes ScreenTimeAgent's database there (src/inject_pb.m, from
		# upstream's umi_posterboard.m; boot-arg pb_store, on by default since 2026-11-26; =0 off)
		$DYN -dynamiclib -fobjc-arc -framework Foundation -install_name /redwood/lib/libhakios.pb.dylib \
			-o obj/libhakios.pb.dylib src/inject_pb.m
		# ... and inside searchd: a canned Spotlight model 16.5's image does not have is an error, not an abort of
		# the daemon at every first search (src/inject_search.m; boot-arg search_model, off by default; no ARC there)
		$DYN -dynamiclib -framework Foundation -install_name /redwood/lib/libhakios.search.dylib \
			-o obj/libhakios.search.dylib src/inject_search.m
		# ... and inside lsd (12-03): identifiers for vendor -- the clipboard of every app -- no longer wait for ever on
		# mobileactivationd's activation record (src/inject_lsd.m; lsd_hrn=0: as before)
		$DYN -dynamiclib -framework Foundation -install_name /redwood/lib/libhakios.lsd.dylib \
			-o obj/libhakios.lsd.dylib src/inject_lsd.m
		# ... and inside apsd: MobileActivation's device identity at once (none), not a wait for mobileactivationd that
		# kept apsd -- and fileproviderd's providers, "On My iPhone" -- from ever starting (src/inject_mad.m; mad_fast=0)
		$DYN -dynamiclib -framework Foundation -install_name /redwood/lib/libhakios.mad.dylib \
			-o obj/libhakios.mad.dylib src/inject_mad.m
		# ... and inside fileproviderd (12-03): the kept HFS+ data volume may hold the file provider library (Apple's
		# test takes APFS only) -- without it no provider has a domain: no "On My iPhone" (src/inject_fpd.m; fpd_hfs=0)
		$DYN -dynamiclib -framework Foundation -install_name /redwood/lib/libhakios.fpd.dylib \
			-o obj/libhakios.fpd.dylib src/inject_fpd.m
		# ... and inside UVFSService (12-04, usb_live=1 only): userfsd's per-disk host makes a USB disk's volume
		# without lifs.kext -- its "grant the kext the device" step answered done (src/inject_uvfs.m)
		$DYN -dynamiclib -framework Foundation -install_name /redwood/lib/libhakios.uvfs.dylib \
			-o obj/libhakios.uvfs.dylib src/inject_uvfs.m
		# ... and inside SpringBoard again: what the lock screen's Now Playing platter holds, which this port draws
		# empty (src/inject_np.m; boot-arg np_probe, off by default)
		$DYN -dynamiclib -fobjc-arc -framework Foundation -framework UIKit -framework QuartzCore \
			-framework CoreGraphics -install_name /redwood/lib/libhakios.np.dylib \
			-o obj/libhakios.np.dylib src/inject_np.m
		$DYN -O2 -dynamiclib -install_name /redwood/lib/libhakios.media.dylib -framework CoreFoundation -framework CoreMedia \
			-framework CoreVideo -framework IOSurface -lobjc \
			-o obj/libhakios.media.dylib src/inject_media.c src/camera_device.c src/camera_isp.c
		# ... and inside appstored (STOREFRONT=1), which answers with a storefront and watches for a bag
		# request being built (src/inject_store.c)
		# (-lc++abi for __cxa_throw: every C++ exception thrown in the process is watched, which is how
		#  the jetpack parser's rejections are seen -- a throw somebody catches logs nothing of itself)
		$DYN -O2 -dynamiclib -install_name /redwood/lib/libhakios.store.dylib -framework CoreFoundation -lobjc \
			-lc++abi -o obj/libhakios.store.dylib src/inject_store.c
		# ... and inside fairplayd.H2, which starts and leaves at once: what it looks for, and where it
		# gives up (src/inject_fairplay.c; watches only, replaces nothing)
		$DYN -O2 -dynamiclib -install_name /redwood/lib/libhakios.fairplay.dylib -framework CoreFoundation \
			-framework IOKit -framework Security -lMobileGestalt \
			-o obj/libhakios.fairplay.dylib src/inject_fairplay.c
		# the output device of the audio server: a plug-in for CoreAudio's HAL
		$DYN -bundle -framework CoreFoundation -o obj/HakiosAudio src/audio_plugin.c
		if [ -n "$GL" ]; then
			GL_PRE=${PREBUILT_GL_DIR:-../prebuilt/userland}
			if [ "${PREBUILT_GL-0}" = 1 ] && [ -f "$GL_PRE/libOSMesa.8.dylib" ] && [ -f "$GL_PRE/libhakios.gl.dylib" ]; then
				echo "build.sh: PREBUILT_GL=1 reusing Mesa/GL binaries from $GL_PRE"
				for f in libOSMesa.8.dylib libOSMesa.8.dylib.nm libhakios.gl.dylib libhakios.gl.dylib.nm gl_test u2f_test air_run; do
					[ -f "$GL_PRE/$f" ] && cp "$GL_PRE/$f" obj/
				done
			else
				# the OpenGL ES library, and the table of functions that hands CoreAnimation's calls to it
				# (Mesa says beside the library what it was built from: one from other patches is built again)
				M=../xnu-deps/build/mesa/out
				[ "$(cat $M/built-from 2>/dev/null)" = "$(cat ../tools/mesa/*.patch ../tools/mesa/hakios-drm/* | sha256sum)" ] ||
					../tools/mk-mesa.sh
				python3 mkeagl.py src/eagl_slots.txt $M/gl.xml $M/exported-gl.txt src/eagl.c > obj/eagl_gen.h
				$DYN -dynamiclib -install_name /redwood/lib/libhakios.gl.dylib -Iobj -framework CoreFoundation \
					-framework IOKit -framework IOSurface -lobjc $M/libOSMesa.8.dylib -o obj/libhakios.gl.dylib \
					src/eagl.c src/gl_osmesa.c src/ca_probe.c
				$DYN -framework CoreFoundation -framework IOKit $M/libOSMesa.8.dylib -o obj/gl_test src/gl_test.c
				# ... and what this GPU makes of an unsigned integer turned into a float (src/u2f_test.c)
				$DYN $M/libOSMesa.8.dylib -o obj/u2f_test src/u2f_test.c
				cp $M/libOSMesa.8.dylib obj/
				# (the K40's, 11-17) the names of the unstripped library beside the stripped one (FILE.nm: what
				# tools/psample-report.py reads to name a stripped binary's frames -- the compositor's GL was addresses)
				for u in ../xnu-deps/build/mesa/build-*/src/gallium/targets/osmesa/libOSMesa.8.dylib; do
					[ -f "$u" ] && { llvm-nm -n --defined-only "$u" > obj/libOSMesa.8.dylib.nm 2>/dev/null ||
						rm -f obj/libOSMesa.8.dylib.nm; }
					break
				done
				llvm-nm -n --defined-only obj/libhakios.gl.dylib > obj/libhakios.gl.dylib.nm 2>/dev/null ||
					rm -f obj/libhakios.gl.dylib.nm
				# air_run draws with a Metal shader translated by the AIR frontend
				# and reads the pixels back (docs/air.md). It is built inside the
				# Mesa build, because it needs Gallium itself and not the gl*
				# entry points this library exports; AIR=1 tools/mk-mesa.sh makes
				# it, and it is copied in when it is there.
				[ -f $M/air_run ] && cp $M/air_run obj/air_run
			fi
		fi
		if [ "${METAL:-}" = 1 ]; then
			# The K40's Metal (plan M1): Mesa's side, libhakios.air.dylib (the rwa_* of air_metal.h; built in a
			# tree of its own by tools/mk-mesa-metal.sh, OpenGL ES's untouched), and the driver over Metal's own
			# private classes, libhakios.metal.dylib (src/alioth_metal.m, src/alioth_drawable.m: hackios-xnu-
			# userland a79ff07's, MIT). No ARC and -lobjc, as there: it links _OBJC_CLASS_$__MTLDevice itself.
			# An application registers its device (Metal Check); nothing in the system loads it.
			MM=../xnu-deps/build/mesa-metal/out
			[ "$(cat $MM/built-from 2>/dev/null)" = "$( (for p in ../tools/mesa/*.patch; do
				[ "$(basename "$p")" = air-ir3.patch ] || cat "$p"; done; cat ../tools/mesa/metal/*.patch \
				../tools/mesa/hakios-drm/* ../tools/mesa/metal/air/*) | sha256sum)" ] || bash ../tools/mk-mesa-metal.sh
			cp $MM/libhakios.air.dylib $MM/air_metal_test obj/
			$DYN -dynamiclib -install_name /redwood/lib/libhakios.metal.dylib -framework Foundation -framework IOKit \
				-framework Metal -lobjc -Wno-deprecated-declarations -o obj/libhakios.metal.dylib \
				src/alioth_metal.m src/alioth_drawable.m src/alioth_mps.m
			# (the K40's, 11-17) both libraries' names for tools/psample-report.py (FILE.nm), the static functions too
			llvm-nm -n --defined-only obj/libhakios.metal.dylib > obj/libhakios.metal.dylib.nm 2>/dev/null ||
				rm -f obj/libhakios.metal.dylib.nm
			[ -f $MM/libhakios.air.nm ] && cp $MM/libhakios.air.nm obj/libhakios.air.dylib.nm
			# (12-06, R-9 S1) CoreAnimation's own Metal renderer offscreen on this device, from a root shell:
			# +[CARenderer rendererWithMTLTexture:options:] into an IOSurface, read back, pixels checked
			# (src/ca_metal_probe.m; it dlopens libhakios.metal.dylib itself; backboardd untouched)
			$DYN -fobjc-arc -framework Foundation -framework Metal -framework QuartzCore -framework CoreGraphics \
				-framework IOSurface -framework ImageIO -framework IOKit -o obj/ca_metal_probe src/ca_metal_probe.m
		fi
	fi
	if [ -n "$COMPILE_ONLY" ]; then
		cp hello obj/hello
		echo "build.sh: COMPILE_ONLY: the programs are in obj/ ($(ls obj | wc -l) files); no image made"
		exit 0
	fi
	# The GPU diagnostic is absent from some prebuilt program sets.
	cp obj/hello_dyn obj/svc_test obj/surf_test obj/rwtouch obj/mg_test root/bin/
	if [ "${BLUETOOTH-0}" = 1 ]; then cp obj/umi_bluetool root/bin/; fi
	[ ! -f obj/drawable_test ] || cp obj/drawable_test root/bin/
	[ -f obj/cpu_test ] && cp obj/cpu_test root/bin/        # (a prebuilt/ from before this program has none)
	[ -f obj/cow_test ] && cp obj/cow_test root/bin/
	[ -f obj/cg_test ] && cp obj/cg_test root/bin/
	[ -f obj/shm_test ] && cp obj/shm_test root/bin/
	[ -f obj/apfs_mmap_test ] && cp obj/apfs_mmap_test root/bin/
	[ -f obj/vol_ls ] && cp obj/vol_ls root/bin/
	[ -f obj/usbsh ] && cp obj/usbsh root/bin/
	[ -f obj/usbmux ] && cp obj/usbmux root/bin/
	[ -f obj/usbmount ] && cp obj/usbmount root/bin/
	[ -f obj/logsave ] && cp obj/logsave root/bin/
	[ -f obj/jbunpack ] && cp obj/jbunpack root/bin/
	[ -f obj/snap_test ] && cp obj/snap_test root/bin/
	[ -f obj/font_test ] && cp obj/font_test root/bin/
	[ -f obj/metal_test ] && cp obj/metal_test root/bin/
	[ -f obj/net_test ] && cp obj/net_test root/bin/
	[ -f obj/store_test ] && cp obj/store_test root/bin/
	[ -f obj/livefs_probe ] && cp obj/livefs_probe root/bin/
	[ -f obj/livefs_auto ] && cp obj/livefs_auto root/bin/
	[ -f obj/livefs_mounter ] && cp obj/livefs_mounter root/bin/
	[ -f obj/corenfc_server ] && cp obj/corenfc_server root/bin/
	[ -f obj/corenfc_probe ] && cp obj/corenfc_probe root/bin/
	[ -f obj/battery_test ] && cp obj/battery_test root/bin/
	[ -f obj/keychain_test ] && cp obj/keychain_test root/bin/
	[ -f obj/wifipw_test ] && cp obj/wifipw_test root/bin/
	[ -f obj/sound_test ] && cp obj/sound_test root/bin/
	[ -f obj/torch_test ] && cp obj/torch_test root/bin/
	[ -f obj/camera_test ] && cp obj/camera_test root/bin/
	[ -f obj/camera_avtest ] && cp obj/camera_avtest root/bin/
	[ -f obj/record_test ] && cp obj/record_test root/bin/
	[ -f obj/ipainstall ] && cp obj/ipainstall root/bin/
	[ -f obj/loc_enable ] && cp obj/loc_enable root/bin/
	[ -f obj/gnss_feed ] && cp obj/gnss_feed root/bin/
	[ -f obj/hk_telephony ] && cp obj/hk_telephony root/bin/
	[ -f obj/psample ] && cp obj/psample root/bin/
	[ -f obj/isp_bench ] && cp obj/isp_bench root/bin/
	# (the applications that come with this image, unpacked from ../apps/*.ipa: the job com.hakios.apps
	# registers them at boot; those of the release's apps\ folder come from the computer instead)
	mkdir -p root/apps
	ls ../apps/*.ipa >/dev/null 2>&1 && python3 -I unpack-ipa.py root/apps ../apps/*.ipa
	if [ -f obj/IPAInstaller ]; then
		A=root/apps/IPAInstaller.app
		mkdir -p $A
		cp obj/IPAInstaller $A/
		cp src/installer/Info.plist $A/
		cp -r src/installer/en.lproj src/installer/zh-Hans.lproj $A/
		printf 'APPL????' > $A/PkgInfo
		python3 -I mkicon.py $A
	fi
	for f in $EXTRA; do cp "$f" root/bin/; done
	# /dev and /private/var exist so that this image can also be the root on its own:
	# devfs is mounted on /dev, and init puts a ramfs on /private/var
	mkdir -p root/dev root/private/var
	mkdir -p root/lib
	cp obj/libhakios.dylib obj/libhakios.sb.dylib root/lib/
	[ "${BLUETOOTH-0}" != 1 ] || cp obj/libhakios.bluetooth.dylib root/lib/
	[ "${BLUETOOTH-0}" != 1 ] || [ ! -f obj/libhakios.bthid.dylib ] || cp obj/libhakios.bthid.dylib root/lib/
	[ -f obj/libhakios.media.dylib ] && cp obj/libhakios.media.dylib root/lib/     # (as with cpu_test)
	[ -f obj/libhakios.store.dylib ] && cp obj/libhakios.store.dylib root/lib/
	[ -f obj/libhakios.fairplay.dylib ] && cp obj/libhakios.fairplay.dylib root/lib/
	[ -f obj/libhakios.app.dylib ] && cp obj/libhakios.app.dylib root/lib/
	[ -f obj/libhakios.ui.dylib ] && cp obj/libhakios.ui.dylib root/lib/
	[ -f obj/libhakios.at.dylib ] && cp obj/libhakios.at.dylib root/lib/
	[ -f obj/libhakios.pb.dylib ] && cp obj/libhakios.pb.dylib root/lib/
	[ -f obj/libhakios.search.dylib ] && cp obj/libhakios.search.dylib root/lib/
	[ -f obj/libhakios.lsd.dylib ] && cp obj/libhakios.lsd.dylib root/lib/
	[ -f obj/libhakios.mad.dylib ] && cp obj/libhakios.mad.dylib root/lib/
	[ -f obj/libhakios.fpd.dylib ] && cp obj/libhakios.fpd.dylib root/lib/
	[ -f obj/libhakios.uvfs.dylib ] && cp obj/libhakios.uvfs.dylib root/lib/
	[ -f obj/libhakios.np.dylib ] && cp obj/libhakios.np.dylib root/lib/
	[ -f obj/libhakios.tweaks.dylib ] && cp obj/libhakios.tweaks.dylib root/lib/
	[ -f obj/libhakios.prefs.dylib ] && cp obj/libhakios.prefs.dylib root/lib/
	if [ -f obj/HakiosAudio ]; then
		mkdir -p root/lib/HakiosAudio.driver
		cp obj/HakiosAudio root/lib/HakiosAudio.driver/
		cp src/audio_plugin.plist root/lib/HakiosAudio.driver/Info.plist
	fi
	if [ -n "$GL" ]; then
		cp obj/libOSMesa.8.dylib root/lib/
		cp obj/gl_test root/bin/
		if [ -f obj/u2f_test ]; then cp obj/u2f_test root/bin/; fi   # an "if": see the inject.conf loop below
		[ -f obj/air_run ] && cp obj/air_run root/bin/
		[ "$GL" = test ] || cp obj/libhakios.gl.dylib root/lib/
	fi
	if [ "${METAL:-}" = 1 ] && [ -f obj/libhakios.metal.dylib ]; then
		cp obj/libhakios.air.dylib obj/libhakios.metal.dylib root/lib/
		cp obj/air_metal_test root/bin/
		if [ -f obj/ca_metal_probe ]; then cp obj/ca_metal_probe root/bin/; fi
	fi
	# a program is not started with a library that is not there: it would not start at all
	echo "$INJECT" | while read -r library names; do
		# a /redwood/lib library only if it was actually built; any other path (e.g. a tweak loader
		# in /var/jb) as it is, since it lives on the prefix and is there at run time
		case "$library" in
		"") ;;
		# an "if" and not "&& echo": a last line whose library is absent would make the loop,
		# and with it the pipeline and the whole build under set -e, fail -- which is what a tree
		# with only prebuilt/userland in it does, since not every injection library is shipped there
		/redwood/lib/*) if [ -f "root/lib/${library#/redwood/lib/}" ]; then echo "$library $names"; fi ;;
		*) echo "$library $names" ;;
		esac
	done > root/etc/inject.conf
	# (the kernel keeps the list in 4096 bytes since 2026-11-25 (K1; init's buffer), its 0 included -- 512 before: a
	# longer one is refused WHOLE -- init says
	# "kern.exec_inject: error 22", no program gets a library of ours, and backboardd without libhakios.dylib
	# shows no picture at all: WEEK-1121 run 143130)
	if [ "$(wc -c < root/etc/inject.conf)" -ge 4096 ]; then
		echo "build.sh: etc/inject.conf is $(wc -c < root/etc/inject.conf) bytes, kern.exec_inject takes 4095 at most" >&2
		exit 1
	fi
	cp $IOS/var.skel root/etc/var.skel              # the directories init creates in /private/var
	# time zones: the template's links go in a circle until the time zone daemon has run (/usr/share/zoneinfo
	# points back into /var); point them at the data that ships with the system, and use this machine's zone
	# (WSL has no systemd: timedatectl says nothing there, and the phone's clock was UTC -- /etc/timezone or
	# /etc/localtime's link name instead)
	zone=$(timedatectl show -p Timezone --value 2>/dev/null || true)
	[ -n "$zone" ] || zone=$(cat /etc/timezone 2>/dev/null || true)
	[ -n "$zone" ] || zone=$(readlink /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p')
	zone=${zone:-UTC}
	sed -i.bak -e 's|^l\t/usr/share/zoneinfo\t/private/var/db/timezone/zoneinfo$|l\t/usr/share/zoneinfo.default\t/private/var/db/timezone/zoneinfo|' \
		-e "s|^l\t/var/db/timezone/zoneinfo/[^\t]*\t/private/var/db/timezone/localtime\$|l\t/var/db/timezone/zoneinfo/$zone\t/private/var/db/timezone/localtime|" root/etc/var.skel
	rm -f root/etc/var.skel.bak
	# ... and the files of ours it puts there (var/): those under mobile/ belong to the user mobile
	cp -r var root/var
	# (and the directories they are in that iOS's template has not: init copies a file only into a directory that is
	# there, and makes a directory only once -- one made twice stops the list -- so only those missing are added:
	# var/preferences/SystemConfiguration, for configd's preferences.plist with the device's name, which
	# bluetoothd names the phone by; without it Settings > Bluetooth said 'discoverable as "(null)"')
	(cd var && find . -mindepth 1 -type d | sed 's|^\./||' | sort) | while read -r d; do
		if ! awk -F'\t' -v p="/private/var/$d" '$1 == "d" && $5 == p { found = 1 } END { exit !found }' root/etc/var.skel; then
			case $d in mobile*) owner=501 ;; *) owner=0 ;; esac
			printf 'd\t755\t%s\t%s\t/private/var/%s\n' $owner $owner "$d" >> root/etc/var.skel
		fi
	done
	(cd var && find . -type f | sed 's|^\./||' | sort) | while read -r f; do
		case $f in mobile/*) owner=501 ;; *) owner=0 ;; esac
		printf 'f\t644\t%s\t%s\t/private/var/%s\t/var/%s\n' $owner $owner "$f" "$f"
	done >> root/etc/var.skel
	# mobile's own temporary directory, $HOME/tmp, which iOS's template does not have: an application of
	# mobile's without a data container of its own keeps its temporary files there -- Sileo, registered from
	# the prefix with the root on the flash, downloads every package and index there, and without it each
	# download ended in "No such file or directory"
	printf 'd\t700\t501\t501\t/private/var/mobile/tmp\n' >> root/etc/var.skel
	# the local Files provider's root; /private/var is a fresh ramfs, so make it on every boot.
	printf 'd\t755\t501\t501\t/private/var/mobile/Documents\n' >> root/etc/var.skel
	# A key of ours for root, when there is one: ssh/authorized_keys, never in the repository (like
	# fw-*). dropbear from the package manager's prefix reads it and lets us in over the phone's
	# Wi-Fi, which saves rebuilding an image for every question one wants to ask a running iOS. It
	# refuses a key whose directory anyone but its owner may write, hence the 700.
	# SHARE=1: no keys in an image that is going to somebody else. ssh_host_ed25519_key is a
	# private key, and it would be leaving this machine inside a 2.5 GB container
	if [ -z "$SHARE" ] && [ -f ../ssh/authorized_keys ]; then
		mkdir -p root/var/root/.ssh
		printf 'd\t700\t0\t0\t/private/var/root/.ssh\n' >> root/etc/var.skel
		# the key that lets us in, and the host's own key beside it: made here and not on the
		# phone, because ssh-keygen asks who uid 0 is and gets "No user exists for uid 0" --
		# it asks through libiosexec, which reads a database the bootstrap does not ship (see
		# init.c, where it is now built at every boot); the key is made here all the same,
		# since nothing should depend on the order of those two
		for k in authorized_keys ssh_host_ed25519_key ssh_host_ed25519_key.pub; do
			[ -f ../ssh/$k ] || continue
			cp ../ssh/$k root/var/root/.ssh/$k
			printf 'f\t600\t0\t0\t/private/var/root/.ssh/%s\t/var/root/.ssh/%s\n' $k $k >> root/etc/var.skel
		done
	fi
	cp ${RC:-rc.launchd} root/etc/rc
	cp ${RC_JOBS:-rc.jobs} root/etc/rc.jobs
	# QUIET=1: launchd's own standard error goes nowhere (src/init.c). It says a few thousand
	# lines about its own business in the first minutes and pushes everything else out of the
	# kernel's log; the daemons keep their own standard error on the console all the same.
	rm -f root/etc/quiet
	[ -n "$QUIET" ] && : > root/etc/quiet
	# the jobs the iOS launchd will see (/System/Library/LaunchDaemons is a symlink to this directory).
	# With FLASHBOOT=1 the root will be Apple's whole volume on the flash, not the part of it that fits in
	# the system image, so mkjobs.py judges "is this daemon's program there" by the listing of the volume
	# and not by what select-system.py extracted here (--root-volume; seven jobs turn on the difference,
	# fairplayd among them).
	cp com.hakios.demo.plist com.hakios.wifi.plist root/LaunchDaemons/
	[ -f com.hakios.usbsh.plist ] && cp com.hakios.usbsh.plist root/LaunchDaemons/
	[ -f com.hakios.usbmux.plist ] && cp com.hakios.usbmux.plist root/LaunchDaemons/
	[ -f root/bin/usbmount ] && cp com.hakios.usbmount.plist root/LaunchDaemons/
	[ -f root/bin/logsave ] && cp com.hakios.logsave.plist root/LaunchDaemons/
	# (2026-12-02) JB_ROOT=1: the package manager's prefix (tools/mk-jb.sh's jb/) in this small image as /redwood/jb --
	# the system image on the DSU cannot be made again without the DSU's data volume going with it -- which init puts on
	# the kept data volume once, whole (src/init.c); mobile's login shell bash; the packages of jb/extra (NewTerm) for
	# jb-debs.sh, and the job that prepares the prefix at every boot and installs them once (com.hakios.jb, rc.jb).
	JB_TREE=${JB_DIR:-$(cd ../../../.. && pwd)/jb}
	rm -rf root/jb root/jb.tar.xz root/jb-debs
	if [ "${JB_ROOT:-}" = 1 ] && [ -d "$JB_TREE/root/var/jb" ] && [ -f root/bin/jbunpack ]; then
		# packed (xz, unpacked by root/bin/jbunpack): this image sits in RAM between the kernel's end and the resident
		# system image's start, 59 MB on this phone -- the prefix unpacked made it 74 MB; packed the whole is ~51 MB.
		# And it goes to the loader in ONE download with the kernel: at most 63 MiB (its max-download-size) -- so the
		# prefix leaves out its translations, manual pages and documents (usr/share/locale, man, doc, info: ~7 MB
		# packed); English messages, everything that runs is there.
		JB_STAGE=$(mktemp -d)
		cp -a "$JB_TREE/root/var/jb/." "$JB_STAGE/"
		rm -rf "$JB_STAGE/usr/share/locale" "$JB_STAGE/usr/share/man" "$JB_STAGE/usr/share/doc" "$JB_STAGE/usr/share/info"
		sed -i '/^mobile:/s#/var/jb/usr/bin/zsh$#/var/jb/usr/bin/bash#' "$JB_STAGE/etc/master.passwd" "$JB_STAGE/etc/passwd"
		tar --format=gnu --owner=0 --group=0 --numeric-owner -cf - -C "$JB_STAGE" . | xz -6 > root/jb.tar.xz
		rm -rf "$JB_STAGE"
		mkdir -p root/jb-debs
		cp "$JB_TREE"/extra/*.deb root/jb-debs/ 2>/dev/null || true
		# (12-03) the launchd jobs those packages bring (/var/jb/Library/LaunchDaemons) become jobs of this image: the
		# iOS launchd here reads only this directory at boot, and the packages' own "launchctl load" at install lasts
		# until the next boot at most. Filza's root helper so (com.tigisoftware.filza.helper, started on demand by its
		# Mach service) -- what the file manager does as root it asks that helper. Only the packages of jb/extra,
		# chosen one by one, not the prefix's (openssh-server's sshd stays off as it was). A job whose program is not
		# installed yet is not started: on demand only, and nothing looks its service up before the package is there.
		for deb in root/jb-debs/*.deb; do
			[ -f "$deb" ] || continue
			JOBS_TMP=$(mktemp -d)
			# (a package without jobs -- NewTerm -- is tar's "not found in archive", status 2: not an error here; the
			# members are "./var/jb/..." or "var/jb/..." depending on who packed it -- Filza: without "./")
			dpkg-deb --fsys-tarfile "$deb" | tar -C "$JOBS_TMP" -xf - --wildcards '*var/jb/Library/LaunchDaemons/*.plist' \
				2>/dev/null || true
			for job in "$JOBS_TMP"/var/jb/Library/LaunchDaemons/*.plist; do
				[ -f "$job" ] || continue
				cp "$job" root/LaunchDaemons/ && echo "  JB_ROOT=1: the job ${job##*/} of ${deb##*/}"
			done
			rm -rf "$JOBS_TMP"
		done
		cp rc.jb jb-debs.sh jb-locale.sh jb-shell.sh jb-termux.sh root/etc/
		chmod 755 root/etc/jb-debs.sh
		cp com.hakios.jb.plist root/LaunchDaemons/
		echo "  JB_ROOT=1: the prefix in this image packed ($(du -sh root/jb.tar.xz | cut -f1)), $(ls root/jb-debs | wc -l) package(s) to install"
	fi
	[ -f root/bin/ipainstall ] && cp com.hakios.apps.plist root/LaunchDaemons/
	[ -f root/bin/loc_enable ] && cp com.hakios.location.plist root/LaunchDaemons/
	[ -f root/bin/gnss_feed ] && cp com.hakios.gnss.plist root/LaunchDaemons/
	[ -f root/bin/corenfc_server ] && cp com.hakios.corenfc.plist root/LaunchDaemons/
	# (gnss_feed asks iOS's Wi-Fi location for the modem's seed position as this location bundle of ours: src/gnss_feed.m)
	if [ -f root/bin/gnss_feed ]; then
		mkdir -p root/LocationBundles/HakiosGNSS.bundle
		cat > root/LocationBundles/HakiosGNSS.bundle/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>com.hakios.gnss</string>
	<key>CFBundleName</key>
	<string>GNSS assistance</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleDisplayName</key>
	<string>GNSS assistance (the modem's seed position)</string>
</dict>
</plist>
PLIST
	fi
	VOLUME=""
	[ -n "$FLASHBOOT" ] && [ -f $IOS/rootfs.slt ] && VOLUME="--root-volume $IOS/rootfs.slt"
	# (baseband-wip2, the community cellular port: CommCenter's os_log on the console too)
	[ -n "$IOS_JOBS" ] && OSLOG=${OSLOG-"com.apple.backboardd com.apple.CommCenter"} python3 mkjobs.py ${REST:+--rest} $VOLUME $IOS/rootfs root/LaunchDaemons $IOS_JOBS
	# (12-04) LIVEFS=1 (test images): the Files app's external-drive Locations -- our stand-in for livefileproviderd
	# (src/livefs_mounter.m) under the stock job's label and Mach service, in place of the stock one, which needs
	# lifs.kext and exits at once (userfsd waits for it at its start)
	if [ "${LIVEFS:-}" = 1 ] && [ -f root/bin/livefs_mounter ]; then
		cp com.apple.filesystems.livefileproviderd.livefs.plist root/LaunchDaemons/com.apple.filesystems.livefileproviderd.plist
		echo "  LIVEFS=1: com.apple.filesystems.livefileproviderd is /redwood/bin/livefs_mounter"
	fi
fi
# (12-05) our long-running jobs kept alive under memory pressure: iOS gives every job EnablePressuredExit and
# EnableTransactions, so a daemon with no transaction open counts as idle -- jetsam's JETSAM_REASON_MEMORY_IDLE_EXIT
# took com.hakios.usbmux, logsave and bluetool in battery run 113330 (camera in use), and a pressured exit is a clean
# one: KeepAlive does not bring it back (the PC lost the phone's usbmux, the console's file stopped). Each com.hakios.*
# job that runs at load or is kept alive gets both false; jobs started on demand by a Mach service keep the default.
python3 - root/LaunchDaemons <<'PYEOF'
# (as text, before the last </dict>: our plists' comments hold "--", which launchd takes and an XML parser does not)
import glob, os, re, sys
for path in sorted(glob.glob(os.path.join(sys.argv[1], 'com.hakios.*.plist'))):
    text = open(path, encoding='utf-8').read()
    if not (re.search(r'<key>RunAtLoad</key>\s*<true/>', text) or re.search(r'<key>KeepAlive</key>\s*<(true/|dict)', text)):
        continue
    if '<key>EnablePressuredExit</key>' in text:
        continue
    at = text.rindex('</dict>')
    text = (text[:at] + '\t<key>EnablePressuredExit</key>\n\t<false/>\n\t<key>EnableTransactions</key>\n\t<false/>\n'
            + text[at:])
    open(path, 'w', encoding='utf-8').write(text)
    print('  %s: kept under memory pressure (EnablePressuredExit, EnableTransactions false)' % os.path.basename(path))
PYEOF
# firmware of the phone's own hardware, where somebody has pulled it from the phone's Android into ../fw-gpu
# (it is the vendor's and never in the repository): the kernel's GPU bring-up, bsd/dev/hakios.adreno.c, finds it in fw/
if [ -d ../fw-gpu ]; then
	mkdir -p root/fw
	cp ../fw-gpu/* root/fw/
fi
# ... and the image of the Wi-Fi DSP, from /vendor/firmware_mnt/image of the same Android into ../fw-wifi
# (bsd/dev/hakios.wifi.c; 7.6 MB), with what the radio's firmware is sent once it runs: this phone's
# board data and the regulatory database (image/qca6750 there; 60 and 24 KB)
if [ -f ../fw-wifi/wpss.mdt ]; then
	mkdir -p root/fw
	install -m 0644 ../fw-wifi/wpss.mdt ../fw-wifi/wpss.b0[2-9] root/fw/
	for f in bd_m20gl.elf regdb_xiaomi.bin; do
		[ -f ../fw-wifi/qca6750/$f ] && install -m 0644 ../fw-wifi/qca6750/$f root/fw/
	done
	# the network the radio is to join: its name on the first line, its passphrase on the second. Yours, and
	# so not in the repository; it goes where the firmware goes and the kernel reads it there (wifi_join=1)
	rm -f root/fw/network
	# SHARE=1: leave it out, for an image that is going to somebody else -- it is a passphrase
	if [ "${INCLUDE_WIFI_NETWORK:-1}" != 0 ] && [ -z "$SHARE" ] && [ -f ../fw-wifi/network ]; then install -m 0600 ../fw-wifi/network root/fw/network; fi
fi
# The QCA6390 phones (Redmi K40, Mi 10) join fw/network too (umi_wifi.c -> hakios_wifi_join_file()), and have no
# wpss.mdt: the network goes in all the same (not with SHARE=1). The access point may know the phone only by the
# randomized address Android uses for it (Settings > Wi-Fi > the network): fw-wifi/mac should be that one.
if [ "${INCLUDE_WIFI_NETWORK:-1}" != 0 ] && [ -z "$SHARE" ] && [ -f ../fw-wifi/network ] && [ ! -f root/fw/network ]; then
	mkdir -p root/fw
	install -m 0600 ../fw-wifi/network root/fw/network
fi
# UMI has a QCA6390 CNSS/PCIe radio, not Redwood's WCN6750/WPSS device. Keep its firmware
# under its vendor directory so the future CNSS path can request the expected names.
umi_firmware() {
	[ "${DEVICE:-}" = umi ] || return 0
	local destination=$1 f
	mkdir -p "$destination"
	if [ -d ../fw-wifi/qca6390 ]; then
		mkdir -p "$destination/qca6390"
		for f in ../fw-wifi/qca6390/*; do
			[ -f "$f" ] || continue
			install -m 0644 "$f" "$destination/qca6390/"
		done
	fi
	if [ -f ../fw-wifi/WCNSS_qcom_cfg.ini ]; then
		mkdir -p "$destination/qca6390"
		install -m 0644 ../fw-wifi/WCNSS_qcom_cfg.ini "$destination/qca6390/"
	fi
	for f in aw8697_haptic.bin aw8697_haptic_a.bin aw8697_rtp_1.bin; do
		[ -f "../fw-haptic/$f" ] || continue
		install -m 0644 "../fw-haptic/$f" "$destination/"
	done
	if compgen -G '../fw-audio/cs35l41/*' >/dev/null; then
		mkdir -p "$destination/cs35l41"
		for f in ../fw-audio/cs35l41/*; do
			[ -f "$f" ] || continue
			install -m 0644 "$f" "$destination/cs35l41/"
		done
	fi
	# Hastings Bluetooth uses its own firmware partition, separate from Wi-Fi.
	# (11-19, issue #1: without ../fw-bluetooth the build went on quietly and the driver found /fw/qca6390-bt/ empty,
	# which looks like a transport fault -- said now; kit/pull-firmware.sh stages it, the phone's BD address included)
	bt_files=0
	if [ -d ../fw-bluetooth ]; then
		mkdir -p "$destination/qca6390-bt"
		for f in htbtfw10.tlv htbtfw20.tlv htnv10.bin htnv20.bin; do
			[ -f "../fw-bluetooth/$f" ] || continue
			install -m 0644 "../fw-bluetooth/$f" "$destination/qca6390-bt/"
			bt_files=$((bt_files + 1))
		done
	fi
	[ "$bt_files" -gt 0 ] ||
		echo "build.sh: no Bluetooth firmware in ../fw-bluetooth (htbtfw*.tlv, htnv*.bin; kit/pull-firmware.sh pulls it from the phone): umi_bt=1 will find /fw/qca6390-bt/ empty"
	if [ -d ../fw-audio/acdbdata ]; then
		mkdir -p "$destination/acdbdata"
		cp -a ../fw-audio/acdbdata/. "$destination/acdbdata/"
	fi
}

# Include UMI assets in the small image used before iOS's root is mounted. They remain local
# firmware inputs and are never committed to either source repository.
umi_firmware root/fw

# Segment names are device-specific. UMI's signed MDT references adsp.b00 through adsp.b18,
# including b00 and b01; Redwood's image starts at b02 and keeps its existing selection.
install_adsp_firmware() {
	local destination=$1 f
	[ -f ../fw-audio/adsp.mdt ] || return 0
	mkdir -p "$destination"
	install -m 0644 ../fw-audio/adsp.mdt "$destination/"
	if [ "${DEVICE:-}" = umi ]; then
		for f in ../fw-audio/adsp.b[0-9][0-9]; do
			[ -f "$f" ] || continue
			install -m 0644 "$f" "$destination/"
		done
	else
		install -m 0644 ../fw-audio/adsp.b0[2-9] ../fw-audio/adsp.b[1-9][0-9] "$destination/"
	fi
}
# ... and the vibration motor's waveforms, the phone's /vendor/firmware/aw8697_haptic.bin, from ../fw-haptic
# (bsd/dev/hakios.haptic.c, haptic=3; 3.6 KB, the vendor's and not in the repository either)
if [ -f ../fw-haptic/aw8697_haptic.bin ]; then
	mkdir -p root/fw
	install -m 0644 ../fw-haptic/aw8697_haptic.bin root/fw/
fi
# ... and the cameras' register tables (bsd/dev/hakios.camera.c, cam=2 and up), made by tools/camsensor.py out of
# the sensors' module files of Android's camera stack, the phone's /vendor/lib64/camera/com.qti.sensormodule.
# hakios_<maker>_<sensor>_<camera>.bin, in ../fw-camera (the vendor's: neither they nor the tables are in the
# repository): camera-<sensor>.tab
if ls ../fw-camera/com.qti.sensormodule.alioth_*.bin >/dev/null 2>&1; then
	# alioth (devices/redmi-k40): its four sensors' V2 module files, each sensor's from the maker this phone
	# has fitted (Android's persist.vendor.camera.*.info: ../fw-camera/fitted, one module name a line) or
	# else the first there is; camera-imx582.tab, camera-imx355.tab, camera-s5k3t2.tab, camera-s5k5e9.tab
	mkdir -p root/fw
	for sensor in imx582 imx355 s5k3t2 s5k5e9; do
		module=
		[ -f ../fw-camera/fitted ] && module=$(grep -m1 "_${sensor}" ../fw-camera/fitted)
		[ -n "$module" ] && module=../fw-camera/com.qti.sensormodule.$module.bin
		[ -f "$module" ] || module=$(ls ../fw-camera/com.qti.sensormodule.alioth_*_${sensor}*.bin 2>/dev/null | head -1)
		[ -f "$module" ] || continue
		python3 ../devices/redmi-k40/tools/alioth-camsensor.py "$module" "root/fw/camera-$sensor.tab" >/dev/null ||
			echo "build.sh: $module: no camera table made"
		# ... and its colour tuning beside it (com.qti.tuned.<the same name>.bin): camera-<sensor>.isp
		tuned=${module/com.qti.sensormodule./com.qti.tuned.}
		[ -f "$tuned" ] && { python3 ../devices/redmi-k40/tools/alioth-camtuning.py "$tuned" "root/fw/camera-$sensor.isp" >/dev/null ||
			echo "build.sh: $tuned: no colour tuning made"; }
	done
elif [ "${DEVICE:-}" = umi ]; then
	module=../fw-camera/com.qti.sensormodule.umi_semco_s5khmx.bin
	if [ -f "$module" ]; then
		mkdir -p root/fw
		# UMI's V2 module contains separate revision 3 and 0x13 settings.
		# Keep both named explicitly until the hardware probe selects a revision.
		for version in 3 19; do
			python3 ../devices/redmi-k40/tools/umi-camsensor-v2.py "$module" \
				--sensor-version "$version" --output "root/fw/camera-s5khmx-v$version.tab" >/dev/null
		done
	fi
else
for module in ../fw-camera/com.qti.sensormodule.hakios_*.bin; do
	[ -f "$module" ] || continue
	sensor=$(basename "$module" .bin | sed 's/^com\.qti\.sensormodule\.hakios_[a-z]*_\([a-z0-9]*\)_.*/\1/')
	mkdir -p root/fw
	../tools/camsensor.py "$module" "root/fw/camera-$sensor.tab" >/dev/null
done
fi
# ... and their colour tuning (libhakios.media's processor, src/camera_isp.c), made by tools/camtuning.py out of the
# cameras' tuning files beside them, com.qti.tuned.hakios_<maker>_<sensor>_<camera>.bin: camera-<sensor>.isp
for tuned in ../fw-camera/com.qti.tuned.hakios_*.bin; do
	[ -f "$tuned" ] || continue
	sensor=$(basename "$tuned" .bin | sed 's/^com\.qti\.tuned\.hakios_[a-z]*_\([a-z0-9]*\)_.*/\1/')
	mkdir -p root/fw
	../tools/camtuning.py "$tuned" "root/fw/camera-$sensor.isp" >/dev/null
done
# ... and the sensor DSP's firmware and the files its sensors' process reads through us (bsd/dev/hakios.slpi.c,
# slpi=1: the light, auto-brightness, rotation), ../fw-sensors as work/wsl/mk-fw-sensors.sh lays it out: slpi.mdt,
# slpi.bNN and sensors/ (2 MB with the firmware's 6 MB)
if [ -f ../fw-sensors/slpi.mdt ]; then
	mkdir -p root/fw
	cp -r ../fw-sensors/. root/fw/
fi
# ... and with ADSP=1 the image of the audio DSP, from the same place into ../fw-audio (bsd/dev/hakios.adsp.c):
# adsp.mdt and adsp.b02 to adsp.b36, 20 MB. Only when asked for: beside GL=1 the payload would be more than the 64 MB
# the loader takes.
if [ -n "$ADSP" ] && [ -f ../fw-audio/adsp.mdt ]; then
	install_adsp_firmware root/fw
fi
# Firmware that is not there is otherwise silent at build time and speaks only much later, deep in a
# device log -- "adreno: THE GPU IS NOT STARTED: the small image has no fw/a660_gmu.bin" cost a phone
# slot on 19 October 2026. It is the vendor's and never in the repository, so a copy made with bare
# git worktree add has none of it, and neither has one whose tools/new-workspace.sh predates the fw-*
# loop there. Say what went in and what was not there to go in; what each one is for is above.
fwhave= fwnone=
for d in gpu wifi haptic camera audio sensors; do
	if [ -d ../fw-$d ]; then fwhave="$fwhave $d"; else fwnone="$fwnone $d"; fi
done
echo "build.sh: fw/: $(ls -1 root/fw 2>/dev/null | wc -l) files from ../fw-*:${fwhave:- none present}${fwnone:+, absent:$fwnone}"
# The images are what somebody would be handed to run this on a second phone, and two of the things
# build.sh puts in them are secrets: the Wi-Fi network's name and passphrase, and the host's own
# private key for ssh. Both are one small file inside 2.5 GB, and nobody would notice either leave.
secrets=
[ -f root/fw/network ] && secrets="$secrets fw/network (the name and passphrase of your Wi-Fi)"
[ -f root/var/root/.ssh/ssh_host_ed25519_key ] &&
	secrets="$secrets /var/root/.ssh/ssh_host_ed25519_key (a private key)"
if [ -n "$secrets" ]; then
	echo "build.sh: this image carries:$secrets"
	echo "build.sh: do not pass it on as it is; SHARE=1 builds the same image without them."
fi
# When the iOS volume on the phone's flash is to become the root (boot-arg root_apfs=ufs_darwin,
# with flashboot.apfs resident; src/init.c, flash_root): an empty directory to hide iOS's
# NanoLaunchDaemons and LaunchAngels with,
# xpc without launchd.plist (launchd would read that list of all of iOS's jobs instead of
# LaunchDaemons) and the audio server's plug-in directory with only our device in it.
mkdir -p root/empty root/xpc root/hal
for f in extensions.plist extensions.plist.sig; do
	[ -f $IOS/rootfs/System/Library/xpc/$f ] && cp $IOS/rootfs/System/Library/xpc/$f root/xpc/
done
[ -d root/lib/HakiosAudio.driver ] && ln -s /redwood/lib/HakiosAudio.driver root/hal/HakiosAudio.driver
# the image: zlib where it saves room (a small file whole in its attribute, as Apple keeps them); fw/
# as it is, which the kernel's drivers use where it lies in memory (bsd/dev/hakios.image.c)
python3 ../tools/apfs/mkapfs.py -z --plain fw -o root.apfs redwood=root | tail -1
[ -z "$CHECK" ] || ../tools/apfs/check-image.sh root.apfs redwood=root

# --- the RAM part of a boot off the flash: FLASHBOOT=1 -> flashboot.apfs --------------------------------
# With the iOS volume on the phone's flash as the root, all that has to come from RAM is what is not
# on it -- the two cryptexes, OS with the dyld shared cache and App -- and what starts the boot: three
# APFS containers back to back in the one resident image. The first, the boot volume, is the root the
# kernel starts from (rd=md0): stage0 as /sbin/launchd mounts the small image on /redwood and runs its
# init, which with boot-arg root_apfs=DEV mounts the volume on /flash, makes it the root and moves the
# boot volume to the volume's /private/preboot, then mounts the second container -- the OS cryptex -- on
# the boot volume's empty Cryptexes/OS and the third -- Apple's App cryptex as it is -- on Cryptexes/App:
# /private/preboot/Cryptexes/OS and App, where the volume's own /System/Cryptexes/OS and App point and
# where iOS grafts the cryptexes (src/init.c, flash_root; the kernel's apfs takes "/dev/md0,c=1" and
# "c=2", and bsd/vm/vm_unix.c takes a shared cache from Cryptexes/OS). CRYPTEX_IMAGE=FILE:
# Apple's own image of the cryptex as it is instead of this one remade (2.6 GB against 1 GB: too much
# for the phone's memory beside iOS, not for QEMU's). Upload it with `xl ramdisk userland/flashboot.apfs`.
# CRYPTEXES=flash: the boot volume alone (20 MB) -- the cryptexes are Apple's images as they are on the
# flash, in darwin right after the iOS volume (../tools/darwin-write.py put them there), and init mounts
# them from there, the same containers 1 and 2 of the root's own device.
if [ -n "$FLASHBOOT" ] && [ -f $CACHE/dyld_shared_cache_arm64 ]; then
	rm -rf flashboot flashboot.os
	mkdir -p flashboot/sbin flashboot/redwood flashboot/dev flashboot/flash flashboot/Cryptexes/OS flashboot/Cryptexes/App
	cp obj/stage0 flashboot/sbin/launchd
	# the OS cryptex, and the shared cache in it, only where this image will carry it:
	# with CRYPTEXES=flash the cryptexes are read from the phone's flash and this tree is
	# built and thrown away unused. The guard ends with the cache: everything after it goes
	# into the boot volume, which every recipe carries, flash cryptexes included
	if [ "$CRYPTEXES" != flash ]; then
		if [ -d $IOS/cryptex ]; then cp -al $IOS/cryptex flashboot.os; else mkdir -p flashboot.os; fi
		D=flashboot.os/System/Library/Caches/com.apple.dyld
		mkdir -p $D
		for f in $CACHE/dyld_shared_cache_arm64*; do
			case "$f" in *.symbols) continue ;; esac
			# -f: a cryptex fetched with the cache already in it would otherwise stop the build
			ln -f "$f" $D/
		done
	fi
	# the audio DSP's firmware and the speaker amplifiers' configuration, as in the system image's /fw: the kernel
	# reads the firmware as soon as there is a root (this image, adsp=1), the configuration maybe later -- by then
	# from the iOS volume's /fw, which src/init.c (flash_root) binds to this
	if [ -f ../fw-audio/adsp.mdt ]; then
		install_adsp_firmware flashboot/fw
	fi
	umi_firmware flashboot/fw
	if [ -f ../fw-audio/aw882xx_acf.bin ]; then
		mkdir -p flashboot/fw
		cp ../fw-audio/aw882xx_acf.bin flashboot/fw/
	fi
	# the package manager's prefix, when tools/mk-jb.sh has fetched one: /jb of the boot volume, which is
	# /private/preboot/jb once the iOS volume is the root -- the volume where a rootless jailbreak keeps its
	# Procursus on an iPhone as well; init grafts it onto /var/jb (src/init.c, mount_writable)
	if [ -d ../jb/root/var/jb ]; then
		cp -a ../jb/root/var/jb flashboot/jb
		mkdir -p flashboot/jb-rw        # where init mounts the prefix's writable copy (src/init.c)
		# and what Sileo runs from /bin, for init to put over the iOS volume's /bin (see the system image below)
		mkdir -p flashboot/jb-bin
		for c in $SILEO_BIN; do
			ln -s /var/jb/usr/bin/$c flashboot/jb-bin/$c
		done
		echo "  the package manager's prefix: $(du -sh flashboot/jb | cut -f1) as /jb of the boot volume"
	fi
	python3 ../tools/apfs/mkapfs.py -z --plain fw -o flashboot.boot.apfs Boot=flashboot | tail -1
	[ -z "$CHECK" ] || ../tools/apfs/check-image.sh flashboot.boot.apfs Boot=flashboot
	# the third container: Apple's App cryptex as it is (10 MB; fetch.sh), for the boot volume's Cryptexes/App
	APP=""
	[ -f $IOS/cryptex-app.dmg ] && APP=$IOS/cryptex-app.dmg
	if [ "$CRYPTEXES" = flash ]; then
		mv flashboot.boot.apfs flashboot.apfs
	elif [ -n "$CRYPTEX_IMAGE" ]; then
		cat flashboot.boot.apfs "$CRYPTEX_IMAGE" $APP > flashboot.apfs
	else
		python3 ../tools/apfs/mkapfs.py -z -o flashboot.os.apfs OS=flashboot.os | tail -1
		[ -z "$CHECK" ] || ../tools/apfs/check-image.sh flashboot.os.apfs OS=flashboot.os
		cat flashboot.boot.apfs flashboot.os.apfs $APP > flashboot.apfs
		rm -f flashboot.os.apfs
	fi
	rm -rf flashboot flashboot.os flashboot.boot.apfs
	echo "flashboot.apfs: $(( $(stat -c %s flashboot.apfs) / 1048576 )) MB"
fi

# --- the system image -----------------------------------------------------------------------------
REMOVED_APPS=../devices/redmi-k40/system-apps-removed.txt
# (SYSTEM_KEEP=1: an existing system.apfs stays as it is even where its inputs are newer -- a root made again from
# prebuilt programs, whose stage0 differs only in its bytes, need not cost 5 GB read and 2.3 GB written)
if [ -n "${SYSTEM_KEEP:-}" ] && [ -f system.apfs ] && [ -z "$SYSTEM" ]; then
	echo "build.sh: SYSTEM_KEEP: system.apfs kept as it is"
elif [ -f $IOS/system.manifest ] && [ -f $CACHE/dyld_shared_cache_arm64 ] &&
	{ [ ! -f system.apfs ] || [ obj/stage0 -nt system.apfs ] || [ $IOS/system.manifest -nt system.apfs ] ||
	  [ $IOS/cryptex -nt system.apfs ] || [ $IOS/cryptex-app -nt system.apfs ] || [ $REMOVED_APPS -nt system.apfs ] ||
	  [ -n "$SYSTEM" ]; }; then
	# what sysimage/select-system.py has chosen since sysimage/rootfs was extracted is not in it, and would not be
	# in the image either (so it was once with the audio plug-ins and the system's sounds: iOS found no
	# speaker and played nothing, though our device was there and the kernel's side worked)
	if [ -f $IOS/.done-rootfs ] && [ $IOS/select-system.py -nt $IOS/.done-rootfs ]; then
		echo "build.sh: sysimage/select-system.py has changed since sysimage/rootfs was extracted: run KEEP=1 sysimage/fetch.sh" >&2
		exit 1
	fi
	rm -rf sysroot
	cp -al $IOS/rootfs sysroot                      # hard links: no copies of the 0.5 GB
	# launchd must load our choice of jobs, not all 500 that iOS has
	rm -rf sysroot/System/Library/LaunchDaemons sysroot/System/Library/NanoLaunchDaemons \
		sysroot/System/Library/LaunchAngels sysroot/System/Library/xpc/launchd.plist
	ln -s /redwood/LaunchDaemons sysroot/System/Library/LaunchDaemons
	mkdir -p sysroot/redwood sysroot/sbin
	# where the kernel mounts the iOS root container off the phone's flash (boot-arg apfs_volume=):
	# iOS has no /System/Volumes, and nothing can make a directory in this image once it is built
	mkdir -p sysroot/System/Volumes/iOS
	# the applications iOS installs on its first boot are system applications here (see select-system.py)
	if [ -d sysroot/private/var/staged_system_apps ]; then
		mv sysroot/private/var/staged_system_apps/* sysroot/Applications/
		rm -rf sysroot/private/var
	fi
	# ... but not the stock ones this phone has no use for (one bundle a line in $REMOVED_APPS, with why): ~300 MB
	# less of the system image, which stays in memory the whole time iOS runs
	if [ -f $REMOVED_APPS ]; then
		while read -r app _; do
			case "$app" in ''|'#'*) continue ;; esac
			if [ -d "sysroot/Applications/$app" ]; then
				rm -rf "sysroot/Applications/$app"   # (hard links: sysimage/rootfs keeps its own)
				echo "  without $app"
			else
				echo "build.sh: $REMOVED_APPS: there is no $app in the system" >&2
			fi
		done < $REMOVED_APPS
	fi
	mv sysroot/sbin/launchd sysroot/sbin/launchd.ios
	cp obj/stage0 sysroot/sbin/launchd
	# the audio DSP's firmware, the phone's own from ../fw-audio (never in the repository), where the kernel reads
	# it once the root is mounted (bsd/dev/hakios.adsp.c, adsp=1): 20 MB that do not fit beside GL=1 in the small image
	if [ -f ../fw-audio/adsp.mdt ]; then
		install_adsp_firmware sysroot/fw
	fi
	umi_firmware sysroot/fw
	# MPSS firmware is much too large for the small boot image. Keep it in the system APFS,
	# only when explicitly requested, after checking every loadable segment against this DTB.
	# This stages the files; a separate XNU MPSS driver is still required to start the modem.
	if [ -n "$MODEM" ] && [ -f ../fw-modem/sdx55m/sbl1.mbn ]; then
		# the Redmi K40's modem is an SDX55 outside the SoC (bsd/dev/alioth_mdm.c, mdm_step=4..5): its images, pulled
		# from the phone's /vendor/firmware_mnt/image/sdx55m, copies of the partitions its SBL asks for (file systems,
		# DDR training, debug policy: work/tools/pull-modem.ps1), and which Sahara id is which file
		# (devices/redmi-k40/sdx55m-sahara.txt). The file systems hold this phone's IMEI: never in a shared image.
		[ -z "$SHARE" ] || { echo "build.sh: MODEM=1 puts this phone's IMEI into the image: not with SHARE=1" >&2; exit 1; }
		mkdir -p sysroot/fw/sdx55m
		cp ../fw-modem/sdx55m/*.mbn ../fw-modem/sdx55m/*.elf sysroot/fw/sdx55m/
		for p in mdm1m9kefs1 mdm1m9kefs2 mdm1m9kefs3 mdmddr msadp; do
			cp ../fw-modem/parts/$p.img sysroot/fw/sdx55m/
		done
		cp ../devices/redmi-k40/sdx55m-sahara.txt sysroot/fw/sdx55m/sahara.txt
		chmod -R u+rw,go+r sysroot/fw/sdx55m
		echo "  the SDX55's images and partition copies: $(du -sh sysroot/fw/sdx55m | cut -f1) in /fw/sdx55m"
		# ... and what it reads over TFTP as /readonly/firmware/image/... (its modem_pr: hardware and carrier
		# configurations), staged by work/wsl/stage-modem-ro.py under the names alioth_mdm.c's tftp_image() looks for
		if [ -d ../fw-modem/ro ]; then
			rm -rf sysroot/fw/mdm && cp -R ../fw-modem/ro sysroot/fw/mdm
			chmod -R u+rw,go+r sysroot/fw/mdm
			echo "  the SDX55's /readonly/ files: $(find sysroot/fw/mdm -type f | wc -l) files, $(du -sh sysroot/fw/mdm | cut -f1) in /fw/mdm"
		fi
	elif [ -n "$MODEM" ]; then
		[ -f ../fw-modem/modem.mdt ] || { echo "build.sh: MODEM=1 needs ../fw-modem/modem.mdt" >&2; exit 1; }
		../devices/poco-x5-pro/tools/modem_firmware.py --dtb ../devices/poco-x5-pro/prebuilt/device-tree.dtb --firmware-dir ../fw-modem \
			--node /soc/qcom,mss@4080000 >/dev/null
		mkdir -p sysroot/fw
		cp ../fw-modem/modem.mdt ../fw-modem/modem.b[0-9][0-9] sysroot/fw/
		# ... and the firmware partition's image/ (its mcfg configurations and the registry's *.jsn, pulled from
		# the phone's /vendor/firmware_mnt/image into ../fw-modem/image), which the modem reads over TFTP (hakios.mpss.c)
		if [ -d ../fw-modem/image ]; then
			rm -rf sysroot/fw/image && cp -R ../fw-modem/image sysroot/fw/image
		fi
	fi
	# Mav17 baseband firmware (BBUpdater looks under /usr/local/standalone/firmware/Baseband/Mav17
	# and /private/preboot/<boot-manifest-hash>/usr/local/standalone/firmware/Baseband/Mav17)
	BB_SRC=
	for cand in ../fw-baseband/Mav17 ../fw-modem/baseband/Mav17; do
		[ -d "$cand" ] && { BB_SRC=$cand; break; }
	done
	if [ "${COMMCENTER-1}" != 0 ] && [ -n "$BB_SRC" ]; then
		BB_HASH=726564776F6F64$(printf '%082d' 0)
		BB_HASH_LC=726564776f6f64$(printf '%082d' 0)
		mkdir -p sysroot/usr/local/standalone/firmware/Baseband/Mav17 \
			sysroot/private/preboot/$BB_HASH/usr/local/standalone/firmware/Baseband/Mav17
		cp -R "$BB_SRC"/. sysroot/usr/local/standalone/firmware/Baseband/Mav17/
		chmod -R u+rw,go+r sysroot/usr/local/standalone/firmware/Baseband/Mav17
		find sysroot/usr/local/standalone/firmware/Baseband/Mav17 -maxdepth 1 -type f -exec ln -f {} \
			sysroot/private/preboot/$BB_HASH/usr/local/standalone/firmware/Baseband/Mav17/ \;
		[ "$BB_HASH" = "$BB_HASH_LC" ] || ln -sfn "$BB_HASH" "sysroot/private/preboot/$BB_HASH_LC"
		echo "  baseband firmware: $(du -sh sysroot/usr/local/standalone/firmware/Baseband/Mav17 | cut -f1) (Mav17)"
	fi
	if [ -d "sysroot/System/Library/Carrier Bundles/iPhone/CMCC_cn.bundle" ] && \
		[ ! -e "sysroot/System/Library/Carrier Bundles/iPhone/46015" ]; then
		ln -s CMCC_cn.bundle "sysroot/System/Library/Carrier Bundles/iPhone/46015"
	fi
	# ... and the speaker amplifiers' configuration, the phone's /vendor/etc/aw882xx_acf.bin (bsd/dev/hakios.speaker.c,
	# for sound=3): Android's own register values, which are not in the repository either
	if [ -f ../fw-audio/aw882xx_acf.bin ]; then
		mkdir -p sysroot/fw
		cp ../fw-audio/aw882xx_acf.bin sysroot/fw/
	fi
	# the package manager's prefix, when tools/mk-jb.sh has fetched one: the Procursus bootstrap with
	# Sileo in it, as /jb. It cannot live at /var/jb in the image -- /private/var is a memory
	# filesystem made afresh at every boot -- so init copies it there (src/init.c, copy_tree).
	if [ -d ../jb/root/var/jb ]; then
		rm -rf sysroot/jb
		cp -a ../jb/root/var/jb sysroot/jb
		# the applications of the prefix are system applications here: LaunchServices builds its
		# database afresh at every boot by walking /Applications, which is how their icons appear
		for app in sysroot/jb/Applications/*.app; do
			[ -d "$app" ] && cp -a "$app" sysroot/Applications/
		done
		# Sileo moves, copies and removes files as root with /bin/mv, /bin/cp, /bin/rm, /bin/mkdir and
		# /bin/chmod -- where a jailbreak with a writable root keeps them -- and iOS's /bin has df and ps
		# alone: every one of those spawns failed with nothing said, and the package it had downloaded never
		# reached apt's archives ("Unable to fetch some archives"). The prefix's own programs, by those names.
		for c in $SILEO_BIN; do
			ln -sf /var/jb/usr/bin/$c sysroot/bin/$c
		done
		echo "  the package manager's prefix: $(du -sh sysroot/jb | cut -f1) as /jb (init puts it at /var/jb)"
	fi
	# our audio device, where the audio server looks for such plug-ins (and for no others: Apple's are left out)
	mkdir -p sysroot/System/Library/Audio/Plug-Ins/HAL
	ln -s /redwood/lib/HakiosAudio.driver sysroot/System/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver
	# the OS cryptex: on a device a separate volume grafted at /System/Cryptexes/OS. It holds the dyld
	# shared cache (dyld looks there first) and a few libraries and resources outside the cache.
	mkdir -p sysroot/System/Cryptexes
	if [ -d $IOS/cryptex ]; then cp -al $IOS/cryptex sysroot/System/Cryptexes/OS; fi
	# the App cryptex, the same way: Safari's daemons (eight launchd jobs run them from there), its settings and
	# the bundles around it, which the root's links reach (System/Library/PreferenceBundles/MobileSafariSettings.bundle...)
	if [ -d $IOS/cryptex-app ]; then cp -al $IOS/cryptex-app sysroot/System/Cryptexes/App; fi
	D=sysroot/System/Cryptexes/OS/System/Library/Caches/com.apple.dyld
	mkdir -p $D
	for f in $CACHE/dyld_shared_cache_arm64*; do
		case "$f" in *.symbols) continue ;; esac     # symbolication data, never mapped
		# -f: a cryptex fetched with the cache already in it would otherwise stop the build
		ln -f "$f" $D/
	done
	# zlib where it saves room, as Apple keeps the root (a small file whole in its attribute): 5.4 GB of
	# files in 2.5 GB, what fits into the phone's RAM beside iOS
	# (fw/sdx55m and fw/mdm, MODEM=1's, as they are: the kernel uses the modem's 84 MB image and the files it reads over
	# TFTP where they lie, hakios.image.c -- a compressed one would be copied, and only 64 copies are kept)
	# (MKAPFS_JOBS=N: that many compressing processes, at a low priority, for a computer that is in use; and a failure
	# is one -- through "| tail -1" it went unnoticed, and the old image stayed, 2026-11-09)
	nice -n 10 python3 ../tools/apfs/mkapfs.py -z --plain fw/sdx55m --plain fw/mdm -o system.apfs System=sysroot,manifest=$IOS/system.manifest | tail -1
	if [ "${PIPESTATUS[0]}" -ne 0 ]; then
		echo "build.sh: mkapfs.py failed: no system.apfs made" >&2
		rm -f system.apfs system.apfs.spool
		exit 1
	fi
	[ -z "$CHECK" ] || ../tools/apfs/check-image.sh system.apfs System=sysroot,manifest=$IOS/system.manifest
	rm -rf sysroot
fi

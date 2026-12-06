#requires -Version 5.1
# 保留 iOS 的数据（可选）：Android 这一半 / Keeping iOS's data (optional): the Android side.
#
# The package's system image and a data area for iOS, installed as Android's own Dynamic System (DSU) files in /data:
# no partition is changed and nothing of Android's moves. start.ps1 -Persist (start-keep-data.bat, 启动-保留数据.bat)
# then has the loader read the system image from there (seconds instead of 2.3 GB over USB) and keeps /private/var on
# the data area. Needs root in Android (Magisk) and an Android that has DSU (gsid, gsi_tool). start.bat never uses it.
#
#   dsu.ps1 status                                     what the phone has and can do (reads only)
#   dsu.ps1 install [-DataGiB 16|32|48] [-SystemOnly]  -SystemOnly: no data area (a 2 GiB one the loader ignores):
#                                                      fast boots, iOS's data stays in RAM, nothing personal on the flash
#   dsu.ps1 remove                                     gsi_tool wipe: the system image and iOS's data area
#   dsu.ps1 reset-data                                 gsi_tool wipe-data: the next keep-data boot makes a new volume
#   dsu.ps1 update                                     (12-06) after a new package: its system image written into the
#                                                      installed DSU by the loader (start.ps1 -UpdateDsu); iOS's data kept
#   -Yes: no questions; -Serial S: that phone; -Lang zh|en; -DryRun: nothing is sent to the phone -- the commands are
#   printed and the phone's answers made up (a phone ready for that step)
#
# Privacy: iOS's data area is NOT encrypted on the flash. README.txt / 说明.txt say what that means.
[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet("status", "install", "remove", "reset-data", "update")][string]$Command = "status",
    [ValidateSet(16, 32, 48)][int]$DataGiB = 0,
    [switch]$SystemOnly,
    [switch]$Yes,
    [switch]$DryRun,
    [string]$Serial = "",
    [ValidateSet("zh", "en")][string]$Lang = ""
)
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$SystemPath = Join-Path $Root "boot\system.apfs"
$CrcPath = "$SystemPath.crc32"
$JsonPath = Join-Path $Root "boot\dsu.json"
# on the phone: adb's own scratch place (the copy is gone again after the install)
$PhoneCopy = "/data/local/tmp/hk-system.apfs"
$PhoneScript = "/data/local/tmp/hk-dsu.sh"
$PhoneLog = "/data/local/tmp/hk-dsu.log"
$PadBytes = [int64]4GB         # system_gsi = the image padded with zeros to this: room for a later, bigger image
$MinDataBytes = [int64]12GB    # the loader ignores a smaller userdata_gsi (loader/dsu_data.c, DD_MIN_BLOCKS)
$SystemOnlyBytes = [int64]2GB  # -SystemOnly: a userdata_gsi that small is never used, iOS's data stays in RAM
$KeepFreeBytes = [int64]10GB   # left free for Android after the install (Google's advice for DSU)
$UseZh = if ($Lang) { $Lang -eq "zh" } else { [Globalization.CultureInfo]::CurrentUICulture.Name -like "zh*" }
$script:DryInstalled = ($Command -ne "install" -or "$env:HK_DRYRUN_FAIL" -eq "installed") -and ("$env:HK_DRYRUN_FAIL" -ne "notinstalled")
$script:PcSha = ""
$script:PadTo = [int64]0

function L([string]$Cn, [string]$En) {
    if ($UseZh) { return $Cn }
    return $En
}

function Say([string]$Text) {
    Write-Host ""
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Warn([string]$Text) { Write-Host $Text -ForegroundColor Yellow }

function Format-GiB([int64]$Bytes) { return ("{0:N1} GiB" -f ($Bytes / 1GB)) }

function Find-Adb {
    $local = Join-Path $Root "bin\adb.exe"
    if ((Test-Path -LiteralPath $local) -or $DryRun) { return $local }
    throw (L "缺少 adb：$local（要在组装好的启动包里运行）" "adb is missing: $local (run this in the assembled package)")
}

# An external command with a time limit, as start.ps1 runs them: both streams read, killed when it hangs.
function Invoke-Tool {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSec = 30
    )
    $argLine = ($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '
    if ($DryRun) {
        Write-Host "  [dry run] adb $argLine" -ForegroundColor DarkGray
        return (Get-DryRunAnswer ($Arguments -join ' '))
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    if (-not $proc.Start()) { throw ((L "无法启动：" "Cannot start: ") + $Exe) }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { $proc.Kill() } catch { }
        throw ((L "命令超时" "Timed out") + " ($TimeoutSec s): adb $($Arguments -join ' ')")
    }
    $text = "$($outTask.Result)$($errTask.Result)"
    if ($proc.ExitCode -ne 0) {
        throw ((L "命令失败" "Failed") + " (exit $($proc.ExitCode)): adb $($Arguments -join ' '):`n$($text.Trim())")
    }
    return $text
}

# -DryRun: the phone's answers, made up -- a phone ready for the step. (Testing the ways out: HK_DRYRUN_FAIL=nophone,
# root, dsu, space, sha, install, busy, installed or notinstalled makes that part fail instead.)
function Get-DryRunAnswer([string]$Line) {
    $fail = "$env:HK_DRYRUN_FAIL"
    if ($Line -eq "devices") {
        if ($fail -eq "nophone") { return "List of devices attached`n" }
        return "List of devices attached`nPHONE`tdevice`n"
    }
    if ($Line -match 'getprop ro\.product\.device') { return "alioth" }
    if ($Line -match 'getprop sys\.boot_completed') { return "1" }
    if ($Line -match 'getprop ro\.boot\.dynamic_partitions') {
        if ($fail -eq "dsu") { return "" }
        return "true"
    }
    if ($Line -match 'getprop ro\.virtual_ab\.enabled') { return "true" }
    if ($Line -match "su -c 'id -u'") {
        if ($fail -eq "root") { throw "Failed (exit 127): /system/bin/sh: su: inaccessible or not found" }
        return "0"
    }
    if ($Line -match 'ls /system/bin/gsi_tool') { return "/system/bin/gsi_tool" }
    if ($Line -match 'gsi_tool status') {
        if ($script:DryInstalled) {
            return "installed`ndisabled`n[0] dsu`ninstalled: system_gsi`nAVB public key (sha1): [NONE]`ninstalled: userdata_gsi`nAVB public key (sha1): [NONE]"
        }
        return "normal"
    }
    if ($Line -match 'find /data/gsi') {
        if ($script:DryInstalled) { return "4294967296 /data/gsi/dsu/dsu/system_gsi.img`n17179869184 /data/gsi/dsu/dsu/userdata_gsi.img" }
        return ""
    }
    if ($Line -match 'pidof gsi_tool') {
        if ($fail -eq "busy") { return "4242" }
        return ""
    }
    if ($Line -match 'df -k /data') {
        $avail = 120000000
        if ($fail -eq "space") { $avail = 20000000 }
        return "Filesystem        1K-blocks      Used Available Use% Mounted on`n/dev/block/dm-50  236000000 100000000 $avail  46% /data"
    }
    if ($Line -match 'blockdev --getsize64') { return "9126805504" }
    if ($Line -match 'sha256sum') {
        if ($fail -eq "sha") { return ("0" * 64) + "  $PhoneCopy" }
        return "$script:PcSha  $PhoneCopy"
    }
    if ($Line -match 'stat -c %s') { return "$script:PadTo" }
    if ($Line -match ('cat ' + [regex]::Escape($PhoneLog))) {
        if ($fail -eq "install") {
            return "0`ngsi_tool: Could not commit live image data`nINSTALL=1`nDISABLE=1`nCANCEL=0`nWIPE=0`nnormal`nDONE"
        }
        $script:DryInstalled = $true
        return "0`nINSTALL=0`nDISABLE=0`ninstalled`ndisabled`n[0] dsu`ninstalled: system_gsi`ninstalled: userdata_gsi`nDONE"
    }
    if ($Line -match 'gsi_tool wipe-data') { return "done" }
    if ($Line -match 'gsi_tool wipe') { $script:DryInstalled = $false }
    return ""
}

function Invoke-Adb([string[]]$Arguments, [int]$TimeoutSec = 30) {
    return Invoke-Tool -Exe $Adb -Arguments (@("-s", $script:Serial) + $Arguments) -TimeoutSec $TimeoutSec
}

# a command for the phone's shell (adb's shell user); its output, trimmed
function Invoke-PhoneShell([string]$Cmd, [int]$TimeoutSec = 30) {
    return (Invoke-Adb @("shell", $Cmd) $TimeoutSec).Trim()
}

# the same as root: su -c '...' (adb joins its arguments and the phone's sh splits them again, so no ' inside: a
# command built here never has one, and nothing typed by the user goes into it)
function Invoke-PhoneRoot([string]$Cmd, [int]$TimeoutSec = 30) {
    if ($Cmd.Contains("'")) { throw "dsu.ps1: a root command with a single quote: $Cmd" }
    return (Invoke-Adb @("shell", "su -c '$Cmd'") $TimeoutSec).Trim()
}

# The phone, chosen as start.ps1 chooses it: exactly one alioth in Android (emulators are never asked anything).
function Select-Phone {
    $out = Invoke-Tool -Exe $Adb -Arguments @("devices") -TimeoutSec 30
    if (-not $script:Serial) {
        $serials = @($out -split "`r?`n" | Where-Object { $_ -match '\s+device\s*$' } | ForEach-Object { ($_ -split '\s+')[0] })
        $serials = @($serials | Where-Object { $_ -notmatch '^(emulator-\d+|127\.0\.0\.1:\d+|localhost:\d+)$' })
        $alioth = @($serials | Where-Object {
            try { (Invoke-Tool -Exe $Adb -Arguments @("-s", $_, "shell", "getprop", "ro.product.device") -TimeoutSec 10).Trim() -match '^alioth(in)?$' } catch { $false }
        })
        if ($alioth.Count -eq 0) {
            $hint = ""
            if ($out -match '\sunauthorized') { $hint = L "（有一台设备在等授权：在手机上点「允许 USB 调试」）" " (a device waits: tap Allow USB debugging on the phone)" }
            throw ((L "没找到手机：要一台开机进了 Android、打开了 USB 调试、用数据线连着这台电脑的 alioth（K40 / POCO F3）" "No phone found: an alioth (K40 / POCO F3) booted into Android, with USB debugging on, connected to this PC") + $hint)
        }
        if ($alioth.Count -gt 1) { throw (L "连着 $($alioth.Count) 台 alioth：用 -Serial 指定一台" "$($alioth.Count) alioths are connected: choose one with -Serial") }
        $script:Serial = $alioth[0]
    }
    Write-Host "serial: $script:Serial"
    $ready = $false
    for ($i = 0; $i -lt 90 -and -not $ready; $i++) {
        try { $ready = (Invoke-PhoneShell "getprop sys.boot_completed" 10) -eq "1" } catch { }
        if (-not $ready) { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw (L "Android 还没启动完：进到 Android 桌面后再运行" "Android has not finished booting: run this again from Android's home screen") }
    $device = Invoke-PhoneShell "getprop ro.product.device"
    if ($device -notmatch '^alioth(in)?$') { throw (L "只支持 alioth，这台是：$device" "Only for the alioth; this one is: $device") }
}

# gsi_tool status, as AOSP's gsi_tool prints it: "normal" (nothing), or "installed" + "enabled"/"disabled" (+ "running"),
# then, for root, each image as "installed: NAME"
function ConvertTo-GsiStatus([string]$Text) {
    $lines = @($Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    return @{
        Text = (@($lines | Where-Object { $_ -notlike "AVB public key*" }) -join ", ")
        Normal = ($lines -contains "normal")
        Installed = ($lines -contains "installed")
        Enabled = ($lines -contains "enabled")
        Disabled = ($lines -contains "disabled")
        Running = ($lines -contains "running")
        Listed = @($lines | Where-Object { $_ -like "installed: *" } | ForEach-Object { $_.Substring(11).Trim() })
    }
}

function Get-GsiStatus { return (ConvertTo-GsiStatus (Invoke-PhoneRoot "gsi_tool status" 60)) }

# What the phone has: root, DSU support, the DSU's state and files, free space, the super partition gsid keeps free.
function Get-PhoneFacts {
    $f = @{ Root = $false; Dynamic = $false; Vab = $false; GsiTool = $false; Busy = $false; Images = @{}
        Free = [int64]-1; Super = [int64]0; SuperGuessed = $false }
    try { $f.Root = (Invoke-PhoneRoot "id -u") -eq "0" } catch { }
    $f.Dynamic = (Invoke-PhoneShell "getprop ro.boot.dynamic_partitions") -eq "true"
    $f.Vab = (Invoke-PhoneShell "getprop ro.virtual_ab.enabled") -eq "true"
    try { $null = Invoke-PhoneShell "ls /system/bin/gsi_tool"; $f.GsiTool = $true } catch { }
    $statusText = ""
    if ($f.Root -and $f.GsiTool) {
        try { $statusText = Invoke-PhoneRoot "gsi_tool status" 60 } catch { $statusText = "error: $($_.Exception.Message)" }
    }
    $f.St = ConvertTo-GsiStatus $statusText
    if ($f.Root) {
        # (libfiemap keeps each image as one file -- NAME.img, or NAME.img.NNNN pieces on file systems that need them)
        try { $files = Invoke-PhoneRoot 'find /data/gsi/dsu -name "*_gsi.img*" -type f -exec stat -c "%s %n" {} + 2>/dev/null; true' 60 } catch { $files = "" }
        foreach ($l in ($files -split "`r?`n")) {
            if ($l.Trim() -match '^(\d+)\s+\S*/(\w+_gsi)\.img(\.\d+)?$') { $f.Images[$Matches[2]] = [int64]$f.Images[$Matches[2]] + [int64]$Matches[1] }
        }
        try { $f.Busy = [bool](Invoke-PhoneRoot "pidof gsi_tool; true") } catch { }
        if ($f.Vab) {
            try { $s = Invoke-PhoneRoot "blockdev --getsize64 /dev/block/by-name/super 2>/dev/null || blockdev --getsize64 /dev/block/bootdevice/by-name/super" } catch { $s = "" }
            if ($s -match '^\d+$') { $f.Super = [int64]$s } else { $f.Super = $KeepFreeBytes; $f.SuperGuessed = $true }
        }
    } elseif ($f.Vab) { $f.Super = $KeepFreeBytes; $f.SuperGuessed = $true }
    try {
        $df = @((Invoke-PhoneShell "df -k /data") -split "`r?`n" | Where-Object { $_.Trim() })
        $tok = @($df[-1].Trim() -split '\s+')
        if ($tok.Count -ge 4 -and $tok[-3] -match '^\d+$') { $f.Free = [int64]$tok[-3] * 1KB }
    } catch { }
    return $f
}

function Get-DsuState($f) {
    $st = $f.St
    if (-not $f.Root) { return "noroot" }
    if (-not $f.Dynamic -or -not $f.GsiTool) { return "nodsu" }
    if ($st.Running) { return "running" }
    if ($st.Normal -and -not $st.Installed -and $st.Listed.Count -eq 0) { return "none" }
    $both = $f.Images.ContainsKey("system_gsi") -and $f.Images.ContainsKey("userdata_gsi")
    if ($st.Installed -and -not $both) { return "stale" }
    if ($st.Installed -and $st.Disabled) { return "ready" }
    if ($st.Installed -and $st.Enabled) { return "enabled" }
    return "half"
}

function YesNo($v) {
    if ($v) { return (L "有" "yes") }
    return (L "没有" "no")
}

function Show-Facts($f) {
    $rootNote = ""
    if (-not $f.Root) { $rootNote = L "（Magisk 问的时候请允许「Shell」）" " (allow Shell when Magisk asks)" }
    Write-Host ("  root (su): " + (YesNo $f.Root) + $rootNote)
    Write-Host ((L "  动态分区：" "  dynamic partitions: ") + (YesNo $f.Dynamic) + ", gsi_tool: " + (YesNo $f.GsiTool))
    if ($f.Vab) {
        $guess = ""
        if ($f.SuperGuessed) { $guess = L "（估计值）" " (a guess)" }
        Write-Host ((L "  Virtual A/B：是；gsid 要求另外留出 super 分区的大小 " "  Virtual A/B: yes; gsid keeps the super partition's size free as well, ") + (Format-GiB $f.Super) + $guess)
    }
    if ($f.St.Text) { Write-Host ("  gsi_tool status: " + $f.St.Text) }
    $imgs = @($f.Images.Keys | Sort-Object | ForEach-Object { "$_ $(Format-GiB $f.Images[$_])" })
    if ($imgs.Count -gt 0) { Write-Host ((L "  DSU 的镜像文件：" "  the DSU's image files: ") + ($imgs -join ", ")) }
    if ($f.Free -ge 0) { Write-Host ((L "  /data 剩余：" "  /data free: ") + (Format-GiB $f.Free)) }
}

# What /data needs at install time: gsid wants, for each image, its size plus (Virtual A/B) the super partition's size
# free, with the 2.3 GB copy still there; and Android should keep 10 GiB after it. A GiB more for good measure.
function Get-NeedBytes([int64]$Data, [int64]$Gsi, [int64]$Copy, [int64]$Super) {
    return $Data + $Gsi + [Math]::Max($Copy + $Super, $KeepFreeBytes) + [int64]1GB
}

function Show-SizeChoices($f, [int64]$Copy, [int64]$Gsi) {
    foreach ($g in 16, 32, 48) {
        $need = Get-NeedBytes ([int64]$g * 1GB) $Gsi $Copy $f.Super
        $fits = L "不够" "not enough"
        if ($f.Free -ge $need) { $fits = L "够" "fits" }
        Write-Host ("  {0} GiB: {1} {2} -> {3}" -f $g, (L "需要约" "needs about"), (Format-GiB $need), $fits)
    }
}

function Get-PrivacyText {
    $cn = "隐私，说清楚：iOS 的数据（照片、信息、Wi-Fi 密码、钥匙串、应用数据、保留的日志）以明文存在手机闪存上。" +
        "有 root、解锁的 bootloader（这个移植本来就要解锁）或 EDL 的人，不需要任何密码就能读出来；iOS 的锁屏密码不会加密它。" +
        "删除 DSU 不保证数据马上被抹掉，恢复出厂设置才算干净。Android 自己的数据照旧加密，不受影响。"
    $en = "Privacy, plainly: iOS's data (photos, messages, Wi-Fi passwords, the keychain, app data, kept logs) is stored " +
        "unencrypted on the phone's flash. Anyone with root, an unlocked bootloader (which this port needs anyway) or EDL " +
        "can read it without any password; an iOS passcode does not encrypt it. Removing the DSU does not guarantee the " +
        "data is erased; a factory reset does. Android's own data stays encrypted as before."
    return (L $cn $en)
}

function Confirm-Step([string]$Text) {
    Write-Host ""
    Write-Host $Text -ForegroundColor Yellow
    if ($Yes) { return }
    if ($DryRun) { Write-Host "  [dry run] (would ask: yes = go on)" -ForegroundColor DarkGray; return }
    $a = Read-Host (L "输入 yes 继续（其他任何输入 = 不做）" "Type yes to go on (anything else stops here)")
    if ("$a".Trim() -ne "yes") { throw (L "没做任何改动。" "Stopped; nothing was changed.") }
}

function Read-DataSize($f, [int64]$Copy, [int64]$Gsi) {
    Say (L "iOS 数据区的大小" "The size of iOS's data area")
    Show-SizeChoices $f $Copy $Gsi
    if ($Yes -or $DryRun) { Write-Host (L "  用 16 GiB（-DataGiB 可以改）" "  16 GiB (-DataGiB chooses another)"); return 16 }
    $a = "$(Read-Host (L '输入 16、32 或 48（直接回车 = 16）' 'Type 16, 32 or 48 (Enter alone = 16)'))".Trim()
    if (-not $a) { return 16 }
    if ($a -notin "16", "32", "48") { throw (L "没有这个选项：$a" "Not one of the choices: $a") }
    return [int]$a
}

# boot\system.apfs.crc32 (assemble.sh): "<CRC-32 in hex> <bytes>"
function Read-PackageCrc {
    if (-not (Test-Path -LiteralPath $CrcPath)) { return $null }
    $t = ([IO.File]::ReadAllText($CrcPath)).Trim()
    if ($t -match '^(?:crc32\s+)?([0-9a-fA-F]{1,8})\b') { return $Matches[1].ToLower() }
    return $null
}

function Show-PackageRecord {
    if (Test-Path -LiteralPath $SystemPath) {
        $crc = Read-PackageCrc
        if (-not $crc) { $crc = L "没有 system.apfs.crc32（启动-保留数据.bat 没法核对，会从内存启动）" "no system.apfs.crc32 (start-keep-data.bat cannot check, it boots from RAM)" }
        Write-Host ((L "  这个包的 system.apfs：" "  this package's system.apfs: ") + (Format-GiB (Get-Item -LiteralPath $SystemPath).Length) + ", CRC-32 " + $crc)
    }
    if (-not (Test-Path -LiteralPath $JsonPath)) { return }
    try { $r = [IO.File]::ReadAllText($JsonPath) | ConvertFrom-Json } catch { return }
    Write-Host ("  boot\dsu.json: " + (L "安装于 " "installed ") + $r.installed + (L "，数据区 " ", data area ") + $r.data_gib + " GiB, system.apfs CRC-32 " + $r.system_apfs_crc32)
    if ((Test-Path -LiteralPath $SystemPath) -and [int64]$r.system_apfs_bytes -ne (Get-Item -LiteralPath $SystemPath).Length) {
        Warn (L "  这个包的 system.apfs 不是 DSU 里装的那个（换过包？）：启动-保留数据.bat 会发现并改从内存启动。用新的要先删除再安装（数据会清空）。" "  This package's system.apfs is not the one in the DSU (a new package?): start-keep-data.bat notices and boots from RAM. To use the new one: remove, then install (the data goes).")
    }
}

function Remove-PackageRecord {
    if ((Test-Path -LiteralPath $JsonPath) -and -not $DryRun) { Remove-Item -LiteralPath $JsonPath -Force }
}

function Invoke-Status {
    Say (L "手机" "The phone")
    $f = Get-PhoneFacts
    Show-Facts $f
    Show-PackageRecord
    Say (L "结论" "What it means")
    switch (Get-DsuState $f) {
        "noroot" { Warn (L "Android 里没有 root：安装 DSU 和每次「启动-保留数据」前的检查都要 root（Magisk）。" "No root in Android: installing the DSU, and the check before every keep-data boot, need root (Magisk).") }
        "nodsu" { Warn (L "这个 Android 没有 DSU（动态分区 + gsi_tool）：保留数据模式在这里用不了；「启动.bat」照常可用。" "This Android has no DSU (dynamic partitions + gsi_tool): keep-data mode cannot work here; start.bat works as always.") }
        "running" { Warn (L "Android 现在正运行着一个 DSU：先重启回普通的 Android。" "Android is running a DSU right now: restart the phone into its normal Android first.") }
        "none" {
            Write-Host (L "还没装 DSU。「安装DSU.bat」（dsu.bat install）可以装；各种数据区大小需要的剩余空间：" "No DSU installed. dsu.bat install can install one; the free space each data area size needs:")
            $size = [int64]2600000000
            if (Test-Path -LiteralPath $SystemPath) { $size = (Get-Item -LiteralPath $SystemPath).Length }
            $gsi = $PadBytes
            if ($size -gt $PadBytes) { $gsi = [int64][Math]::Ceiling($size / 1GB) * 1GB }
            Show-SizeChoices $f $size $gsi
        }
        "ready" {
            Write-Host (L "已安装，对 Android 自己的启动是关闭的。「启动-保留数据.bat」用它启动 iOS。" "Installed, and off for Android's own boots. start-keep-data.bat boots iOS with it.") -ForegroundColor Green
            if ([int64]$f.Images["userdata_gsi"] -ge $MinDataBytes) {
                Write-Host ((L "iOS 的数据保存在它的数据区里：" "iOS's data is kept in its data area: ") + (Format-GiB $f.Images["userdata_gsi"]))
            } else {
                Write-Host (L "只装了系统镜像（数据区小于 12 GiB，启动程序不用它）：启动快，iOS 的数据仍在内存里。" "The system image only (a data area under 12 GiB, which the loader does not use): fast boots, iOS's data still in RAM.")
            }
        }
        "enabled" { Warn (L "已安装，但被设成了「Android 下次开机时启动它」。「启动-保留数据.bat」会先把它关掉；也可以手动：adb shell su -c `"gsi_tool disable`"。在这之前别重启进 Android。" "Installed, but set to start at Android's next boot. start-keep-data.bat turns that off first; by hand: adb shell su -c `"gsi_tool disable`". Do not restart into Android before that.") }
        "stale" { Warn (L "gsid 记着一个 DSU，可是它的镜像文件不在了（清过 Android 的数据？）：「删除DSU.bat」，再重新安装。" "gsid lists a DSU but its image files are gone (Android's data wiped?): dsu.bat remove, then install again.") }
        default { Warn (L "有一个没装完的 DSU（或者不是这个包装的）：「删除DSU.bat」（dsu.bat remove）能清掉；如果是你自己装的别的 DSU，先想清楚。" "A DSU install that did not finish (or one that is not this package's): dsu.bat remove cleans it up; if it is another DSU of yours, think first.") }
    }
}

function Invoke-Install {
    if (-not (Test-Path -LiteralPath $SystemPath)) { throw (L "缺少系统镜像：$SystemPath" "The system image is missing: $SystemPath") }
    $size = [int64](Get-Item -LiteralPath $SystemPath).Length
    $gsi = $PadBytes
    if ($size -gt $PadBytes) { $gsi = [int64][Math]::Ceiling($size / 1GB) * 1GB }
    $script:PadTo = $gsi
    Say (L "手机" "The phone")
    $f = Get-PhoneFacts
    Show-Facts $f
    switch (Get-DsuState $f) {
        "noroot" { throw (L "Android 里没有 root（su）：安装 DSU 要 root（Magisk；手机上弹窗时允许「Shell」）。" "No root (su) in Android: installing the DSU needs root (Magisk; allow Shell when the phone asks).") }
        "nodsu" { throw (L "这个 Android 没有 DSU（动态分区 + /system/bin/gsi_tool）：装不了。" "This Android has no DSU (dynamic partitions + /system/bin/gsi_tool): it cannot be installed here.") }
        "running" { throw (L "Android 现在正运行着一个 DSU：先重启回普通的 Android。" "Android is running a DSU right now: restart the phone into its normal Android first.") }
        "none" { }
        default { throw (L "手机上已经有一个 DSU（$($f.St.Text)）。「DSU状态.bat」看详情；重装要先「删除DSU.bat」（iOS 的数据会一起删掉）。" "There is a DSU on the phone already ($($f.St.Text)). dsu.bat status tells more; to install again, dsu.bat remove first (iOS's data goes with it).") }
    }
    if ($f.Busy) { throw (L "手机上有一个 gsi_tool 正在运行（另一个安装？）：等它结束再来。" "A gsi_tool is running on the phone (another install?): wait for it to end.") }
    if ($f.Free -lt 0) { throw (L "读不出 /data 的剩余空间。" "Could not read /data's free space.") }
    if ($SystemOnly) {
        $ud = $SystemOnlyBytes
    } else {
        $g = $DataGiB
        if ($g -eq 0) { $g = Read-DataSize $f $size $gsi }
        $ud = [int64]$g * 1GB
    }
    $need = Get-NeedBytes $ud $gsi $size $f.Super
    Write-Host ("  system_gsi {0} (system.apfs {1} + zeros), userdata_gsi {2}; {3} {4}" -f (Format-GiB $gsi), (Format-GiB $size), (Format-GiB $ud), (L "需要剩余约" "needs about"), (Format-GiB $need))
    if ($f.Free -lt $need) {
        if (-not $SystemOnly) { Show-SizeChoices $f $size $gsi }
        throw (L "/data 的剩余空间不够：需要约 $(Format-GiB $need)，只有 $(Format-GiB $f.Free)。清出空间，或者选小一点的数据区（-DataGiB 16，或 -SystemOnly）。" "Not enough free space in /data: about $(Format-GiB $need) needed, $(Format-GiB $f.Free) there. Make room, or choose a smaller data area (-DataGiB 16, or -SystemOnly).")
    }
    if ($SystemOnly) {
        Confirm-Step (L "要装：只有系统镜像（苹果的文件，没有个人数据），作为 Android 的「动态系统」(DSU) 文件放进 /data。不改分区，Android 的东西不动。iOS 的数据仍在内存里。" "About to install: the system image only (Apple's files, nothing personal), as Android's Dynamic System (DSU) files in /data. No partition is changed, nothing of Android's moves. iOS's data stays in RAM.")
    } else {
        Confirm-Step ((L "要装：系统镜像 + $([int]($ud / 1GB)) GiB 的 iOS 数据区，作为 Android 的「动态系统」(DSU) 文件放进 /data。不改分区，Android 的东西不动。" "About to install: the system image and a $([int]($ud / 1GB)) GiB data area for iOS, as Android's Dynamic System (DSU) files in /data. No partition is changed, nothing of Android's moves.") + "`n`n" + (Get-PrivacyText))
    }

    Say (L "system.apfs 在电脑上的 SHA-256" "system.apfs's SHA-256 on this PC")
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $SystemPath).Hash.ToLower()
    $script:PcSha = $sha
    Write-Host $sha
    Say ((L "把系统镜像传到手机上（" "Copying the system image to the phone (") + (Format-GiB $size) + (L "，USB 下一两分钟）" ", a minute or two over USB)"))
    try { $null = Invoke-PhoneRoot "rm -f $PhoneCopy $PhoneScript $PhoneLog" } catch { }
    try {
        $null = Invoke-Adb @("push", $SystemPath, $PhoneCopy) 1800
        Say (L "核对手机上的副本" "Checking the copy on the phone")
        $psha = ((Invoke-PhoneShell "sha256sum $PhoneCopy" 600) -split '\s+')[0].ToLower()
        Write-Host $psha
        if ($psha -ne $sha) { throw (L "手机上的副本和电脑上的不一样（USB 传输出错？）：已删掉，什么都没装。" "The copy on the phone differs from this PC's (a USB error?): deleted, nothing installed.") }
        if ($gsi -ne $size) {
            # (zeros after the APFS container: the loader reads only the container's own length)
            $null = Invoke-PhoneShell "truncate -s $gsi $PhoneCopy"
            if ((Invoke-PhoneShell "stat -c %s $PhoneCopy") -ne "$gsi") { throw (L "副本没能补零到 $gsi 字节：已删掉，什么都没装。" "The copy could not be padded to $gsi bytes: deleted, nothing installed.") }
        }
    } catch {
        try { $null = Invoke-PhoneRoot "rm -f $PhoneCopy" } catch { }
        throw
    }

    Say (L "安装（gsi_tool，在手机上以 root 运行，几分钟）" "Installing (gsi_tool, as root on the phone, a few minutes)")
    # On the phone, detached from adb (nohup): a cable that goes meanwhile cannot leave the install half done, or one that
    # Android would boot at its next start -- gsi_tool install always ends by enabling the image for one boot, so it is
    # disabled AT ONCE in the same script. The image goes to gsid through a pipe of the root shell: SELinux lets gsid read
    # that, not a file of /data/local/tmp. A failed install is cancelled and wiped there too (the phone had no DSU before).
    $install = "cat $PhoneCopy | gsi_tool install --gsi-size $gsi --userdata-size $ud --no-reboot"
    $body = @"
#!/system/bin/sh
# dsu.ps1 install, on the phone as root; detaches itself first
if [ "`$1" != child ]; then nohup sh $PhoneScript child > /dev/null 2>&1 & exit 0; fi
{
  id -u
  $install
  rc=`$?
  echo INSTALL=`$rc
  gsi_tool disable
  echo DISABLE=`$?
  rm -f $PhoneCopy
  if [ `$rc -ne 0 ]; then
    gsi_tool cancel
    echo CANCEL=`$?
    gsi_tool wipe
    echo WIPE=`$?
  fi
  gsi_tool status
  echo DONE
} > $PhoneLog 2>&1
"@
    $body = $body -replace "`r`n", "`n"
    if ($DryRun) { foreach ($l in $body -split "`n") { Write-Host "  [dry run] | $l" -ForegroundColor DarkGray } }
    $local = Join-Path ([IO.Path]::GetTempPath()) ("hk-dsu-" + [guid]::NewGuid().ToString("N") + ".sh")
    [IO.File]::WriteAllText($local, $body, (New-Object Text.UTF8Encoding($false)))
    try { $null = Invoke-Adb @("push", $local, $PhoneScript) 60 } finally { Remove-Item -LiteralPath $local -Force }
    $null = Invoke-PhoneRoot "sh $PhoneScript" 60
    $t0 = Get-Date
    $log = ""
    $done = $false
    for ($i = 1; $i -le 120 -and -not $done; $i++) {
        if (-not $DryRun) { Start-Sleep -Seconds 10 }
        try { $log = Invoke-PhoneRoot "cat $PhoneLog 2>/dev/null; true" 30 } catch {
            Warn (L "  （这次没读到手机；安装在手机上照样进行）" "  (the phone did not answer this time; the install goes on there)")
            continue
        }
        $done = $log -match '(?m)^DONE\s*$'
        if ($done -or $i % 3 -eq 0) {
            $last = @($log -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
            Write-Host ("  [{0} s] {1}" -f [int]((Get-Date) - $t0).TotalSeconds, $last)
        }
    }
    if (-not $done) {
        throw (L "20 分钟了还没装完。安装在手机上自己继续（和 USB 无关）；过一会儿运行「DSU状态.bat」看结果。在它显示 disabled 之前别重启手机。" "Not finished after 20 minutes. The install goes on by itself on the phone (USB or not); run dsu.bat status later. Do not restart the phone before it says disabled.")
    }
    foreach ($l in $log -split "`r?`n") { if ($l.Trim()) { Write-Host "  | $l" -ForegroundColor DarkGray } }
    $rc = -1
    if ($log -match 'INSTALL=(\d+)') { $rc = [int]$Matches[1] }
    if ($rc -ne 0) {
        throw (L "gsi_tool install 失败（INSTALL=$rc，原因见上面手机的输出）：手机上已经 cancel + wipe，没装完的部分和副本都删了。" "gsi_tool install failed (INSTALL=$rc, the phone's reason above): cancelled and wiped on the phone, the half-done parts and the copy removed.")
    }
    $st = Get-GsiStatus
    if ($st.Installed -and $st.Enabled) {
        Warn (L "DSU 还被设成「Android 下次开机时启动」：现在关掉（gsi_tool disable）" "The DSU is still set to start at Android's next boot: turning that off now (gsi_tool disable)")
        $null = Invoke-PhoneRoot "gsi_tool disable" 60
        $st = Get-GsiStatus
    }
    if (-not $st.Installed -or -not $st.Disabled) {
        throw (L "装完后 gsi_tool status 不是 installed + disabled（$($st.Text)）。先别重启手机；运行「DSU状态.bat」，必要时「删除DSU.bat」。" "After the install gsi_tool status is not installed + disabled ($($st.Text)). Do not restart the phone yet; run dsu.bat status, and dsu.bat remove if needed.")
    }
    $sw.Stop()

    $dataGib = 0
    if (-not $SystemOnly) { $dataGib = [int]($ud / 1GB) }
    $record = [ordered]@{
        installed = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        data_gib = $dataGib
        system_only = [bool]$SystemOnly
        system_gsi_bytes = $gsi
        userdata_gsi_bytes = $ud
        system_apfs_bytes = $size
        system_apfs_sha256 = $sha
        system_apfs_crc32 = (Read-PackageCrc)
        seconds = [int]$sw.Elapsed.TotalSeconds
    }
    $json = $record | ConvertTo-Json
    if ($DryRun) {
        foreach ($l in $json -split "`r?`n") { Write-Host "  [dry run] boot\dsu.json | $l" -ForegroundColor DarkGray }
    } else {
        [IO.File]::WriteAllText($JsonPath, $json + "`n", (New-Object Text.UTF8Encoding($false)))
    }

    Say (L "装好了" "Installed")
    Write-Host (L "以后用「启动-保留数据.bat」（start-keep-data.bat）启动：系统镜像从 DSU 读入，几秒钟；" "From now on start-keep-data.bat (启动-保留数据.bat) boots iOS with the system image read from the DSU, in seconds;") -ForegroundColor Green
    if ($SystemOnly) {
        Write-Host (L "iOS 的数据仍在内存里（-SystemOnly）。" "iOS's data stays in RAM (-SystemOnly).")
    } else {
        Write-Host (L "iOS 的数据保存在数据区里（第一次启动时建一个空的卷）。" "iOS's data is kept in the data area (the first boot makes an empty volume there).")
    }
    Write-Host (L "「启动.bat」照旧从内存启动，不碰 DSU。" "start.bat still boots from RAM and does not touch the DSU.")
    Write-Host (L "别用 Android 开发者选项里的「DSU 加载程序」/「动态系统」，也别点「动态系统」通知里的按钮：会删掉这个 DSU（连同 iOS 的数据），或让 Android 去启动它。" "Do not use Android's Developer options > DSU Loader / Dynamic System, nor the buttons of a Dynamic System notification: they delete this DSU (iOS's data with it) or make Android boot it.")
}

function Invoke-Remove {
    Say (L "手机" "The phone")
    $f = Get-PhoneFacts
    Show-Facts $f
    $state = Get-DsuState $f
    if ($state -eq "noroot") { throw (L "Android 里没有 root（su）：删除 DSU 要 root。" "No root (su) in Android: removing the DSU needs root.") }
    if ($state -eq "nodsu") { throw (L "这个 Android 没有 DSU（gsi_tool），也就没有要删的。" "This Android has no DSU (gsi_tool), so there is nothing to remove.") }
    if ($state -eq "running") { throw (L "Android 现在正运行着一个 DSU：先重启回普通的 Android。" "Android is running a DSU right now: restart the phone into its normal Android first.") }
    if ($state -eq "none") {
        Write-Host (L "手机上没有 DSU，不用删。" "There is no DSU on the phone: nothing to remove.")
        try { $null = Invoke-PhoneRoot "rm -f $PhoneCopy $PhoneScript $PhoneLog" } catch { }
        Remove-PackageRecord
        return
    }
    if ($f.Busy) { throw (L "手机上有一个 gsi_tool 正在运行（还在安装？）：等它结束再来。" "A gsi_tool is running on the phone (an install still going?): wait for it to end.") }
    $cn = "删除手机上的 DSU：系统镜像和 iOS 的数据区（照片、应用、设置……）都会删掉，不能恢复。" +
        "删掉后那些块只是还给了 Android，在被重新写过之前可能还读得出来；要确保抹掉，恢复出厂设置。"
    $en = "Removing the phone's DSU: the system image and iOS's data area (photos, apps, settings...) go, for good. " +
        "The blocks are only given back to Android and may stay readable until they are written again; a factory reset is the sure way to erase them."
    Confirm-Step (L $cn $en)
    Say "gsi_tool cancel + wipe"
    # (cancel: an install that did not finish; it complains when there is none)
    try { $null = Invoke-PhoneRoot "gsi_tool cancel" 60 } catch { }
    $out = Invoke-PhoneRoot "gsi_tool wipe" 300
    if ($out) { Write-Host "  $out" }
    try { $null = Invoke-PhoneRoot "rm -f $PhoneCopy $PhoneScript $PhoneLog" } catch { }
    $st = Get-GsiStatus
    Write-Host "  gsi_tool status: $($st.Text)"
    if (-not $st.Normal) { throw (L "删除后 gsi_tool status 不是 normal（$($st.Text)）：运行「DSU状态.bat」看看。" "After the wipe gsi_tool status is not normal ($($st.Text)): run dsu.bat status.") }
    Remove-PackageRecord
    Write-Host (L "删好了。「启动.bat」照常从内存启动。" "Removed. start.bat boots from RAM as always.") -ForegroundColor Green
}

function Invoke-ResetData {
    Say (L "手机" "The phone")
    $f = Get-PhoneFacts
    Show-Facts $f
    $state = Get-DsuState $f
    if ($state -eq "noroot") { throw (L "Android 里没有 root（su）：要 root。" "No root (su) in Android: this needs root.") }
    if ($state -eq "running") { throw (L "Android 现在正运行着一个 DSU：先重启回普通的 Android。" "Android is running a DSU right now: restart the phone into its normal Android first.") }
    if ($state -ne "ready" -and $state -ne "enabled") { throw (L "手机上没有装好的 DSU：没有要清空的。" "There is no installed DSU on the phone: nothing to empty.") }
    if ([int64]$f.Images["userdata_gsi"] -lt $MinDataBytes) {
        Write-Host (L "这个 DSU 没有数据区（只装了系统镜像）：没有要清空的。" "This DSU has no data area (the system image only): nothing to empty.")
        return
    }
    $cn = "清空 iOS 的数据：下次用「启动-保留数据.bat」启动时，数据区重新做成一个空的卷，照片、应用、设置都没了。" +
        "这不是抹除：旧的内容在被新卷覆盖之前还留在那些块上。"
    $en = "Emptying iOS's data: the next start-keep-data.bat makes a new, empty volume on the data area; photos, apps and settings are gone. " +
        "This is not an erase: the old contents stay on those blocks until the new volume writes over them."
    Confirm-Step (L $cn $en)
    Say "gsi_tool wipe-data"
    $out = Invoke-PhoneRoot "gsi_tool wipe-data" 300
    if ($out) { Write-Host "  $out" }
    Write-Host (L "好了：数据区开头的标记已清掉。下次「启动-保留数据.bat」时，启动程序把它当成新的数据区，iOS 在上面建一个新卷。" "Done: the mark at the start of the data area is gone. At the next start-keep-data.bat the loader takes it as a new data area, and iOS makes a new volume there.") -ForegroundColor Green
}

try {
    if ($DryRun) {
        Write-Host (L "DRY RUN：不给手机发任何命令。下面打印要执行的命令；手机的回答是编的（一台这一步一切就绪的手机）。" "DRY RUN: nothing is sent to the phone. The commands are printed below; the phone's answers are made up (a phone ready for this step).") -ForegroundColor Magenta
    }
    $Adb = Find-Adb
    Say (L "找手机" "Finding the phone")
    Select-Phone
    switch ($Command) {
        "status" { Invoke-Status }
        "install" { Invoke-Install }
        "remove" { Invoke-Remove }
        "reset-data" { Invoke-ResetData }
        "update" {
            # (12-06) the loader does it (oem dsu write): start.ps1 -UpdateDsu checks the DSU in Android, boots the loader,
            # writes the package's system.apfs into system_gsi, reads it back, checks the CRC-32 and returns to Android
            $startArgs = @("-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $Root "start.ps1"), "-UpdateDsu")
            if ($Serial) { $startArgs += @("-Serial", $Serial) }
            if ($DryRun) { $startArgs += "-DryRun" }
            & powershell.exe @startArgs
            if ($LASTEXITCODE -ne 0) { throw (L "更新 DSU 没有完成（见上面）。" "The DSU update did not finish (see above).") }
        }
    }
    if ($DryRun) { Write-Host ""; Write-Host (L "DRY RUN：什么都没发给手机，也没写任何文件。" "DRY RUN: nothing was sent to the phone and no file was written.") -ForegroundColor Magenta }
} catch {
    Write-Host ""
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host "(dsu.ps1 $Command, line $($_.InvocationInfo.ScriptLineNumber))" -ForegroundColor DarkGray
    exit 1
}
exit 0

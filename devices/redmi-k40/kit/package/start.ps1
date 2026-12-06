#requires -Version 5.1
# Redmi K40 / POCO F3 (alioth) 上的 iOS 16：一键内存启动。不刷写、不擦除任何分区；重启手机即回到 Android。
[CmdletBinding()]
# -Back：相机 App 里「后置摄像头」用哪一颗：wide 主摄（默认）、ultra 超广角、macro 微距
# -Persist（start-keep-data.bat / 启动-保留数据.bat，可选）：系统镜像从手机上的 DSU 读入（dsu.ps1 install 装的），
#   核对过 CRC-32 才用，iOS 的数据保存在 DSU 的数据区（闪存上，未加密）；DSU 有任何不对就照常从内存启动、不带数据卷参数。
#   这种启动默认 logsave=0（控制台日志不写进数据区）；-KeepLogs 保留。
# -DryRun：不碰手机，只打印要执行的命令（手机的回答是编的），以及改好的内核参数。
# -UpdateDsu（dsu.ps1 update / 更新DSU.bat）：（2026-12-06）换了新版本的包以后，把这个包的 system.apfs 写进手机上已装好的
#   DSU（loader 的 oem dsu write：只写 system_gsi 自己的范围，写完读回比对），再核对 CRC-32，然后回到 Android，不启动 iOS。
#   iOS 的数据区不动（重装 DSU 才会清空它）。需要的 loader：12-06 以后的。
param([string]$Serial = "", [ValidateSet("wide", "ultra", "macro")][string]$Back = "wide", [switch]$TouchExit, [switch]$NoBaseband,
    [switch]$Persist, [switch]$KeepLogs, [switch]$DryRun, [switch]$UpdateDsu)
if ($UpdateDsu) { $Persist = $true }   # (the same checks in Android: installed, disabled, the image files there)
$Image = "alioth-boot.img"
$Payload = "run-payload.bin"
$SystemImage = "system.apfs"
$OutDir = Join-Path ([IO.Path]::GetTempPath()) ("alioth-" + [guid]::NewGuid().ToString("N"))

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$BootDir = Join-Path $Root "boot"
if (-not $OutDir) { $OutDir = Join-Path ([IO.Path]::GetTempPath()) ("alioth-" + [guid]::NewGuid().ToString("N")) }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$Stamp = Get-Date -Format "HHmmss"
$Tag = "run$Stamp"

function Say([string]$Text) {
    Write-Host ""
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Resolve-Input([string]$Name) {
    if ([IO.Path]::IsPathRooted($Name)) { return $Name }
    return (Join-Path $BootDir $Name)
}

function Find-Tool([string]$Name) {
    $local = Join-Path $Root ("bin\" + $Name + ".exe")
    if ((Test-Path -LiteralPath $local) -or $DryRun) { return $local }
    throw "缺少启动工具：$local"
}

# -DryRun：手机（adb、bootloader、loader）的回答是编的 —— 一台一切就绪的手机，好把整个流程走一遍。
# （测试回退的路：环境变量 HK_DRYRUN_FAIL=root|status|enabled|images|dsu|oldloader|verify 让那一步「失败」）
function Get-DryRunAnswer([string]$Exe, [string[]]$Arguments) {
    $line = $Arguments -join ' '
    $fail = "$env:HK_DRYRUN_FAIL"
    if ((Split-Path -Leaf $Exe) -like "adb*") {
        if ($line -eq "devices") { return "List of devices attached`nPHONE`tdevice`n" }
        if ($line -match 'getprop ro\.product\.device') { return "alioth`n" }
        if ($line -match 'getprop sys\.boot_completed') { return "1`n" }
        if ($line -match "su -c 'id -u'") {
            if ($fail -eq "root") { throw "命令失败 (exit 127): adb $($line):`n/system/bin/sh: su: inaccessible or not found" }
            return "0`n"
        }
        if ($line -match 'gsi_tool disable') { $script:DryRunDisabled = $true; return "" }
        if ($line -match 'gsi_tool status') {
            if ($fail -eq "status") { return "normal`n" }
            if ($fail -eq "enabled" -and -not $script:DryRunDisabled) { return "installed`nenabled`n[0] dsu`ninstalled: system_gsi`ninstalled: userdata_gsi`n" }
            return "installed`ndisabled`n[0] dsu`ninstalled: system_gsi`ninstalled: userdata_gsi`n"
        }
        if ($line -match 'find /data/gsi') {
            if ($fail -eq "images") { return "" }
            return "4294967296 /data/gsi/dsu/dsu/system_gsi.img`n17179869184 /data/gsi/dsu/dsu/userdata_gsi.img`n"
        }
        if ($line -match 'reboot bootloader') { $script:DryRunInBootloader = $true }
        return ""
    }
    if ($line -eq "devices") {
        if ($script:DryRunInBootloader) { return "PHONE`tfastboot`n" }
        return ""
    }
    if ($line -match 'getvar product') { return "product: xnuloader`n" }
    if ($line -match 'oem dsu$' -and $fail -eq "dsu") { throw "命令失败 (exit 1): fastboot $($line):`nFAILED (remote: 'no DSU image (see oem log)')" }
    if ($line -match 'oem verify') {
        if ($fail -eq "oldloader") { throw "命令失败 (exit 1): fastboot $($line):`nFAILED (remote: 'no download yet')" }
        $crc = $script:ExpectedCrc
        if ($fail -eq "verify") { $crc = 0xdeadbeef }
        return ("(bootloader) crc32 {0:x}, {1} bytes at 1c0000000, 0 ms`nOKAY [  0.000s]`n" -f $crc, $script:SystemLength)
    }
    return "OKAY [  0.000s]`n"
}

# 运行外部命令并限时；超时就杀掉，避免 fastboot 在没有设备时永远打印 "< waiting for any device >"。
function Invoke-Tool {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSec = 30
    )
    if ($Exe -eq $Fastboot -and $Arguments[0] -ne "devices") {
        $Arguments = @("-s", $script:FastbootSerial) + $Arguments
    }
    $argLine = ($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '
    if ($DryRun) {
        Write-Host "  [dry run] $(Split-Path -Leaf $Exe) $argLine" -ForegroundColor DarkGray
        return (Get-DryRunAnswer $Exe $Arguments)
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
    if (-not $proc.Start()) { throw "无法启动：$Exe" }
    # 异步读走两个流，避免 WaitForExit(ms) 时管道写满导致死锁。
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { $proc.Kill() } catch { }
        throw "命令超时 ($TimeoutSec s): $(Split-Path -Leaf $Exe) $($Arguments -join ' ')"
    }
    $text = "$($outTask.Result)$($errTask.Result)"
    if ($proc.ExitCode -ne 0) {
        throw "命令失败 (exit $($proc.ExitCode)): $(Split-Path -Leaf $Exe) $($Arguments -join ' '):`n$($text.Trim())"
    }
    return $text
}

# apps\ 里的 IPA：iOS 每次启动后，这台电脑在局域网里找到手机，把它们推过去装上（手机和电脑要在同一个网络里）。
# 只由电脑往外连手机，不需要防火墙放行。手机的数据都在内存里，重启后应用会消失，所以每次启动都重新装一遍。
# 手机那头：系统镜像里的 ipainstall -d（端口 48620），只认这次启动时放进内核命令行的口令 apps_token。
$AppsPort = 48620

function New-AppsPush {
    $dir = Join-Path $Root "apps"
    # 从小到大装：地图、工具这些小应用先装上，几百 MB 的游戏最后装（数据盘在内存里，满了也不会挤掉小应用）
    $ipas = @(Get-ChildItem -LiteralPath $dir -Filter "*.ipa" -File -ErrorAction SilentlyContinue | Sort-Object Length)
    if ($ipas.Count -eq 0) { return $null }
    # 本机在默认路由那块网卡上的 IPv4 地址和网段（手机连的应该就是这个网络）
    $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $addr = $null
    if ($route) {
        $addr = Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -First 1
    }
    if (-not $addr) { Write-Host "apps\ 里有 IPA，但找不到这台电脑的局域网地址，这次不装。" -ForegroundColor Yellow; return $null }
    # 要找的地址：本机所在的 /24（网段更大时也只找这一段，免得太慢）
    $octets = $addr.IPAddress.Split('.')
    $prefix = "$($octets[0]).$($octets[1]).$($octets[2])."
    $hosts = @(1..254 | ForEach-Object { "$prefix$_" } | Where-Object { $_ -ne $addr.IPAddress })
    $bytes = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $token = -join ($bytes | ForEach-Object { $_.ToString("x2") })
    Write-Host "apps\ 里的 $($ipas.Count) 个 IPA：$(($ipas | ForEach-Object Name) -join ', ')（iOS 启动后从 $($addr.IPAddress) 推到手机上）"
    return @{ Files = $ipas; Token = $token; Hosts = $hosts }
}

# 同时连每个地址的 48620 端口，回 "hakios-apps 1" 的就是手机
function Find-Phone($push) {
    $tries = foreach ($h in $push.Hosts) {
        $c = New-Object System.Net.Sockets.TcpClient
        @{ Host = $h; Client = $c; Task = $c.ConnectAsync($h, $AppsPort) }
    }
    try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($tries | ForEach-Object { $_.Task }), 1500) } catch { }
    $found = $null
    foreach ($t in $tries) {
        if (-not $found -and $t.Task.Status -eq 'RanToCompletion' -and $t.Client.Connected) {
            try {
                $t.Client.ReceiveTimeout = 3000
                $reader = New-Object IO.StreamReader($t.Client.GetStream(), [Text.Encoding]::UTF8, $false, 4096, $true)
                if ($reader.ReadLine() -eq "hakios-apps 1") { $found = @{ Host = $t.Host; Client = $t.Client; Reader = $reader }; continue }
            } catch { }
        }
        $t.Client.Close()
    }
    return $found
}

function Send-Line($stream, [string]$text) {
    $b = [Text.Encoding]::UTF8.GetBytes($text + "`n")
    $stream.Write($b, 0, $b.Length)
}

function Send-Apps($push, [int]$TimeoutSec = 600) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $phone = $null
    Write-Host "等手机启动、连上 Wi-Fi…"
    while (-not $phone -and (Get-Date) -lt $deadline) {
        $phone = Find-Phone $push
        if (-not $phone) { Start-Sleep -Seconds 10 }
    }
    if (-not $phone) {
        Write-Host "等了 $([int]($TimeoutSec / 60)) 分钟没在网络里找到手机（手机连上 Wi-Fi 了吗？和电脑在同一个网络吗？），apps\ 这次没装。" -ForegroundColor Yellow
        Write-Host "也可以在手机上用「IPA 安装」App 装。"
        return
    }
    Write-Host "找到手机：$($phone.Host)"
    $installed = 0
    try {
        $phone.Client.ReceiveTimeout = 300000
        $stream = $phone.Client.GetStream()
        Send-Line $stream "TOKEN $($push.Token)"
        if ($phone.Reader.ReadLine() -ne "OK") { throw "手机不认这次的口令" }
        foreach ($f in $push.Files) {
            Write-Host ("  {0}（{1:N1} MB）…" -f $f.Name, ($f.Length / 1MB))
            Send-Line $stream "FILE $($f.Length) $($f.Name)"
            $in = [IO.File]::OpenRead($f.FullName)
            try { $in.CopyTo($stream) } finally { $in.Dispose() }
            $stream.Flush()
            while (($line = $phone.Reader.ReadLine()) -ne $null) {
                if ($line -like "DONE *") { break }
                Write-Host "    $($line.TrimStart('|', ' '))" -ForegroundColor DarkGray
            }
            if ($line -eq "DONE 1") { $installed++; Write-Host "    装好了" -ForegroundColor Green }
            else { Write-Host "    没装上（见上面手机说的原因）" -ForegroundColor Yellow }
        }
        Send-Line $stream "END"
    } catch {
        Write-Host "和手机的连接出错：$($_.Exception.Message)" -ForegroundColor Yellow
    } finally { $phone.Client.Close() }
    Write-Host "apps\ 里 $($push.Files.Count) 个 IPA 装上了 $installed 个（在主屏幕最后一页）。" -ForegroundColor Green
}

# -Persist ----------------------------------------------------------------------------------------------------------
# boot\system.apfs.crc32（assemble.sh 写的）："<CRC-32，十六进制> <字节数>"；loader 的 oem verify 打印的是同一个 CRC-32（zlib 的）。
# 返回 CRC（uint32），文件没有、看不懂、或字节数和 system.apfs 对不上时返回 $null。
function Read-SystemCrc([string]$Path, [long]$Length) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $t = ([IO.File]::ReadAllText($Path)).Trim()
    if ($t -notmatch '^(?:crc32\s+)?([0-9a-fA-F]{1,8})(?:[,\s]+(\d+))?') { return $null }
    if ($Matches[2] -and [long]$Matches[2] -ne $Length) { return $null }
    return [Convert]::ToUInt32($Matches[1], 16)
}

# 手机上以 root 执行（su -c '...'；命令里不能有单引号）
function Invoke-Su([string]$Command, [int]$TimeoutSec = 30) {
    return (Invoke-Tool -Exe $Adb -Arguments ($devTag + @("shell", "su -c '$Command'")) -TimeoutSec $TimeoutSec).Trim()
}

# 在 Android 里确认 DSU 能用：root；gsi_tool status 是 installed + disabled（enabled 就先关掉，并说出来）；
# 两个镜像文件都还在（清过 /data 而 /metadata 还在时，记录会指向 Android 现在用着的块）。
# 返回 @{ Ok; Why; Data; DataBytes }：Data = 数据区 >= 12 GiB（再小 loader 不用它）
function Test-DsuForPersist {
    try { $id = Invoke-Su "id -u" } catch { $id = "" }
    if ($id -ne "0") { return @{ Ok = $false; Why = "Android 里没有 root（su）；Magisk 弹窗时请允许「Shell」" } }
    try { $status = Invoke-Su "gsi_tool status" 60 } catch { return @{ Ok = $false; Why = "gsi_tool status 出错（这个 Android 有 DSU 吗？运行「DSU状态.bat」看看）" } }
    $lines = @($status -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($lines -contains "running") { return @{ Ok = $false; Why = "Android 正运行着一个 DSU" } }
    if ($lines -notcontains "installed") { return @{ Ok = $false; Why = "手机上没有装好的 DSU（先运行「安装DSU.bat」）" } }
    if ($lines -contains "enabled") {
        Write-Host "DSU 被设成了「Android 下次开机时启动它」：先关掉（gsi_tool disable），不然 Android 下次开机会去启动它" -ForegroundColor Yellow
        try {
            $null = Invoke-Su "gsi_tool disable" 60
            $lines = @((Invoke-Su "gsi_tool status" 60) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        } catch { }
    }
    if ($lines -notcontains "disabled") { return @{ Ok = $false; Why = "gsi_tool status 不是 installed + disabled（$($lines -join ', ')）" } }
    try { $files = Invoke-Su 'find /data/gsi/dsu -name "*_gsi.img*" -type f -exec stat -c "%s %n" {} + 2>/dev/null; true' 60 } catch { $files = "" }
    $sizes = @{}
    foreach ($l in ($files -split "`r?`n")) {
        if ($l.Trim() -match '^(\d+)\s+\S*/(system_gsi|userdata_gsi)\.img(\.\d+)?$') { $sizes[$Matches[2]] = [long]$sizes[$Matches[2]] + [long]$Matches[1] }
    }
    if (-not $sizes["system_gsi"] -or -not $sizes["userdata_gsi"]) {
        return @{ Ok = $false; Why = "gsid 记着一个 DSU，可是 /data/gsi/dsu 里找不到 system_gsi / userdata_gsi 的镜像文件（清过 Android 的数据？）：运行「删除DSU.bat」再重装" }
    }
    if ($sizes["system_gsi"] -lt $SystemLength) { return @{ Ok = $false; Why = "DSU 里的系统镜像比这个包的 system.apfs 小：不是用这个包装的" } }
    return @{ Ok = $true; Why = ""; Data = ($sizes["userdata_gsi"] -ge 12GB); DataBytes = $sizes["userdata_gsi"] }
}

$Adb = Find-Tool "adb"
$Fastboot = Find-Tool "fastboot"

$ImagePath = Resolve-Input $Image
$PayloadPath = Resolve-Input $Payload
$SystemPath = Resolve-Input $SystemImage

Say "检查启动文件"
if (-not (Test-Path -LiteralPath $ImagePath)) { throw "缺少 loader 镜像：$ImagePath" }
if (-not (Test-Path -LiteralPath $PayloadPath)) { throw "缺少载荷：$PayloadPath" }
$UseSystem = $true
if ($UseSystem -and -not (Test-Path -LiteralPath $SystemPath)) {
    throw "缺少系统镜像，无法启动完整 iOS：$SystemPath"

}
if ($UseSystem) {
    Write-Host "镜像：$([IO.Path]::GetFileName($ImagePath)), $([IO.Path]::GetFileName($PayloadPath)), $([IO.Path]::GetFileName($SystemPath)) —— 无需下载任何固件"
} else {
    Write-Host "镜像：$([IO.Path]::GetFileName($ImagePath)), $([IO.Path]::GetFileName($PayloadPath)) —— 仅内核（不 stage 系统卷）"
}
$PersistWhy = ""
if ($Persist) {
    $SystemLength = (Get-Item -LiteralPath $SystemPath).Length
    $ExpectedCrc = Read-SystemCrc ($SystemPath + ".crc32") $SystemLength
    if ($null -eq $ExpectedCrc) {
        $PersistWhy = "缺少 boot\system.apfs.crc32（或者它不是这个 system.apfs 的；用新的 assemble 重新组装）：没法核对 DSU 里的系统镜像"
    } else {
        Write-Host ("保留数据：系统镜像从手机上的 DSU 读入，核对 CRC-32 {0:x8}" -f $ExpectedCrc)
    }
}

Say "检查手机连接"
$devicesOut = Invoke-Tool -Exe $Adb -Arguments @("devices") -TimeoutSec 30
Write-Host $devicesOut.Trim()
if (-not $Serial) {
    $serials = @($devicesOut -split "`r?`n" | Where-Object { $_ -match '\s+device\s*$' } | ForEach-Object { ($_ -split '\s+')[0] })
    # 电脑上的模拟器（emulator-*、127.0.0.1:*、localhost:*）一概不碰，连型号都不去问
    $serials = @($serials | Where-Object { $_ -notmatch '^(emulator-\d+|127\.0\.0\.1:\d+|localhost:\d+)$' })
    # 只要 alioth（模拟器等其他 adb 设备不算）
    $aliothSerials = @($serials | Where-Object {
        try { (Invoke-Tool -Exe $Adb -Arguments @("-s", $_, "shell", "getprop", "ro.product.device") -TimeoutSec 10).Trim() -match '^alioth(in)?$' } catch { $false }
    })
    if ($aliothSerials.Count -ne 1) {
        throw "期望恰好一台 alioth（K40 / POCO F3），实际 $($aliothSerials.Count) 台（全部 adb 设备：$($serials -join ', ')）；可用 -Serial 指定。"
    }
    $Serial = $aliothSerials[0]
}
Write-Host "serial: $Serial"
$devTag = @("-s", $Serial)
$AndroidReady = $false
for ($i = 0; $i -lt 90; $i++) {
    try { $bootState = (Invoke-Tool -Exe $Adb -Arguments ($devTag + @("shell", "getprop", "sys.boot_completed")) -TimeoutSec 10).Trim() } catch { $bootState = "" }
    if ($bootState -eq "1") { $AndroidReady = $true; break }
    Start-Sleep -Seconds 1
}
if (-not $AndroidReady) { throw "Android 尚未完成启动，请进入 Android 桌面后重新运行。" }

$device = (Invoke-Tool -Exe $Adb -Arguments ($devTag + @("shell", "getprop", "ro.product.device"))).Trim()
if ($device -notmatch '^alioth(in)?$') { throw "此启动包只支持 alioth，当前设备：$device" }
$UseDsu = $false
$DsuData = $false
if ($Persist) {
    Say "检查手机上的 DSU（保留数据）"
    if ($PersistWhy) {
        Write-Host "$PersistWhy；这次照常从内存启动，iOS 的数据不保存。" -ForegroundColor Yellow
    } else {
        $dsuCheck = Test-DsuForPersist
        if ($dsuCheck.Ok) {
            $UseDsu = $true
            $DsuData = $dsuCheck.Data
            if ($DsuData) {
                Write-Host ("DSU 已安装、已关闭（Android 不会去启动它），数据区 {0:N1} GiB" -f ($dsuCheck.DataBytes / 1GB))
            } else {
                Write-Host "DSU 已安装、已关闭；它的数据区小于 12 GiB（只装了系统镜像）：系统镜像从 DSU 读，iOS 的数据仍在内存里"
            }
        } else {
            Write-Host "$($dsuCheck.Why)；这次照常从内存启动，iOS 的数据不保存。" -ForegroundColor Yellow
        }
    }
}
if ((Invoke-Tool -Exe $Fastboot -Arguments @("devices")).Trim()) { throw "请断开其他 fastboot 设备后重新运行。" }
Say "进入临时启动模式"
try { Invoke-Tool -Exe $Adb -Arguments ($devTag + @("reboot", "bootloader")) -TimeoutSec 30 | Out-Null } catch { }
$fbDev = $false
for ($i = 0; $i -lt 30; $i++) {
    try { $text = Invoke-Tool -Exe $Fastboot -Arguments @("devices") -TimeoutSec 10 } catch { $text = "" }
    $connected = @($text -split "`r?`n" | Where-Object { $_ -match '\s+fastboot\s*$' } | ForEach-Object { ($_ -split '\s+')[0] })
    if ($connected.Count -gt 1) { throw "连接了多台 fastboot 设备。" }
    if ($connected.Count -eq 1) { $script:FastbootSerial = $connected[0]; $fbDev = $true; break }
    Start-Sleep -Seconds 1
}
if (-not $fbDev) { throw "$Serial 没有进入 bootloader（还停在 Android）；不继续等待。" }

Say "加载启动程序（仅内存启动）"
$null = Invoke-Tool -Exe $Fastboot -Arguments @("boot", $ImagePath) -TimeoutSec 60
# 这个 loader 的 USB 序列号就是手机自己的（旧版 loader 叫 "xnuloader"）；两个都认，只要它报 product: xnuloader。
$BootloaderSerial = $script:FastbootSerial
$loaderUp = $false
for ($i = 0; $i -lt 40 -and -not $loaderUp; $i++) {
    foreach ($candidate in @($BootloaderSerial, "xnuloader")) {
        $script:FastbootSerial = $candidate
        try { $text = Invoke-Tool -Exe $Fastboot -Arguments @("getvar", "product") -TimeoutSec 10 } catch { $text = "" }
        if ($text -match 'product:\s*xnuloader') { $loaderUp = $true; break }
    }
    if (-not $loaderUp) { Start-Sleep -Seconds 1 }
}
if (-not $loaderUp) { throw "loader 没有起来（现在还是 bootloader 吗？）" }
Write-Host "内存启动程序已就绪"

if ($UpdateDsu) {
    # （2026-12-06）新包的 system.apfs → 内存 → loader 写进 DSU 的 system_gsi（读回比对）→ 再从 DSU 读一遍核对 CRC-32 → 回 Android
    if (-not $UseDsu) { throw "手机上没有可以更新的 DSU（见上面的原因）：什么都没写。先「安装DSU.bat」。" }
    Say "把这个包的系统镜像写进手机上的 DSU（iOS 的数据区不动）"
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "ramdisk") -TimeoutSec 30
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("stage", $SystemPath) -TimeoutSec 1800
    Write-Host ("系统镜像已传进手机内存（{0:N1} s）" -f $sw.Elapsed.TotalSeconds)
    try {
        $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "dsu", "write") -TimeoutSec 900
    } catch {
        throw "写进 DSU 失败：$($_.Exception.Message)`n（loader 太旧时没有 oem dsu write；写到一半失败的话，DSU 里的系统镜像不完整：再运行一次「更新DSU.bat」。iOS 的数据区没有动。）"
    }
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "dsu", "load", ('{0:x}' -f $SystemLength)) -TimeoutSec 120
    $verify = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "verify") -TimeoutSec 300
    if ($verify -notmatch 'crc32\s+([0-9a-fA-F]{1,8}),\s*(\d+)\s+bytes' -or [Convert]::ToUInt32($Matches[1], 16) -ne $ExpectedCrc -or
        [long]$Matches[2] -ne $SystemLength) {
        throw "写完以后从 DSU 读回来核对不上（$($verify.Trim())）：再运行一次「更新DSU.bat」。"
    }
    Write-Host ("DSU 里的系统镜像已更新并核对过（CRC-32 {0:x8}，{1:N1} s）。手机回到 Android；以后用「启动-保留数据.bat」。" -f $ExpectedCrc, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    try { $null = Invoke-Tool -Exe $Fastboot -Arguments @("reboot") -TimeoutSec 30 } catch { }
    exit 0
}

if ($UseDsu) {
    # loader 从 DSU 的 system_gsi 读入 system.apfs 的长度（oem dsu load，十六进制），再 oem verify 算它的 CRC-32，
    # 和这个包的 system.apfs.crc32 比。哪一步不对都回到下面照常的内存启动（不带任何数据卷参数）。
    Say "从 DSU 读入系统镜像（不经过 USB）"
    try {
        $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "dsu") -TimeoutSec 60
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "dsu", "load", ('{0:x}' -f $SystemLength)) -TimeoutSec 120
        $verify = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "verify") -TimeoutSec 300
        $sw.Stop()
        if ($verify -notmatch 'crc32\s+([0-9a-fA-F]{1,8}),\s*(\d+)\s+bytes') { throw "oem verify 没给出 CRC-32：$($verify.Trim())" }
        $gotCrc = [Convert]::ToUInt32($Matches[1], 16)
        $gotLength = [long]$Matches[2]
        if ($gotLength -ne $SystemLength -or $gotCrc -ne $ExpectedCrc) {
            throw ("DSU 里的系统镜像和这个包的 boot\system.apfs 不一样（CRC-32 {0:x8}，应为 {1:x8}；{2} 字节，应为 {3}）。换过新版本的包？运行「更新DSU.bat」（iOS 的数据保留）" -f $gotCrc, $ExpectedCrc, $gotLength, $SystemLength)
        }
        Write-Host ("系统镜像从 DSU 读入并核对过（CRC-32 {0:x8}），{1:N1} s" -f $gotCrc, $sw.Elapsed.TotalSeconds)
    } catch {
        Write-Host "DSU 没用上：$($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "改为照常从内存启动（通过 USB 传系统镜像）；这次 iOS 的数据不保存，手机上 DSU 里的数据不受影响。" -ForegroundColor Yellow
        $UseDsu = $false
        $DsuData = $false
    }
}

if ($UseSystem -and -not $UseDsu) {
    Say "传输系统，请保持 USB 连接"
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "ramdisk") -TimeoutSec 30
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("stage", $SystemPath) -TimeoutSec 1800
    $sw.Stop()
    Write-Host ("system image staged in {0:N1} s" -f $sw.Elapsed.TotalSeconds)
} elseif (-not $UseSystem) {
    Say "no system image: the payload's ramdisk is the root"
    $null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "ramdisk", "none") -TimeoutSec 30
}

Say "传输内核"
$StagePayloadPath = $PayloadPath
if ($true) {
    # XNUP entries: name[16], uint32 length/reserved, data padded to 16 bytes.
# Rebuild only the command line; preserve the original payload for rollback.
function Update-XnuPayloadTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InputPath,
        [Parameter(Mandatory)][string]$OutputPath,
        [long]$Epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(),
        [string]$CamBack = "wide",
        [string]$AppsToken = "",
        [switch]$TouchExit,
        [switch]$NoBaseband,
        # -Persist: "strip" = the data volume's arguments taken out (a RAM boot); "data" = taken out, then
        # ufs=2 ufs_write=1 dsu_newfs=1 (the DSU's image read and checked); "none" = the line as it is (start.bat)
        [ValidateSet("none", "strip", "data")][string]$Volume = "none",
        [switch]$LogSaveOff
    )
    if ($Epoch -lt 1577836800 -or $Epoch -gt 4102444800) { throw "Clock is outside 2020-2100: $Epoch" }
    if ([IO.Path]::GetFullPath($InputPath) -eq [IO.Path]::GetFullPath($OutputPath)) {
        throw "The timed payload must have a separate output path"
    }
    $data = [IO.File]::ReadAllBytes($InputPath)
    if ($data.Length -lt 32 -or [Text.Encoding]::ASCII.GetString($data, 0, 4) -ne 'XNUP' -or
        [BitConverter]::ToUInt32($data, 4) -ne $data.Length - 8) { throw 'Invalid XNUP header' }
    $body = New-Object IO.MemoryStream
    $writer = New-Object IO.BinaryWriter($body)
    $offset = 8L
    $found = $false
    $ended = $false
    try {
        while ($offset + 24 -le $data.Length) {
            $name = [Text.Encoding]::ASCII.GetString($data, [int]$offset, 16).TrimEnd([char]0)
            $length = [long][BitConverter]::ToUInt32($data, [int]$offset + 16)
            $reserved = [BitConverter]::ToUInt32($data, [int]$offset + 20)
            if (-not $name) {
                if ($length -ne 0 -or $offset + 24 -ne $data.Length) { throw 'Invalid XNUP terminator' }
                $writer.Write((New-Object byte[] 24))
                $ended = $true
                break
            }
            $padded = $length + ((16 - $length % 16) % 16)
            if ($offset + 24 + $padded -gt $data.Length) { throw "Truncated XNUP entry: $name" }
            if ($name -eq 'cmdline') {
                if ($found -or $length -eq 0 -or $data[[int]($offset + 23 + $length)] -ne 0) {
                    throw 'Invalid or duplicate XNUP command line'
                }
                $found = $true
                $line = [Text.Encoding]::UTF8.GetString($data, [int]$offset + 24, [int]$length - 1)
                $line = ([regex]::Replace($line, '(?<!\S)(epoch|cam_back|apps_url|apps_token)=\S+', '')).Trim()
                if ($NoBaseband) {
                    # (drop the baseband driver's arguments: iOS boots without the modem, to isolate a boot fault)
                    $line = ([regex]::Replace($line, '(?<!\S)(dt_baseband|mdm_step|mdm_cc|mdm_msi|mdm_irq|mdm_pon_type|mdm_gen|mdm_idle|mdm_keep)=\S+', '')).Trim()
                }
                $line = "$line epoch=$Epoch".Trim()
                if ($CamBack -ne "wide") { $line = "$line cam_back=$CamBack" }
                if ($AppsToken) { $line = "$line apps_token=$AppsToken" }
                if ($TouchExit) {
                    $line = ([regex]::Replace($line, '(?<!\S)touch_exit=\S+', '')).Trim()
                    $line = "$line touch_exit=1"
                }
                if ($Volume -ne "none") {
                    # (never var_hfs_new=1 from here: the loader adds var_hfs_new=2 itself when it has just claimed a
                    # new, zeroed data area -- dsu_newfs=1 -- so a kept volume is never made again)
                    $line = ([regex]::Replace($line, '(?<!\S)(ufs|ufs_write|var_hfs\w*|dsu_newfs)=\S+', '') -replace '\s+', ' ').Trim()
                    if ($Volume -eq "data") { $line = "$line ufs=2 ufs_write=1 dsu_newfs=1" }
                }
                if ($LogSaveOff) {
                    $line = ([regex]::Replace($line, '(?<!\S)logsave=\S+', '') -replace '\s+', ' ').Trim()
                    $line = "$line logsave=0"
                }
                $newLine = $line
                $replacement = [Text.Encoding]::UTF8.GetBytes($line + [char]0)
                $writer.Write($data, [int]$offset, 16)
                $writer.Write([uint32]$replacement.Length)
                $writer.Write([uint32]$reserved)
                $writer.Write($replacement)
                $writer.Write((New-Object byte[] ((16 - $replacement.Length % 16) % 16)))
            } else {
                $writer.Write($data, [int]$offset, [int](24 + $padded))
            }
            $offset += 24 + $padded
        }
        if (-not $found -or -not $ended) { throw 'XNUP command line or terminator missing' }
        $output = New-Object IO.MemoryStream
        $header = New-Object IO.BinaryWriter($output)
        try {
            $header.Write([uint32]0x50554e58)
            $header.Write([uint32]$body.Length)
            $header.Write($body.ToArray())
            [IO.File]::WriteAllBytes($OutputPath, $output.ToArray())
        } finally { $header.Dispose(); $output.Dispose() }
    } finally { $writer.Dispose(); $body.Dispose() }
    return $newLine
}

    $StagePayloadPath = Join-Path $OutDir "$Tag.timed-payload.bin"
    $BootEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $AppsPush = New-AppsPush
    $AppsToken = if ($AppsPush) { $AppsPush.Token } else { "" }
    # -Persist：先去掉行里已有的数据卷参数；只有 DSU 的镜像读入并核对过、数据区也够大，才加 ufs=2 ufs_write=1 dsu_newfs=1
    $Volume = "none"
    if ($Persist) { $Volume = "strip" }
    if ($UseDsu -and $DsuData) { $Volume = "data" }
    $KernelLine = Update-XnuPayloadTime -InputPath $PayloadPath -OutputPath $StagePayloadPath -Epoch $BootEpoch -CamBack $Back -AppsToken $AppsToken -TouchExit:$TouchExit -NoBaseband:$NoBaseband -Volume $Volume -LogSaveOff:($Volume -eq "data" -and -not $KeepLogs)
    Write-Host "时间已与电脑同步"
    if ($Back -ne "wide") { Write-Host "相机 App 的后置摄像头：$(@{ ultra = '超广角（IMX355）'; macro = '微距（S5K5E9）' }[$Back])" }
    if ($Volume -eq "data") {
        Write-Host "保留数据：内核参数加上 ufs=2 ufs_write=1 dsu_newfs=1（/private/var 在 DSU 的数据区上；数据区是新的时 iOS 先在上面建一个空卷）"
        if ($KeepLogs) { Write-Host "-KeepLogs：控制台日志照常保存在数据区里（/private/var/log/hakios，未加密）" }
        else { Write-Host "logsave=0：控制台日志不写进数据区（要保留就加 -KeepLogs）" }
    }
    if ($DryRun) {
        Write-Host "  [dry run] 内核参数：$(($KernelLine -replace 'wifi_mac=\S+', 'wifi_mac=<this phone>') -replace 'apps_token=\S+', 'apps_token=<token>')" -ForegroundColor DarkGray
    }
}
$null = Invoke-Tool -Exe $Fastboot -Arguments @("stage", $StagePayloadPath) -TimeoutSec 300
if ($StagePayloadPath -ne $PayloadPath) { Remove-Item -LiteralPath $StagePayloadPath -Force }

Say "启动 iOS"
$null = Invoke-Tool -Exe $Fastboot -Arguments @("oem", "run") -TimeoutSec 30

Write-Host "启动命令已发送，请等待桌面出现。重启手机即可返回 Android。" -ForegroundColor Green
if ($Persist) {
    if ($Volume -eq "data") { Write-Host "这次 iOS 的数据保存在手机上 DSU 的数据区里（闪存上，未加密）。" -ForegroundColor Green }
    elseif ($UseDsu) { Write-Host "这次系统镜像来自 DSU；iOS 的数据在内存里，重启后不保留。" -ForegroundColor Yellow }
    else { Write-Host "这次是照常的内存启动：iOS 的数据重启后不保留。" -ForegroundColor Yellow }
}
if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Force }
if ($AppsPush -and $DryRun) { Write-Host "  [dry run] apps\ 的 $($AppsPush.Files.Count) 个 IPA 不推送" -ForegroundColor DarkGray }
elseif ($AppsPush) {
    Say "安装 apps\ 里的应用（窗口先别关）"
    Send-Apps $AppsPush
}

# 在 Redmi K40 / POCO F3（alioth）上运行 iOS 16

[English](README.md) · 中文

> **欢迎提 issue，也欢迎贡献修复。** 发现问题、有疑问，或者知道某处该怎么改，欢迎开
> [issue](https://github.com/xiongnemo/hakios-alioth/issues)。修复也可以直接放在 issue 里：文字描述、diff 或附上补丁文件都行。
> 我们会手动合入（改变手机行为的放在开机参数后面），并在提交说明、下面的[致谢](#致谢)和它所加开关的文档里写上你的名字。
> 本仓库关闭了 PR 功能，只是因为这个移植的开发方式，并不是不欢迎贡献：放在 issue 里的补丁会得到同样认真的对待。
> 和原装 K40 不一样的手机（换过的屏幕、其他非原装配件）只能尽力支持：我们这边没法测试，这类修复要靠你的日志和测试。
> 仓库作者现实生活十分忙碌，大概两天左右看一次 issue，回复周期约 48 小时。

在 Redmi K40 / POCO F3（`alioth`，骁龙 870）上运行原版 iOS 16.5（20F66）用户空间，底层是开源的 XNU 内核，
配上我们自己的引导程序和驱动。这是 [HakiOS](https://github.com/oosexgang/hakios-os) 在这台手机上的移植，
以同一 SoC 家族的小米 10 移植（[hackios-xnu-kernel-umi](https://github.com/JopangJovan/hackios-xnu-kernel-umi)）为基础。
HakiOS 自己的 README（整个项目和它支持的其他手机）在 [README.hakios.zh.md](README.hakios.zh.md)；这台手机的代码在
[devices/redmi-k40/](devices/redmi-k40/)。

**不刷写任何东西。** 引导程序通过 `fastboot boot` 进入内存，iOS 在内存里运行一个会话，重启后手机回到它自己的
Android，数据原封不动。系统镜像也可以放在手机自己的存储里，做成 Android 的 DSU 镜像：一个由 Android 自己管理的
文件，不用重新分区（见「能用的」里的「安装」）。但启动 iOS 仍然需要电脑（tethered 启动）。iOS 把这台手机当作
iPhone X（`iPhone10,3`）。

## 截图

用手机的侧边键 + 音量上截取。网络名称和手机自己的地址已打码。

### 游戏

OpenGL ES 1/2/3 游戏在自己的进程里用 Adreno 650 渲染，每个进程有独立的 GPU 地址空间。

<p>
  <img src="docs/alioth/screenshots/games/minecraft-title.png" width="420" alt="Minecraft PE 1.2.10：标题画面">
  <img src="docs/alioth/screenshots/games/minecraft-world-1.png" width="420" alt="Minecraft：在世界里">
  <img src="docs/alioth/screenshots/games/minecraft-world-2.png" width="420" alt="Minecraft：在世界里">
</p>

Minecraft PE 1.2.10：标题画面，以及在世界里走动，60 帧。

<p>
  <img src="docs/alioth/screenshots/games/terraria-title.png" width="420" alt="Terraria 1.2：标题画面">
  <img src="docs/alioth/screenshots/games/terraria-world-1.png" width="420" alt="Terraria：在世界里">
  <img src="docs/alioth/screenshots/games/terraria-world-2.png" width="420" alt="Terraria：在世界里">
</p>

Terraria 1.2：标题画面，以及在世界里，60 帧。

<p>
  <img src="docs/alioth/screenshots/games/sims3-title.png" width="420" alt="模拟人生 3 梦想大道：标题画面">
  <img src="docs/alioth/screenshots/games/sims3-create-a-sim.png" width="420" alt="模拟人生 3 梦想大道：创建人物">
  <img src="docs/alioth/screenshots/games/sims3-house.png" width="420" alt="模拟人生 3 梦想大道：在家里">
  <img src="docs/alioth/screenshots/games/sims3-house-2.png" width="420" alt="模拟人生 3 梦想大道：在家里">
  <img src="docs/alioth/screenshots/games/sims3-town.png" width="420" alt="模拟人生 3 梦想大道：小镇">
</p>

The Sims 3 Ambitions（模拟人生 3 梦想大道，OpenGL ES 1，PVRTC 纹理由处理器解码）：标题画面、创建人物、
在家里、小镇，62 帧。

### 图形

<p>
  <img src="docs/alioth/screenshots/graphics/gpu-check-summary.png" width="260" alt="GPU Check：总结">
  <img src="docs/alioth/screenshots/graphics/gpu-check-scenekit.png" width="260" alt="GPU Check：SceneKit 和 SpriteKit">
</p>

[GPU Check](https://github.com/xiongnemo/ios-gpu-check) 逐项测试游戏可能用到的每一种图形能力：83 项通过 81 项，
剩下两项需要 Metal，截图时这个移植还没有（现在的 Metal 情况见“能用的”）。

### 系统与设置

<p>
  <img src="docs/alioth/screenshots/system/settings.png" width="260" alt="设置">
  <img src="docs/alioth/screenshots/system/about.png" width="260" alt="关于本机">
  <img src="docs/alioth/screenshots/system/battery.png" width="260" alt="电池">
  <img src="docs/alioth/screenshots/system/display.png" width="260" alt="显示与亮度">
  <img src="docs/alioth/screenshots/system/wifi.png" width="260" alt="Wi-Fi">
  <img src="docs/alioth/screenshots/system/bluetooth-pairing.png" width="260" alt="蓝牙配对">
  <img src="docs/alioth/screenshots/system/bluetooth-connected.png" width="260" alt="蓝牙已连接">
</p>

设置；关于本机（iOS 16.5，iPhone X）；电池（来自手机的电量计）；显示与亮度；Wi-Fi；
和另一台手机蓝牙配对，然后连接成功。

### 蓝牙键盘和鼠标

<p>
  <img src="docs/alioth/screenshots/system/bluetooth-keyboard-notes.png" width="260" alt="备忘录：用蓝牙键盘打字，画面上有鼠标指针">
  <img src="docs/alioth/screenshots/system/bluetooth-keyboard-mouse.png" width="260" alt="蓝牙：键盘和鼠标都已连接">
</p>

在设置里配对的一个蓝牙 LE 键盘和一只罗技 MX Master 2S：在备忘录里打字，鼠标的指针（白圈，和 iPhone 一样是
辅助触控的指针）。两个都能显示电量。2026-11-30 起内置（那以后构建的镜像都有；见[开机参数](docs/alioth/boot-args.zh.md#蓝牙键盘和鼠标)）。

<p>
  <img src="docs/alioth/screenshots/system/usb-disk-filza.png" width="260" alt="Filza：USB 固态硬盘的 FAT32 分区，22 项，可用 28.8 GB">
  <img src="docs/alioth/screenshots/system/usb-disk-files-location.png" width="260" alt="「文件」› 浏览：USB 固态硬盘的 FAT32 分区 OPENCORE，带外置硬盘图标出现在「位置」下面">
</p>

USB 主机模式（OTG）下的大容量存储：一块装在 USB 硬盘盒里的 128 GB SSD，经 USB-C OTG 转接头接上，FAT32 分区只读
挂载（`usbmsc=1`），在 Filza（一个文件管理器，装自它自己的软件源）里浏览（2026-12-03；NTFS 分区也一样）。在「文件」
App 里，这块盘已经能像 iPhone 上那样，作为单独的一项出现在「位置」下面（2026-12-04，右图；要开 `usb_live=1`，目前还要手动挂上），
但点进去还列不出里面的内容（见「还不能用的」）。有一个文件名已打码。

### 蜂窝网络（社区移植，进行中）

<p>
  <img src="docs/alioth/screenshots/community/baseband-cellular.png" width="260" alt="设置 › 蜂窝网络：蜂窝数据已打开，运营商 Vivo，状态栏显示 4G">
  <img src="docs/alioth/screenshots/community/baseband-about.png" width="260" alt="关于本机：运营商 VIVO 54.1，调制解调器固件 SDX55_RMTEFS_PACK">
</p>

经 K40 外置的 SDX55 调制解调器上网：插 SIM 卡、4G、蜂窝数据。这是一位社区开发者在他自己的 K40 上，用基于
kit-v1.7.2 做的移植跑出来的（移植和截图都来自 `Otávio Henrique` ([@otaviomoraiis](https://t.me/otaviomoraiis) on Telegram)，2026-12-03）。2026-12-05 已经合并进本仓库，默认关闭。我们的手机没有 SIM 卡，
第一次运行时基带正常启动，iOS 的 CommCenter 接上了它；第一次打开数据通道时基带出过一次错，重启基带后恢复。插 SIM 卡的
通话、短信和蜂窝数据在我们这边还没测。关于本机里的设备标识已涂黑。

### NFC：读卡

<p>
  <img src="docs/alioth/screenshots/nfc/bank.png" width="200" alt="NFC Reader：一张有两个支付应用（eftpos 和 Visa Debit）的银行卡，卡号打码">
  <img src="docs/alioth/screenshots/nfc/unionpay.png" width="200" alt="NFC Reader：一张银联卡和卡里保存的交易记录，已打码">
  <img src="docs/alioth/screenshots/nfc/amex.png" width="200" alt="NFC Reader：一张中国发行的美国运通卡，两个应用，已打码">
  <img src="docs/alioth/screenshots/nfc/jcb.png" width="200" alt="NFC Reader：一张 JCB 信用卡，已打码">
  <img src="docs/alioth/screenshots/nfc/mastercard.png" width="200" alt="NFC Reader：一张有两个应用的万事达卡，已打码">
  <img src="docs/alioth/screenshots/nfc/t-union.png" width="200" alt="NFC Reader：一张交通联合卡，余额和乘车记录">
  <img src="docs/alioth/screenshots/nfc/icoca.png" width="200" alt="NFC Reader：一张 ICOCA，余额和带金额的乘车记录">
  <img src="docs/alioth/screenshots/nfc/opal.png" width="200" alt="NFC Reader：一张 Opal 卡，余额和最后一次刷卡">
  <img src="docs/alioth/screenshots/nfc/myki.png" width="200" alt="NFC Reader：一张 Myki 卡，只有卡号">
</p>

[NFC Reader](https://github.com/xiongnemo/ios-nfc-reader) 在手机上读真卡（2026-12-05）：一张银行卡（它的两个支付应用都读到了）、一张银联卡（连同卡里保存的交易记录）、美国运通、JCB 和万事达卡、一张交通联合卡、一张 ICOCA、
一张 Opal 和一张 Myki。手机的 NFC 芯片是 NXP SN100，由这个移植自己的 NCI 驱动带起来（`/dev/hakios-nfc`，默认开启）；App 只读卡片对
任何读卡器都公开的内容。卡号、卡片 ID、车站、终端号和日期已打码。

别的 App 也能读卡：通过苹果的 Core NFC（`NFCTagReaderSession`：ISO 7816 和 FeliCa 卡）。移植里有自己的 nfcd
替身，默认开启（`corenfc=0` 关闭）。NDEF 会话、ISO 15693 卡和读卡弹窗还没有。

### 辅助功能

<p>
  <img src="docs/alioth/screenshots/accessibility/assistivetouch.png" width="260" alt="辅助触控菜单">
  <img src="docs/alioth/screenshots/accessibility/control-center.png" width="260" alt="控制中心和辅助触控按钮">
  <img src="docs/alioth/screenshots/accessibility/color-filters.png" width="260" alt="色彩滤镜：灰度">
  <img src="docs/alioth/screenshots/accessibility/classic-invert.png" width="260" alt="经典反转已打开">
  <img src="docs/alioth/screenshots/accessibility/night-shift.png" width="260" alt="夜览">
  <img src="docs/alioth/screenshots/accessibility/auto-brightness.png" width="260" alt="自动亮度">
</p>

辅助触控和它的菜单；控制中心和辅助触控按钮；色彩滤镜；经典反转；夜览；自动亮度。反转颜色、色彩滤镜和夜览由显示引擎的
颜色校正实现，和真 iPhone 一样，所以截图里看不到它们的颜色效果，屏幕上能看到。

「轻点唤醒」（设置 › 辅助功能 › 触控）和 iPhone 上一样能用，这里默认关闭：iOS 在这台手机上还用不上距离传感器，放在口袋里
碰一下也会亮，所以开关打开以前只用侧边按钮唤醒。iOS 也知道这台手机没有 Home 键：辅助功能里显示的是「侧边按钮」页，和
iPhone X 一样。

### 传感器

<p>
  <img src="docs/alioth/screenshots/sensors/sensor-check-light.png" width="260" alt="光线和距离">
  <img src="docs/alioth/screenshots/sensors/sensor-check-motion.png" width="260" alt="运动传感器">
  <img src="docs/alioth/screenshots/sensors/sensor-check-power.png" width="260" alt="电池、温度状态、麦克风、摄像头">
  <img src="docs/alioth/screenshots/sensors/sensor-check-display.png" width="260" alt="方向、音量键、屏幕">
  <img src="docs/alioth/screenshots/sensors/sensor-check-touch.png" width="260" alt="触摸和触感反馈">
</p>

[Sensor Check](https://github.com/xiongnemo/ios-sensor-check) 实时列出 App 能用到的每一个传感器和硬件输入：
环境光、加速度计、陀螺仪、姿态、电池、温度状态、麦克风、摄像头、121 帧的屏幕、触摸和触感反馈。

### 别处来的 App：Telegram 客户端

<p>
  <img src="docs/alioth/screenshots/apps/nagram-chat-1.png" width="260" alt="Nagram（Telegram 客户端）：一个群聊">
  <img src="docs/alioth/screenshots/apps/nagram-chat-2.png" width="260" alt="Nagram：同一个群聊">
</p>

[Nagram](https://github.com/NextAlone/Nagram-iOS) 是开源的 Telegram 客户端，这里装的是它 GitHub 上没签名的发布包：
安装器装的时候会给它做 ad hoc 签名，带上这类 App 需要的权限（App Group、iCloud、钥匙串），所以它能打开共享数据、
登录、聊天。其他人的名字和头像已打码。

### GPS

<p>
  <img src="docs/alioth/screenshots/gps/system-check-gps.png" width="260" alt="System Check：GPS 卫星、信号强度和定位">
</p>

[System Check](https://github.com/xiongnemo/ios-system-check) 的 GPS 页：调制解调器的接收机看到的卫星（GPS、北斗、
GLONASS、Galileo、QZSS）和各自的信号强度、它的定位结果，以及 iOS 定位服务交给 App 的同一个定位。具体位置已隐去。

## 能用的

每一项都在手机上验证过。

| 方面 | |
|---|---|
| 显示 | 120 Hz（面板 TE 每 8.2 ms 一次）；亮度；深色模式；自动旋转 |
| 辅助功能 | 辅助触控（悬浮按钮、菜单、从菜单打开控制中心）；粗体文本；智能反转和经典反转；色彩滤镜（灰度、色盲滤镜、色调）；夜览；根据环境光的自动亮度。颜色效果由显示引擎的颜色校正实现，和真 iPhone 一样 |
| 图形 | 系统合成和 App 都通过 Mesa（freedreno）在 Adreno 650 上渲染：OpenGL ES 1、2、3，GLKit、SceneKit、SpriteKit、Core Image；PVRTC 纹理由处理器解码；每个进程独立的 GPU 地址空间；GPU 卡死约 2 秒后自动复位 |
| Metal | 自己装的 App 可以用 Metal（这个移植自己的驱动，跑在 Adreno 650 上）：Map 用 Metal 约 60 帧，SceneKit、SpriteKit、Core Image、Flutter 都能走 Metal；System Check 的 98 项 Metal 测试通过 95 项（唯一失败的那项是系统里没有登记 Metal 驱动插件，这里有意这样做） |
| 基带和 GPS | 外置的骁龙 X55 基带开机由内核通过 PCIe 启动（MHI、Sahara、QRTR、QMI）。GPS、北斗、GLONASS、Galileo、QZSS 定位交给 iOS 的定位服务，所有 App 都能用；辅助定位（网络时间、XTRA 星历、Wi-Fi 粗定位）下第一次定位 41–63 秒。「关于本机」显示 IMEI，设置里有「蜂窝网络」。蜂窝网络的代码（社区移植，见上）已合并，默认关闭；我们的手机没有 SIM 卡 |
| 输入 | 多点触摸、电源键和音量键、振动；和 iPhone 一样的「轻点唤醒」（这里默认关闭）。换过的（非原装）屏幕只能尽力支持：带 FocalTech 触摸芯片的一种加 [`touch_crc0=1`](docs/alioth/boot-args.zh.md) 能用 |
| 声音 | 扬声器（CS35L41）、麦克风（语音备忘录能录音） |
| Wi-Fi | 自动连接构建时写入的网络，优先 5 GHz；也可以在「设置 → Wi-Fi」里选网络、输入密码、切换（[SunStarJ](https://github.com/SunStarJ) 做的），打包时也可以不写入任何网络（`wifi_file=0`） |
| 蓝牙 | 可被发现、搜索、配对，蓝牙音频可输出到音箱和耳机；蓝牙 LE 键盘和鼠标（配对、打字、指针、电量） |
| 相机 | 相机 App 预览和拍照：主摄（IMX582，自动对焦）和前置（S5K3T2）；也可以在启动时改用超广角（IMX355）或微距（S5K5E9）当后置 |
| 手电筒 | 从控制中心打开 |
| 电源 | 电量显示和充电；处理器和 GPU 按负载调频；熄屏时面板睡眠 |
| 传感器 | 通过传感器 DSP 提供环境光、加速度计、陀螺仪、姿态、指南针（有定位时为真北） |
| 定位 | 基带的 GPS（见上），以及通过苹果定位服务的 Wi-Fi 定位 |
| NFC | 读卡：手机的 NXP SN100，由这个移植自己的 NCI 驱动带起来（`nfc=2`，2026-12-05 起默认开启），配合 [NFC Reader](https://github.com/xiongnemo/ios-nfc-reader) 这个 App：银行卡（EMV，卡上的每个支付应用）、交通联合、日本交通 IC 卡（Suica、ICOCA、PASMO 等，带站名）、Opal，以及 Myki 的卡号；每一类都用真卡读过（截图见上）。只读：不能模拟卡、不能支付（没有 Apple Pay）、不能写标签。别的 App 可以通过苹果的 Core NFC 读卡（`NFCTagReaderSession`：ISO 7816 和 FeliCa 卡），由这个移植自己的 nfcd 替身提供（默认开启，`corenfc=0` 关闭） |
| USB | 电脑把手机识别为 iPhone：配对（「信任此电脑」，每次启动都会再问）、通过 AFC 传文件。USB 主机模式（OTG）：通过转接器或 Hub 接有线键盘和鼠标，iOS 运行中可以插拔：能打字、有指针、大写锁定灯、音量键；手机自己在主机和设备之间切换（`usb=3`）。USB 硬盘（`usbmsc=1`，只读）：插上就挂载 FAT32、NTFS、exFAT、HFS+ 和 APFS 分区——2026-12-03 读了一块接在 Hub 后面的 128 GB SSD 上的 FAT32 和 NTFS；用 Filza 这类文件管理器能浏览（截图见上）；在「文件」里，盘出现在「我的 iPhone」里（能看到文件夹），开了 `usb_live=1` 并手动挂上后还会作为单独的位置出现，但两处都还列不出盘里的内容（见「还不能用的」） |
| 安装 | 系统镜像放在手机自己的存储里，做成 Android 的 DSU 镜像：在 Android 里安装（`gsi_tool`，需要 root），在存储上不加密，不用重新分区，Android 的东西一样都不动，`gsi_tool wipe` 就能删掉；引导程序 2.3 秒读进来，不用再从电脑传 2.3 GB。启动仍然是 tethered 的：引导程序本身还是要从电脑 `fastboot boot` 进去。目前在开发用的手机上用开发工具完成，kit 的 `start.bat` 还没用上 |
| App | 未签名、已解密的 IPA 可以在启动时由电脑安装，或用手机上的安装器安装；App 的数据（比如登录状态）可以存到电脑上，下次启动装好它以后放回去 |
| 终端 | [Term](https://github.com/xiongnemo/ios-terminal)（我们自己的，仿 Termux）或 NewTerm，加上 `/var/jb` 里的 bash 和 Procursus 软件包：`apt update`、`apt install`、常用命令行工具。有 HFS+ 数据卷时，前缀和 apt 装的东西重启以后都在。用 `JB_ROOT=1` 构建的镜像（2026-12-03 第一次跑） |
| 数据存在手机上 | 装了 DSU 以后，iOS 的数据卷（`/private/var`）可以不用内存盘，而是手机自己存储上的 HFS+ 卷：约 48 GiB（「设置」里显示 52 GB），带日志，写进去就留着：照片、App 和它们的数据重启以后都在，不用另外保存。默认关闭（`var_hfs=`，见[开机参数](docs/alioth/boot-args.zh.md)）；2026-12-02 第一次跑通，kit 还没用上 |

<p align="center">
  <img src="docs/alioth/screenshots/system/about-data-volume.png" width="420" alt="设置 → 关于本机：容量 52 GB，可用 50.37 GB，照片 1 —— 重启以后的 HFS+ 数据卷">
</p>

为这个移植写的 App：[System Check](https://github.com/xiongnemo/ios-system-check)（原来的 GPU Check、Sensor Check、
Motion Test 合成一个，加上 Metal 和 GPS 页）、[Map](https://github.com/xiongnemo/ios-map)（OpenStreetMap 地图）、
[Term](https://github.com/xiongnemo/ios-terminal)（仿 Termux 的终端：额外按键、多会话、软件包管理器的 bash）和
[NFC Reader](https://github.com/xiongnemo/ios-nfc-reader)（读银行卡和交通卡）。
IPA 在各个仓库的 Releases 页面。

## 还不能用的

- 系统自己的程序（桌面、合成）画图用的是 OpenGL ES，不是 Metal；苹果地图和测距仪不在系统镜像里。
- **iOS 的数据默认存在存储上**：HFS+ 数据卷（「能用的」里的「数据存在手机上」）需要先装 DSU，现在还要手动打开（`var_hfs=`）；不开的话数据卷是内存盘，每次开机都是空的。kit 里还没有。
- **不用电脑启动**（untethered）：还不行。引导程序得从手机自己的 boot 分区启动，空着能用的只有另一个 A/B 槽位的，
  但这台手机切换槽位时启动固件也会一起换到另一个槽位，而那个槽位的固件在这台手机上没有装。
- 「文件」里看 USB 硬盘：盘已经能作为单独的位置出现（2026-12-04，`usb_live=1`，目前要手动挂上），「我的 iPhone」里也能看到它的文件夹，但列不出盘里的内容：「文件」的扩展读盘时，硬盘会从 USB 上掉下来，这是现在的主要障碍；插上就自动挂上也还没做。Filza 能正常浏览。写盘（`usbmsc_write=1`）还没试。以前开机留下的位置，盘不在了的话下次开机会删掉。
- 我们手机上插 SIM 卡的蜂窝网络（通话、短信、移动数据）：代码已经合并（见上），但没有 SIM 卡可试。读卡以外的 NFC：模拟卡、Apple Pay、Core NFC 里的 NDEF 和 ISO 15693。指纹、距离传感器。
- 功耗：熄屏后面板睡眠、GPU 断电，但显示引擎还没有断电，处理器核心也还没有深度空闲：熄屏耗电约 450 mA（2026-12-05），
  满电约 10 小时。

各部分怎么实现、测到了什么、接下来做什么：[docs/alioth/status.zh.md](docs/alioth/status.zh.md)。

## 开发用的这台手机

这个移植是在一台手机上开发和测试的，其中有些部分还是按这台手机写死的，而不是从你的手机读出来的：

| | |
|---|---|
| 型号 | Redmi K40，`M2012K11AC`（国行），`hwc=CN`，SKU `nfc` |
| 内存、存储 | 12 GB RAM，256 GB UFS |
| 上面的 Android | PixelOS 17.0（Android 17，2026-11-12 的版本） |
| 基带固件 | `2.5.c1-gl-21664.3-0307_0159_075a1c585d`（Android 里显示的基带版本） |
| `reserved-memory` | 与 [`prebuilt/device-tree.dtb`](devices/redmi-k40/prebuilt/device-tree.dtb) 相同：`removed_region@80b00000`（长 0x5300000），其后有 `pil_gpu_region@8681a000`、`pil_slpi_region@88c00000`、`pil_adsp_region@8bb00000` 等 |

目前按这台手机写死的地方：

- 启动阶段交给内核的设备树是这台手机的（`devices/redmi-k40/prebuilt/device-tree.dtb`），不是你那台的。
- 有三个驱动把固件放到从这台手机的 `reserved-memory` 取来的地址上：GPU 的 zap shader（`pil_gpu_region`，`0x8681a000`）、
  传感器 DSP（`pil_slpi_region`，`0x88c00000`）和音频 DSP（`pil_adsp_region`，`0x8bb00000`）。固件可能会挪动这些区：在一台
  8 GB、HyperOS 1.0 国际版固件的 K40 上，从 `pil_camera_region` 往上的每个区都高了 `0x5c00000`，GPU 在启动时卡住，直到给了它
  正确的地址（[#1](https://github.com/xiongnemo/hakios-alioth/issues/1)）。改成从你自己的手机读取已在计划中。

比较你那台的办法，在 Android 下：`adb shell ls /proc/device-tree/reserved-memory/` 会列出各个区和它们的地址（不需要 root）；
有 root 的话，`adb shell su -c 'cat /sys/firmware/fdt' > fdt.bin` 可以拿到整棵树（`dtc -I dtb -O dts fdt.bin`）。

**如果你在自己的手机上试了、出了问题，请[开一个 issue](https://github.com/xiongnemo/hakios-alioth/issues)。** 写明是哪台手机
（型号、内存、国行/国际版、Android 和固件版本）、发生了什么，并附上你的 `reserved-memory` 列表。请不要带上任何个人信息：序列号、
IMEI、Wi-Fi 名称和密码、蓝牙和 MAC 地址。

## 怎样得到能启动的包

> 套件在 [Releases](https://github.com/xiongnemo/hakios-alioth/releases) 页面（`alioth-kit-<版本>.zip`），由 [kit 工作流](.github/workflows/kit.yml) 在打上 `kit-v<版本>` 标签时构建。

能启动的包由两半组成，其中只有一半可以公开发布。

**GitHub Actions 构建的部分**（只用这个仓库的源码构建，以 `alioth-kit-<版本>.zip` 发布在 Releases 页面）：

| 文件夹 | 内容 |
|---|---|
| `kernel/` | 带这台手机驱动的 XNU 内核 |
| `userland/` | 我们为 iOS 写的程序和库（基于 Mesa 的 OpenGL ES、USB 守护进程、IPA 安装器等）、Mesa 的 OSMesa 库，以及为这个移植写的 App |
| `boot/` | 这台手机的 UEFI 阶段（Project Silicium）和启动垫片 |
| `assemble/` | 在你电脑上生成另一半的脚本，以及 `start.bat` |

**在你电脑上生成的部分**，因为不能再分发：系统镜像（苹果的 iOS 文件）、手机固件（厂商的）、引导程序里的 iPhone 身份信息
（取自苹果的设备树），以及你的 Wi-Fi 密码。

你需要：已解锁 Bootloader、打开了 USB 调试、Android 里有 root（Magisk 之类：DSP 固件、蓝牙固件和传感器校准数据只有 root 能读；不会往手机写任何东西）的 Redmi K40 / POCO F3；一台装有 WSL 的 Windows 10 或 11 电脑，或者 Linux；
约 15 GB 可用磁盘空间；能上网。你的手机可能和开发用的这台不一样：见上面的[开发用的这台手机](#开发用的这台手机)。

1. 从 Releases 页面下载套件并解压。
2. 手机开机进 Android 并连上电脑，运行 `assemble.bat`（Linux 上运行 `assemble/assemble.sh`）。它会：
   - 从苹果的公开服务器下载 iPhone X（`iPhone10,3`）的 iOS 16.5 IPSW，并用它构建系统镜像，不解密、不绕过任何东西；
   - 从手机自己的 Android 里提取驱动需要的固件（GPU、音频、Wi-Fi、蓝牙、传感器、相机）；
   - 询问 iOS 要连接的 Wi-Fi 网络；
   - 从 IPSW 生成引导程序的身份信息，并构建启动镜像；
   - 生成包文件夹 `ios-alioth-k40/`。
3. 手机在 Android 下，运行这个文件夹里的 `start.bat`。不刷写任何东西，重启就回到 Android。

生成的包请只留给自己用：里面有苹果的文件、厂商的固件和你的 Wi-Fi 密码。

## 这个仓库里没有的

除了上面的截图，没有任何 iOS 文件：系统镜像用你自己的 iOS 16.5 IPSW 构建。也没有厂商固件（从你自己的手机上提取），
没有密钥、证书或激活相关的东西。登录 Apple 账号不可能，也不是目标。

## 致谢

[HakiOS](https://github.com/oosexgang/hakios-os)（本项目所基于的内核、引导程序和用户空间）、
[hackios-xnu-kernel-umi](https://github.com/JopangJovan/hackios-xnu-kernel-umi)（小米 10 移植）、
[Project Silicium](https://github.com/Project-Silicium/Mu-Silicium)（UEFI 阶段）、[ios-alioth](https://github.com/MrMoxing/ios-alioth)（这台手机的第一个启动包，本项目从它起步）、
FFT-infra 的 QcomXnuUsbDebug（USB 设备驱动）和 [Mesa](https://mesa3d.org/)（freedreno）。

这台手机上的蜂窝网络：`Otávio Henrique` ([@otaviomoraiis](https://t.me/otaviomoraiis) on Telegram)。他基于 kit-v1.7.2 做的 SDX55 移植（源自小米 10 /
小米 10S 的蜂窝桥接）已经合并进本仓库（2026-12-05，默认关闭），上面的截图也来自他。

换过屏、带 FocalTech 触摸芯片的手机上的触摸：[@areltiyan](https://github.com/areltiyan)。他发现这块芯片的报告在 CRC 的位置是 00 00，并写了修复
（`touch_crc0`，[issue #4](https://github.com/xiongnemo/hakios-alioth/issues/4)）。

在「设置」里选择和切换 Wi-Fi 网络：[SunStarJ](https://github.com/SunStarJ)。

推动了这个移植的报告：[@Potato4096](https://github.com/Potato4096)（[issue #1](https://github.com/xiongnemo/hakios-alioth/issues/1)：USB 主机模式，起因是一台触摸屏坏了的手机）、[@Sucharek233](https://github.com/Sucharek233)（[issue #2](https://github.com/xiongnemo/hakios-alioth/issues/2)：一个基带能用的主线 Linux 移植，蜂窝网络的线索）、[@jiesenx](https://github.com/jiesenx)（[issue #3](https://github.com/xiongnemo/hakios-alioth/issues/3)：第一块换过的 FocalTech 屏，靠他的日志让触摸能用了）。

# 技术状况

[English](status.md) · 中文

Redmi K40 / POCO F3（`alioth`，骁龙 870 / SM8250）移植在 2026 年 12 月的状况。这里每一项「能用」都在手机上验证过，
数字都是在手机上测的。
11 月新加的开机参数列在 [boot-args.zh.md](boot-args.zh.md) 里：11 月 26 日起代码自己的默认值、振动的默认值、11 月 29 日起写进日常参数（`devices/redmi-k40/boot.args`）的，以及不写就不开的。

## 启动过程

1. 在 Android 下 `adb reboot bootloader`，然后用 `fastboot boot` 启动一个镜像：里面是启动垫片、这台手机的 UEFI 阶段、
   我们的引导程序和手机的设备树。原厂 bootloader 从内存运行它，不写入任何东西。
2. 引导程序通过 USB 提供 fastboot（它自己的 DWC3 驱动，约 40 MB/s）：先把系统镜像收进内存——经 USB 传（`fastboot stage`，
   2.3 GB 约 56 秒），或者从手机自己的存储读（装成 Android DSU 镜像时，`oem dsu load`，2.3 秒）——再收载荷：内核、根盘和启动参数。
3. XNU（`xnu-8796.121.2`，加上 HakiOS 补丁和这台手机的驱动）在 7 个核心上启动（`bootcpu=7 cpus=7`）。第 8 个核心留给
   引导程序，开发时它保持 USB 连接：内核日志、截屏、结束运行都靠它。发布版里 USB 控制器交给 iOS。
4. 根盘里是我们的程序、launchd 任务和手机的固件。系统镜像是从 IPSW 构建的原版 iOS 16.5（20F66，iPhone X）文件系统，
   只读挂载。数据卷是内存盘（装了 DSU 并加 `var_hfs=` 时是存储上的 HFS+ 卷）。
5. 一次运行结束时，内核交还硬件并回到引导程序；重启就回到 Android。

一键发布包用电脑上的脚本完成这些步骤；开发时一步一步来。

## 内核驱动

| 部分 | 怎么实现 | 状态 |
|---|---|---|
| 显示 | 1080 x 2400、120 Hz 的 DSI 视频面板。iOS 的画面直接交给显示引擎：VIG0 管线在显示保留内存里的两个扫描槽之间翻页，由引擎从 1125 x 2436 缩放（不经过 CPU 复制）。按面板的 TE（8.24 ms）节奏出帧。颜色校正模块（DSPP PCC）实现反转颜色、色彩滤镜和夜览。亮度用 DCS 命令调节。熄屏时用 DCS 命令让面板睡眠，出帧的客户端随之等待。 | 能用 |
| GPU | 由内核自己启动 Adreno 650：GMU、SMMU 页表、环形缓冲区、来自手机固件的 SQE 微码；370–670 MHz，每 50 ms 按 GPU 的忙碌时间选一档，向 GMU 投票。Mesa 的 freedreno 通过 msm 风格的接口使用它（显存、提交、fence、导入 IOSurface）。每个客户端有自己的 GPU 地址空间：执行某个客户端的命令前先等 GPU 空闲，再把 SMMU 上下文切到它的页表。 | 能用 |
| 触摸、按键、振动 | FocalTech 触摸控制器，支持多点触摸；PMIC 的电源键和音量键；振动马达。面板睡眠时触摸按 iOS 的「轻点唤醒」处理（`touch_wake=3`，2026-12-05 起默认）：设置关着什么都不做，开着轻点一下唤醒 | 能用 |
| 声音 | 启动音频 DSP 并通过 APR 控制；两颗 CS35L41 功放；WCD938x 编解码器的麦克风走 SoundWire | 能用 |
| Wi-Fi | PCIe 和 MHI 连接高通 Wi-Fi 芯片，加载其固件，Linux 的 ath11k 跑在兼容层上；能连接 WPA2 网络，优先 5 GHz；「设置」通过 iOS 自己的 wifid 扫描、连接、切换网络（[SunStarJ](https://github.com/SunStarJ)） | 能用 |
| 蓝牙 | 921600 波特率的 UART HCI，加载固件和 NVM；上面是 iOS 自己的 bluetoothd | 能用，包括蓝牙音频 |
| 相机 | Titan 480 的 IFE-lite 通路写进内存，PM8008 供电；四颗传感器（IMX582 主摄、S5K3T2 前置、IMX355 超广角、S5K5E9 微距），颜色调校由 Android 的文件生成 | 能用；每次启动选一颗后置 |
| 手电筒 | PM8150L 闪光灯模块 | 能用 |
| 传感器 | 启动传感器 DSP（SLPI），通过 FastRPC 和它的传感器服务提供环境光、加速度计、陀螺仪、磁力计、旋转矢量、方向 | 能用 |
| 电池 | 电量计：电量和充电状态 | 能用 |
| USB | 设备模式的 DWC3：开发用串口，或者带苹果 usbmux 的 iPhone（配对、AFC；每次开机都会问「要信任此电脑吗？」）；主机模式（OTG）用 libpayload 的 xHCI 协议栈，支持 HID 键盘鼠标、Hub、键盘灯、多媒体键，按口子上插的是什么自动选角色（`usb=2`/`usb=3`） | 能用，运行中拔插数据线也能恢复 |
| CPU | 7 个核心按负载调频（每 20 ms 一次，触摸时立刻升满）和温控 | 能用 |
| 基带 | 外置的 SDX55，走 PCIe：通过 PMIC 和 GPIO 上电，经 MHI 的 BHI 送入引导程序（要先打开 MSI，否则它的 PBL 拒绝镜像），然后 Sahara（12 个镜像）、进入 mission mode、QRTR（64 个服务）、应答它向 AP 要配置文件的 TFTP、DMS（读 IMEI，不进任何日志）、上线。一个 launchd 服务代替 CommCenter 回答 CoreTelephony，所以「关于本机」显示 IMEI，设置里有「蜂窝网络」。启动参数 `dt_baseband=1 mdm_step=6 mdm_msi=1 mdm_loc=1 mdm_opmode=0 mdm_listen=86400`；需要这台手机的基带分区和小米 ROM 里的基带配置，kit 打包时还不会复制它们。蜂窝网络（社区移植，2026-12-05 合并，默认关闭）：`dt_baseband=1 mdm_step=6 mdm_msi=1 mdm_irq=1 mdm_cc=1 sbx=2`；我们的手机不插 SIM 卡时，基带能启动，CommCenter 能接上 | 不插 SIM 卡时能用 |
| GPS | QMI LOC：自己开一个 GNSS 会话（GPS、北斗、GLONASS、Galileo、QZSS），注入时间、XTRA 星历和 Wi-Fi 粗定位；定位结果交给 iOS 的定位服务（CoreLocation 的模拟定位通道），卫星数据通过 `sysctl kern.hakios.gnss` 给 App。第一次定位：没有辅助 716 秒，全部辅助 41–63 秒 | 能用 |
| NFC | NXP SN100（NCI 2.0，固件 10.36），I2C 用 GPIO 手动模拟（100 kHz）：照厂商驱动的握手，之后只在程序等卡时轮询 NFC-A、NFC-B、NFC-F，按 NCI credit 收发 ISO-DEP 和 FeliCa 帧；给 App 用的 `/dev/hakios-nfc`（`nfc=2`，2026-12-05 起默认开启）。App：[NFC Reader](https://github.com/xiongnemo/ios-nfc-reader)。给别的 App 用的 Core NFC：`corenfc_server` 用 nfcd 原来的 Mach 服务名顶替它，通过 `/dev/hakios-nfc` 应答 `NFCTagReaderSession`（ISO 7816 和 FeliCa 卡）（2026-12-05 起默认开启，`corenfc=0` 关闭） | 能用（读卡；Core NFC 读卡会话） |
| 指纹、距离传感器 | — | 还没开始 |
| USB 存储（OTG） | 主机协议栈上的大容量存储，只读（`usbmsc=1`）：FAT32 和 NTFS（苹果自己的驱动）、exFAT（我们的，只读）、HFS+ 和 APFS，插上就挂载；Filza 能浏览。在「文件」里，盘出现在「我的 iPhone」里，开了 `usb_live=1`（目前要手动）后还会通过 iOS 的用户态文件系统服务，作为单独的位置出现 | 只读能用（Filza）；「文件」还列不出内容：「文件」的扩展读盘时，硬盘会从 USB 上掉下来 |

## 用户空间

- **OpenGL ES。** `EAGLContext` 是我们自己实现的，基于 Mesa（OSMesa 加 freedreno），既给系统合成（backboardd）用，也在 App
  自己的进程里给 App 用：ES 1、2、3，`CAEAGLLayer` 的画面以 IOSurface 零复制交给合成器，共享组，GLKit 的纹理加载，
  Core Video 纹理缓存。iPhone 独有的格式也补上了：PVRTC 纹理由处理器解码，提供 APPLE 多重采样和 BGRA 扩展。
  出帧上限每秒 62 帧，和 60 Hz 的 iPhone 一样。
- **注入 SpringBoard、backboardd 和 App 的库**填补 iPhone 和这台手机之间的差别：把环境光传感器作为 HID 服务提供给
  自动亮度，为 Core Motion 和 Core Location 提供姿态和朝向（真北由 WMM2025 磁场模型算出），自动旋转，相机传感器选择。
- **不需要签名的 App** 通过 LaunchServices 安装：每次启动由电脑安装，或用手机上的安装器。
- **辅助功能**：系统镜像里带着 iOS 的辅助功能模块，所以辅助触控、粗体文本等都能用；显示相关的颜色设置（反转颜色、色彩滤镜、夜览）通过帧缓冲驱动交给显示引擎的颜色校正，和真 iPhone 一样。
- **USB 当作 iPhone**：我们的 usbmux 守护进程把电脑的连接转给 lockdownd 和它启动的服务。
- **Core NFC**：`corenfc_server` 用 nfcd 原来的 Mach 服务名顶替它，用 CoreNFC 自己的 XPC 接口应答 App 的读卡会话，底下走这个移植的 NFC 驱动（默认开启，`corenfc=0` 关闭）。
- **iOS 读到的设备树**由引导程序生成。2026-12-05 起里面有和 iPhone X 一样的 `/buttons`（home-button-type 2：没有
  Home 键，用侧边按钮）和带 `ttw-supported` 的 `multi-touch` 节点，所以 MobileGestalt 回答 HomeButtonType 2、
  DeviceSupportsTapToWake 为是，设置里有「轻点唤醒」和「侧边按钮」页（引导程序参数 `dt_buttons=0`：两个节点都不加）。
  数据卷保留在存储上时，每次开机都删掉 MobileGestalt 的答案缓存，新引导程序的设备树马上生效。
- **日志存在手机上**：`logsave` 把完整的控制台日志存在 `/private/var/log/hakios`（需要保留的数据卷）；加上
  `logsave_rotate=N` 就按 N MB 分段，手机空闲时压成 `.gz`（2026-12-05：一次空闲里压了 21 个旧文件）。

## 测量数据

| 项目 | 数值 |
|---|---|
| 屏幕刷新率 | 120 Hz（TE 每 8.24 ms 一次），App 里实测每秒 121.4 帧 |
| 手指按住滑动 | 约 75% 的帧是 120 Hz 节奏，其余约 16 ms |
| 合成器每帧 CPU 时间 | 约 3.1 ms |
| Minecraft PE 1.2.10 / Terraria 1.2 / 模拟人生 3 梦想大道 | 每秒 60.6 / 60.6 / 62 帧（62 是上限） |
| System Check | GPU 页 83 项全部通过；Metal 页 98 项通过 95 项（唯一的失败：加速器服务上没有发布 Metal 插件，这是设计如此；2 项跳过） |
| GPU 地址空间 | 6 个客户端，25 分钟切换 33012 次，没有一次被拒绝，没有 SMMU 错误；每帧提交和不隔离时一样 0.2–0.5 ms |
| Wi-Fi 吞吐量（TCP，手机和电脑在同一个 5 GHz 网络里） | 手机到电脑 309–426 Mbit/s，电脑到手机 112–181 Mbit/s；ping 平均 2–3 ms。加上 `wifi_he=1`（Wi-Fi 6，11 月 26 日起默认开）后路由器改用 HE MCS 9、两路、80 MHz 发送，TCP 速度不变 |
| 系统镜像 | 2.6 GB，整个运行期间都在内存里（11 月 23 日起带上了法律文档和中文键盘的语言数据） |
| 给 iOS 的内存 | 12 GB 的手机给 11 GB（0xc0000000 起的整块空闲内存；其余是固件和引导程序的）；装好自带的 App 后 iOS 还有约 5.5 GB 可用，数据卷跟着内存走，最大约 8 GB。6 GB / 8 GB 的手机按各自最大的一块分（还没实测） |
| 调频和面板睡眠后的电池电流（插着 USB，只能比差值） | 亮屏静止的主屏幕 239 → 147 mA，Minecraft 443 → 296 mA，熄屏少约 180 mA；游戏帧率和滑动节奏不变 |
| 静止时我们驱动线程的唤醒（主屏幕，调制解调器的 GNSS 会话开着） | 发布时的设置约每秒 7,900 次；打开 11 月 22–24 日的轮询类开机参数后约 2,000 次（`idle_set=1` 一次全开，11 月 26 日起默认开：`glink_idle`、`glink_follow`、`wifi_idle`、`sound_idle`、`bt_idle`、`mdm_idle`、`wifi_wq_idle`、`haptic_idle`、`sound_feed_wait`、`net_idle`、`mic_idle`、`torch_idle`；`idle_set=1` 一次按量过的值全部打开），每个线程等自己的事件，不再每几毫秒看一次；Wi-Fi 速度、声音、蓝牙和调制解调器的收发不变 |
| 静止时全部内核线程的唤醒，加上 11 月 25–26 日的开机参数（11 月 29 日起在日常参数里；Wi-Fi 连上 10 分钟后普查） | 每天用的那行参数（开着 `idle_set=1`）每秒 4,027 次；加 `umi_wifi_irq=2 wifi_idle=50 wifi_mon_ms=100 mdm_irq=1`（Wi-Fi 和调制解调器走中断）2,079 次；再加 `glink_irq=1`（两个 DSP 的门铃中断）1,585 次；再加 `bt_irq=1`（蓝牙 UART 的中断）1,417 次。在这之上分别量过：`gov_idle=100`（CPU 调速 47.8 → 11.1）、`gpugov_idle=1`（GPU 调速 19.6 → 1.2）、`sound_pause=10`（声音喂数据的线程和音频 DSP 的链路 150 → 2）。ping、吞吐量、声音、蓝牙、光线传感器、GNSS 都和以前一样。11 月 29 日精简那一行以后，它们都写进了日常参数（`devices/redmi-k40/boot.args`） |
| 从电脑启动 | 经 USB 传系统镜像时约 3 分钟；系统镜像装成 DSU 镜像后，引导程序 2.3 秒读进来（2.3 GB，约 960 MB/s） |
| 熄屏耗电（不插线，锁屏 25 分钟，2026-12-05） | 中位数 447 mA，满电约 10 小时。处理器都在最低频率，但 CPU 调速的小睡（`gov_idle`）一次也没有（每分钟约 2900 次查看里 0 次），各核也从不进入比等待中断更深的空闲（深度空闲见「接下来」） |

## 已知问题

| 问题 | 已知的原因 |
|---|---|
| iOS 的数据在两次开机之间 | 数据卷默认是内存盘。装了 DSU 之后，它也可以是手机存储上的 HFS+ 卷，写进去就留着（`var_hfs=`，12 月 2 日起；见 README 的「数据存在手机上」）；更早的办法是装了 DSU 并加上 `ufs=2 ufs_write=1 var_store=1 var_save_ms=180000` 时，运行正常结束会把它打包写进 DSU 的 `userdata_gsi`，下次开机放回去（12 月 2 日：一张截图逐字节完好地回来了；656 MB 约 165 秒，经引导程序约 4 MB/s）；kit 里还没有。不加这些参数，重启后设置、照片、App 都会消失。正式包的启动脚本每次开机都会重新装好它的 App；App 里的数据（比如登录状态）可以存在电脑上：iOS 开着时双击「保存应用状态.bat」，下次开机自动放回去。 |
| GPU 卡死 | 能检测并恢复（`gpu_recover=1`，日常默认）：GPU 复位，画面继续。 |
| 熄屏时的功耗 | 面板睡眠，处理器和 GPU 降到最低频率，但 GPU 还没有断电，显示引擎的时钟也还开着。 |
| 重新插拔 USB 后 | 已修复：拔线瞬间 select() 的竞争会让内核崩溃；重新插上后控制器的 EP0 不应答或应答出错（现在电脑反复复位无果时会从头重启控制器）；旧会话的数据和等待中的写入会漏进新会话；另外大约一半的情况下，两个方向之一的第一个包会被当成重复包丢掉，因为数据端点沿用了上一个会话的 DATA0/DATA1 翻转位（现在每次选配置都会重新初始化端点）。已在测试版和正式版里手动快拔、慢拔验证：插回约 10 秒后电脑重新列出 iPhone，配对仍然有效。 |
| Wi-Fi 偶尔连不上 | 一天的多次启动里出现过一次：路由器反复以 reason 6（“收到未认证设备的二类帧”）把手机踢下线，整次运行都没联网。现在会自己重试这个网络（5、10、20、40、60 秒后，之后每分钟一次），断线后 2 秒重连。 |
| Wi-Fi 收比发慢 | 路由器发给手机时只用一路空间流：我们的关联请求说的是“只有一路接收”（SM 省电为 static，即驱动原样给的值；Linux 的 mac80211 总会改写它）。`wifi_mimo=1` 改成“关闭”，路由器就用两路。剩下的差距是网络本身的：同一台手机的 Android、同一块芯片、同一个路由器，收 185–245、发 472–483 Mbit/s，比例一样；接收时各核心约 90 % 空闲。 |
| GPS 拿不到 Wi-Fi 粗定位 | 从 11 月 21 日起 8 次开机里有 7 次粗定位被拒（定位服务刚打开时 locationd 会收回这个 bundle 的授权；有一次自己恢复了），第一次定位没有起点。`gnss_seed_auth=30`（11 月 26 日起默认开）先等定位服务打开、被收回就再授权：粗定位（±35 米）能送到调制解调器。 |
| 设置 > 通用 > 法律与监管、中文键盘会崩溃 | 已在系统镜像里修复（11 月 23 日）：法律文档（`/System/Library/ProductDocuments`，7 MB）和中文键盘的语言数据（zh-Hans 的 LinguisticData，116 MB）之前没放进镜像。现在拼音有候选词和联想。 |
| 游戏每次启动都问能不能发通知 | 答案保存在数据卷里，而数据卷在内存里。现在第三方 App 的通知请求不再弹窗，直接按「不允许」回答（`notify_ask=1` 恢复弹窗）。 |
| 辅助触控的「主屏幕」没反应 | iOS 通过一个虚拟 HID 设备（IOHIDUserDevice）来按主屏幕，这个内核做不出这种设备。`at_home=1`（11 月 26 日起默认开）改成按主屏幕键发送：菜单里的「主屏幕」能回到主屏幕了。 |

## 接下来

- **在命令流里切换 GPU 地址空间**：现在每次切到另一个 App 的页表都要先等 GPU 空闲，并且持有 GPU 锁；改在命令流里切换
  （CP_SMMU_TABLE_UPDATE）就不用等了。
- **功耗**：处理器核心的深度空闲状态（PSCI CPU_SUSPEND）已经写好（`cpu_suspend=MASK`，默认关闭），等第一次启动验证；
  2026-12-05 不插线测得熄屏 447 mA。
- **Wi-Fi**：WPA2 企业网（802.1X、eduroam）已经写好，走 iOS 自己的 eapolclient，正在真实网络上试；镜像里的网络文件现在
  可以写最多四个网络，按顺序尝试。
- **持久安装**：系统镜像已经装成 Android 的 DSU 镜像放在手机上（12 月 2 日：用 `gsi_tool` 通过管道安装——SELinux 允许
  gsid 读 root shell 的管道，不允许读 `/data/local/tmp` 里的文件——补齐到 4 GiB，旁边有一块 48 GiB 可写的 `userdata_gsi`；
  libfiemap 从加密层下面写进去，所以在存储上不加密；只有一段连续区域；不用重新分区）。之后数据卷已经放到了 `userdata_gsi`
  上（HFS+，`var_hfs=`）；下一步是默认打开、放进 kit。这样还做不到不用电脑启动：空着能用的 boot 分区是另一个 A/B 槽位的，而这台手机的
  bootloader 切换槽位时，会把每一对 `_a`/`_b` 分区的类型 GUID 和 UFS 启动 LUN 一起换掉，启动固件也就换到了
  b 槽，而 b 槽的固件在这台手机上没有装。（试过只改 boot 两项的槽位标志：bootloader 不认，它自己再切回来时又把 GUID
  反着换了一遍，结果什么都起不来，直到用之前备份的分区表写回去才恢复。）
- **更新的 iOS**：暂时留在 16.5。别的项目里 iOS 17 和 18 能在没有指针认证的 CPU 上跑，但在这类手机上还没有一个同时有
  Wi-Fi、蓝牙和稳定的设置。

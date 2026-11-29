# GNSS Link for iOS

把 iPhone 的 GPS 定位通过局域网实时共享给 **GNSS Link Android 接收端**，由接收端注入系统模拟位置，供车机导航使用。

与 Android 端共用同一套 UDP 协议：单包 JSON、默认端口 `7007`、房间码校验、WGS-84 原始坐标。**Android 端不需要任何改动**，填上 iPhone 这个发送端的配置即可对接。

## 界面

原生 SwiftUI，按 iOS 26 / 27 的 Liquid Glass 设计语言实现：

- 卡片、状态胶囊、主按钮全部走 `.glassEffect()`，用 `GlassEffectContainer` 做同层采样
- 主按钮带 `.interactive()`，触摸有缩放与高光反馈
- 背景保留两团模糊色斑，玻璃才有可折射的内容
- 尊重系统「减弱透明度」辅助功能开关
- iOS 27 上自动获得 v2 材质：背景扩散更强、层次更分明，并跟随系统设置里的透明度滑块。这一层是系统行为，**不需要改代码也不需要新的 API**，同一份二进制在 iOS 27 上就是这个效果
- 低于 iOS 26 自动降级为 `.ultraThinMaterial`

## 后台不断流：做了四层

iOS 没有 Android 的 `START_STICKY`，进程被系统回收后不会自动重启，所以只能把系统允许的手段全部用上：

| 层级 | 做法 | 作用 |
|---|---|---|
| 1 | `UIBackgroundModes = location` + `allowsBackgroundLocationUpdates` + `pausesLocationUpdatesAutomatically = false` | 让系统为定位保活进程，静止时不自动暂停 |
| 2 | `CLBackgroundActivitySession`（iOS 17+） | 「使用期间」授权也能后台续跑，状态栏显示蓝色胶囊 |
| 3 | 静音音频循环（`AVAudioSession .playback`） | 进程保持音频活跃态，定时器与 socket 更难被挂起 |
| 4 | 每 2 秒单播 `WHO` 心跳 | 即使没有新定位，也能证明链路还活着 |

配套的使用要求：

- 定位权限选 **始终允许**，并保持 **精确位置** 打开（关掉精确位置只剩公里级）
- 别用上滑手势把 App 划掉，那是唯一会让 iOS 主动终止进程的操作
- 低电量模式会降低定位频率，这是系统级限制，App 无法规避

即便如此，iOS 也不保证 100% 不中断。判断链路状态看顶部胶囊：`等待接收端` 说明没收到回执，`已连接` 说明 ACK 正常回流。

## 已知限制

| 项目 | 情况 |
|---|---|
| 卫星数 / CN0 / 仰角方位 | **拿不到**。CoreLocation 不暴露 GNSS 观测层，Apple 明确没有公开 API。所以不发 `SAT` 帧，接收端卫星页会是空的 |
| 采样率 | 由系统决定，iPhone 内置 GNSS 实际约 1 Hz，没有频率控制 API。接收端本来就在 1 Hz 输入上做 10 Hz 外推，正好互补 |
| 自动发现 | 不能用。iOS 14 起 UDP 广播/组播需要 `com.apple.developer.networking.multicast` 授权，要向 Apple 申请。所以沿用「手填接收端 IP」模式 |
| 经典蓝牙 | 不支持。iOS 只开放 BLE，没有 SPP/RFCOMM |
| 坐标系 | 与 Android 一致，直接透传 WGS-84，不做 GCJ-02 |

## 编译

工程用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 描述，仓库里不含 `.xcodeproj`，避免二进制文件冲突。

```bash
brew install xcodegen
xcodegen generate
open GNSSLink.xcodeproj
```

或者直接交给 GitHub Actions：推送 `main` 就会自动编译，产物在 Actions 页面的 Artifacts 里。

### 公开 / 私有仓库

私有仓库跑 macOS runner 会消耗账户额度（macOS 按 10 倍计费），编译时临时切成公开仓库能省这笔额度：

```bash
# 编译前：临时公开
gh repo edit zhaokelei/gnss-link-ios --visibility public --accept-visibility-change-consequences

# 拿到 IPA 后：立刻转回私有
gh repo edit zhaokelei/gnss-link-ios --visibility private --accept-visibility-change-consequences
```

注意切换公开期间仓库内容（含提交历史）对所有人可见，别在这个窗口期推送任何密钥。

workflow 里加了 `if: !github.event.repository.private`，所以仓库在私有状态下编译任务会被跳过（显示 skipped，不是失败），转公开后再在 Actions 页面点 **Run workflow** 即可。

## 安装（临时签名）

CI 默认产出 **未签名 IPA**，用 AltStore / Sideloadly 以你自己的 Apple ID 重签后安装，免费账号 7 天有效，到期重签一次即可。

如果配置了签名证书 secrets，CI 会自动走签名路径，产出可直接安装的 IPA。两种方式的完整步骤见 [docs/signing.md](docs/signing.md)。

## 激活

首次启动需要输入激活码。激活码由作者维护在 `https://www.0-66.com/ios.txt`（一行一个）。

- 输入正确后写入本地，之后长期有效
- **每次启动都会重新拉取云端列表**校验：作者换码后旧码立即失效，App 会锁定并提示重新获取
- 网络不通时不会锁死已激活的用户，只跳过本次在线校验

激活码失效时，加抖音群获取最新激活码：https://v.douyin.com/group/252020687002

## 使用

1. Android 端打开 **接收模式**，记下界面上的本机 IP，端口 `7007`，房间码（默认 `8888`）
2. iPhone 连同一个 Wi-Fi，填这三项，点「开始共享」
3. 首次会依次弹「定位」「本地网络」两个权限，都要允许
4. 顶部胶囊变成 `已连接`，Android 端开始注入；打开导航 App 看蓝点

如果一直停在「等待接收端」：

- 检查是不是两个设备不在同一网段，或路由器开了 AP 隔离
- 本地网络权限被拒时不会报错，包会被静默丢弃 —— 去 设置 → 隐私与安全性 → 本地网络 里打开
- Android 端可以在发送端手动填接收端 IP 的方式反过来验证网络是否通

## 目录

```
GNSSLink/
├── App/            应用入口
├── Core/
│   ├── LinkProtocol.swift    协议常量
│   ├── LocationFrame.swift   帧编码（与 Android 字段一一对应）
│   ├── UdpLink.swift         UDP 收发、探活、RTT
│   ├── LocationEngine.swift  CoreLocation + 后台会话
│   └── KeepAliveAudio.swift  静音音频保活
├── Models/         状态机与持久化
└── UI/             液态玻璃界面
docs/
├── protocol.md     帧格式与交互时序
└── signing.md      签名与安装
```

## 许可

与 GNSS Link 项目一致，署名许可协议 NAL-1.0。

## 作者

xiaolei · https://www.iqiq.cn

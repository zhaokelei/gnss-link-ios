# 交接文档 · GNSS Link for iOS

> 面向接手的 AI / 开发者。读完这一份就能继续开发，不需要再翻历史对话。
> 最后更新：2026-11-30 · 对应版本 **1.4.1 (build 6)** · 提交 `94414d1`

---

## 一、这个项目是什么

**GNSS Link for iOS** 是 GNSS Link 安卓版的 iOS 配套客户端。

核心场景：手机采集 GPS → 传给车机 → 车机注入模拟位置给导航 App。

iOS 版承担两种角色：

| 角色 | 做什么 | 状态 |
|---|---|---|
| **发送端** | 采集本机 GPS，通过局域网 UDP 或 BLE 发给接收端 | 已验证可用 |
| **接收端** | 接收定位帧，注入到 iOS 系统定位（`com.apple.dt.simulatelocation`） | 代码完成，**未真机验证** |

作者：小磊 · https://www.iqiq.cn
仓库：`github.com/zhaokelei/gnss-link-ios`（**当前为公开状态**，见第四节）

---

## 二、技术栈与目录

### 技术栈

| 项 | 选型 | 说明 |
|---|---|---|
| 语言 | Swift 5 | 无 Objective-C |
| UI | SwiftUI | iOS 26/27 Liquid Glass 设计语言 |
| 工程管理 | **XcodeGen** | 仓库不含 `.xcodeproj`，由 `project.yml` 生成 |
| 最低版本 | iOS 18.0 | |
| 定位注入 | WrapPinPairingFFI.xcframework | Rust + idevice，MIT 许可，已 vendored 进仓库 |
| 隧道 | NetworkExtension `NEPacketTunnelProvider` | 自建扩展 target |
| CI | GitHub Actions + macOS runner | |

### 目录结构

```
GNSSLink/                      主 App（约 5500 行）
├── App/GNSSLinkApp.swift              入口，38 行
├── Core/
│   ├── LinkProtocol.swift             协议常量（UDP 报文类型、端口）
│   ├── LocationFrame.swift            定位帧编解码，11 字段，与安卓逐字对齐
│   ├── UdpLink.swift                  发送端 UDP 收发、探活、RTT，337 行
│   ├── BleLink.swift                  发送端 BLE Central，604 行
│   ├── LinkReceiver.swift             接收端 UDP + BLE Peripheral，619 行
│   ├── LocationEngine.swift           CoreLocation 封装 + 后台会话
│   ├── KeepAliveAudio.swift           静音音频保活
│   ├── LocationInjector.swift         注入调度中枢，290 行
│   ├── DeviceTunnel.swift             隧道管理封装（NETunnelProviderManager），241 行
│   ├── PairingCoordinator.swift       iOS 27 六位码配对，243 行
│   ├── PairingRecordStore.swift       配对记录钥匙串存储
│   ├── PairingServiceDiscovery.swift  Bonjour 发现开发者服务
│   ├── WrapPinBridge.swift            FFI 桥接层，464 行
│   ├── ReceiverScanner.swift          局域网扫描接收端
│   ├── LicenseManager.swift           激活码校验
│   └── LinkMode.swift                 链路枚举
├── Models/AppModel.swift              全局状态机，541 行
└── UI/
    ├── RootView.swift                 主界面，679 行
    ├── InjectSetupSheet.swift         定位注入设置弹层，655 行
    ├── BleSheet.swift                 蓝牙配对弹层
    ├── ScanSheet.swift                局域网扫描弹层
    ├── LicenseGateView.swift          激活门禁页
    └── Theme.swift                    配色与玻璃材质封装

GNSSLinkTunnel/                隧道扩展（约 130 行）
├── PacketTunnelProvider.swift         IP 包反射实现
├── Info.plist                         NSExtensionPointIdentifier
└── GNSSLinkTunnel.entitlements        packet-tunnel-provider

Frameworks/WrapPinPairingFFI.xcframework/    预编译静态库（iOS arm64 + simulator）
docs/
├── pairing.md            配对流程完整手册（本次新增）
├── protocol.md           UDP 协议规范
├── android-ble-spec.md   安卓 BLE 规范
├── signing.md            签名与安装
└── wrappin-research.md   定位注入原理调研
project.yml               XcodeGen 工程描述（唯一工程配置源）
.github/workflows/build.yml   CI：编译 + 模拟器截图
```

---

## 三、核心原理（必须理解，否则改不动）

### 3.1 iOS 定位注入怎么实现的

走的是苹果**给 Xcode 调试用的官方服务**，不是劫持、不是 MITM、不是越狱：

```
App → 设备隧道（10.7.0.1）→ remotepairingd → com.apple.dt.simulatelocation
```

**协议极简**：

| 操作 | 报文 |
|---|---|
| 设置坐标 | `00 00 00 00` + `[lat_len u32 大端][lat 字符串]` + `[lon_len u32 大端][lon 字符串]` |
| 清除坐标 | `00 00 00 01` |

注意坐标是**字符串**不是 double。

**三个串联前置条件，缺一不可**：

1. **开发者模式**已开启 —— 否则系统里根本没有这个服务
2. **设备隧道**已连接 —— 否则 App 碰不到这个服务
3. **配对记录**已就绪 —— 否则服务不认可身份

### 3.2 为什么必须有隧道，不能直连 127.0.0.1

直连回环会让 `remotepairingd` 的状态机**死锁**，必须重启开发者模式才能恢复。
Swipt 项目在代码里硬编码了 `ErrLoopbackAddress` 直接拒绝回环地址。

**隧道的本质不是加密转发，只是让连接「看起来来自外部网卡」**：

```
虚拟网卡 10.7.0.1 捕获发往该地址的 IP 包
        ↓
交换 IPv4 源地址(偏移12..15)与目标地址(偏移16..19)
        ↓
原样写回协议栈，等于把包反射回本机
        ↓
remotepairingd 视角：局域网里另一台设备连进来了
```

实现在 `GNSSLinkTunnel/PacketTunnelProvider.swift`。**只改地址不动载荷**，因为上层是加密会话，改一个字节都会校验失败。

### 3.3 配对记录（RPPairing）是什么

plist 格式，包含：

| 字段 | 长度 | 用途 |
|---|---|---|
| `public_key` / `private_key` | 32 字节 | Curve25519 密钥对 |
| `alt_irk` | 16 字节 | 备用的身份解析密钥 |
| `identifier` | 可变 | 设备标识 |

存进 iOS 钥匙串，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`（只本机、不进 iCloud 备份）。

### 3.4 传输协议（与安卓完全一致）

**UDP 报文类型**：

| 类型 | 方向 | 用途 |
|---|---|---|
| `LOC` | 发送端→接收端 | 定位帧 |
| `ACK` | 接收端→发送端 | 回执，带 echo 时间戳算 RTT |
| `BEAT` | 接收端→发送端 | 心跳探活 |
| `SAT` | 发送端→接收端 | 卫星快照（iOS 发送端不发，拿不到卫星数据） |
| `WHO` | 发送端→广播 | 找接收端 |
| `HERE` | 接收端→发送端 | 应答 WHO，带 port |
| `FIND` | 接收端→广播 | 主动找发送端 |
| `SEND` | 发送端→接收端 | 应答 FIND，带 port |
| `BYE` | 接收端→发送端 | 拒绝（房间码不匹配） |

**LOC 帧 15 个字段**（与安卓 `LocationFrame.toJson` 逐字一致）：

```
v, t, sid, seq, lat, lon, alt, acc, spd, brg, vacc, sacc, bacc, tms, age
```

**BLE 分片协议**（3 字节头，与安卓 `BleCodec.kt` 一致）：

```
[frameId][index][total] + payload
```

### 3.5 BLE 角色配对原则

**只有 Central 能主动连 Peripheral**。当前矩阵：

| 端 | 蓝牙实现 | BLE 角色 |
|---|---|---|
| iOS 发送端 | `BleLink.swift` | Central |
| iOS 接收端 | `LinkReceiver.swift` | Peripheral |
| 安卓接收端 | `BleServer.kt` | Peripheral |
| 安卓发送端 | `BtSender.kt` | **无 BLE（经典蓝牙 RFCOMM）** |

### 3.6 定位帧 1Hz 心跳续发

CoreLocation 是**事件驱动**的：`startUpdatingLocation()` 只在坐标变化时回调，静止时完全没回调。

如果不处理，接收端会看到「4 秒没有新帧」。解决方式是主动续发：

```swift
private func heartbeatTick() {
    guard running, role == .sender, let frame = lastFrame else { return }
    let elapsed = Date().timeIntervalSince(lastFrameAt ?? Date())
    guard elapsed >= 0.95 else { return }
    transmit(frame.aged(by: Int64(elapsed * 1000)))
}
```

`aged(by:)` 只推老 `srcAgeMs`，保留原 `timeMs` 和坐标 —— 让接收端能区分「旧位置在等新定位」和「刚采到新点」。

---

## 四、GitHub 编译规定（重要，必须遵守）

### 4.1 触发条件

```yaml
on:
  push:
    branches: [ main ]      # 只有 main 分支会触发
  workflow_dispatch:        # 支持手动触发
```

**旁支提交不会触发 CI**。必须在 `main` 上提交推送。

### 4.2 私有仓库会跳过编译（最容易踩的坑）

```yaml
jobs:
  build:
    if: ${{ !github.event.repository.private }}
```

macOS runner 按 10 倍计费，私有仓库跑会消耗账户额度。所以 workflow 里显式跳过。

**私有状态下推送会显示 `skipped`（不是失败）**，编译不会执行。

**要编译必须临时转公开**：

```bash
# 转公开（用 GitHub API，需 PAT）
curl -X PATCH -H "Authorization: token <PAT>" \
  -H "Accept: application/vnd.github+json" \
  https://api.github.com/repos/zhaokelei/gnss-link-ios \
  -d '{"private":false}'

# 手动触发编译
curl -X POST -H "Authorization: token <PAT>" \
  -H "Accept: application/vnd.github+json" \
  https://api.github.com/repos/zhaokelei/gnss-link-ios/actions/workflows/build.yml/dispatches \
  -d '{"ref":"main"}'

# 拿到 IPA 后立刻转回私有
curl -X PATCH -H "Authorization: token <PAT>" \
  -H "Accept: application/vnd.github+json" \
  https://api.github.com/repos/zhaokelei/gnss-link-ios \
  -d '{"private":true}'
```

或用 `gh` CLI：

```bash
gh repo edit zhaokelei/gnss-link-ios --visibility public --accept-visibility-change-consequences
gh repo edit zhaokelei/gnss-link-ios --visibility private --accept-visibility-change-consequences
```

⚠️ **转公开期间仓库内容（含全部提交历史）对所有人可见**。别在这个窗口期提交任何密钥。

⚠️ **国内网络访问 api.github.com 需要走代理** `127.0.0.1:10999`。

### 4.3 两个 job 做什么

| Job | 内容 | 产物 |
|---|---|---|
| `build` | XcodeGen 生成工程 → 编译 → 校验扩展内嵌 → 打包 IPA | `GNSSLink-x.y.z-unsigned.ipa`（artifact 名 `gnsslink-ipa`） |
| `screenshot` | 在 iOS 模拟器里跑起来截 5 张图 | `screenshot-1..5-*.png`（artifact 名 `gnsslink-screenshots`） |

两个 job **并行**，screenshot 通常比 build 慢。

### 4.4 签名两条路径

由 secrets 里 `SIGNING_P12_BASE64` 是否为空自动判断：

| 情况 | 产出 | 说明 |
|---|---|---|
| 没有该 secret | `-unsigned.ipa` | 用 Sideloadly / AltStore 自己签 |
| 有该 secret | `-signed.ipa` | CI 直接签好，可直装 |

签名需要 4 个 secrets：

| Secret | 内容 |
|---|---|
| `SIGNING_P12_BASE64` | p12 证书 base64 |
| `SIGNING_P12_PASSWORD` | p12 密码 |
| `PROVISIONING_PROFILE_BASE64` | 主 App 描述文件 base64 |
| `TUNNEL_PROVISIONING_PROFILE_BASE64` | 隧道扩展描述文件 base64 |
| `APPLE_TEAM_ID` | 10 位 Team ID |
| `PROVISIONING_PROFILE_NAME` | 描述文件 Name（不是文件名） |

**当前仓库未配置任何 secrets**，所以走未签名路径。

### 4.5 隧道版的签名硬要求

如果要用**内置隧道**（不只是转发，而是注入定位），签名时必须满足：

1. **主 App 和隧道扩展各需一份描述文件**，且**同一 Team**
2. 两份描述文件都必须包含 `com.apple.developer.networking.networkextension` = `packet-tunnel-provider`
3. 免费 Apple ID **拿不到这个权限**，必须付费开发者账号（$99/年）

CI 里有一步「检查描述文件权限」会解析并打印每个描述文件的 App ID / Team / NetworkExt / 设备数，签不过会在这里暴露。

### 4.6 版本号规则

`project.yml` 里两处：

```yaml
MARKETING_VERSION: "1.4.1"        # 显示版本
CURRENT_PROJECT_VERSION: "6"      # build 号
```

**改功能必须同时升这两个**，否则会覆盖同一 tag 的 Release。

### 4.7 编译耗时

`build` job 约 6~7 分钟，`screenshot` 约 8~10 分钟。轮询时按 30 秒间隔查即可。

### 4.8 本地编译

本机是 Windows，**无法编译 iOS**。只能靠 CI。
有 Mac 的话：

```bash
brew install xcodegen
xcodegen generate
open GNSSLink.xcodeproj
```

---

## 五、已完成功能（逐项标注验证状态）

### 5.1 已验证可用 ✅

| 功能 | 实现 | 验证方式 |
|---|---|---|
| **发送端 · 局域网 UDP** | `UdpLink.swift` | 模拟器 + 真机与安卓联调 |
| **发送端 · BLE** | `BleLink.swift` | 与安卓 `BleServer` 联调 |
| **协议字段对齐** | `LocationFrame.swift` | 与安卓 `LocationFrame.kt` 逐字段核对，15 个字段全一致 |
| **定位帧 1Hz 心跳续发** | `AppModel.heartbeatTick()` | 代码审查 + 编译通过 |
| **后台保活四层** | location / audio / CLBackgroundActivitySession / WHO 心跳 | 真机长时间运行 |
| **液态玻璃 UI** | `Theme.swift` + `.glassEffect()` | 5 张 CI 截图 |
| **激活码门禁** | `LicenseManager.swift` | 真机验证 |
| **局域网扫描接收端** | `ReceiverScanner.swift` | 真机验证 |
| **接收端 · UDP 收帧** | `LinkReceiver.swift` | 模拟器收包测试 |
| **接收端 · 安卓兼容（UDP）** | `LinkReceiver.swift` FIND/SEND/SAT 处理 | 代码核对安卓 `SendService.kt` |
| **CI 编译 + 截图** | `.github/workflows/build.yml` | 本次 1.4.1 编译通过 |

### 5.2 代码完成但**未真机验证** ⚠️

| 功能 | 实现 | 为什么没验证 | 风险 |
|---|---|---|---|
| **接收端 · 内置隧道** | `GNSSLinkTunnel/PacketTunnelProvider.swift` | 需要含 `packet-tunnel-provider` 权限的签名，本机无付费账号 | 中：IP 包反射逻辑未经真实网络栈检验 |
| **接收端 · 定位注入** | `LocationInjector.swift` + FFI | 依赖隧道 + 配对，两者都没通 | **高**：整条链路未跑通 |
| **iOS 27 六位码配对** | `PairingCoordinator.swift` | 需要 iOS 27 真机 | **高**：Bonjour 广播与系统发现机制未验证 |
| **接收端 · BLE Peripheral** | `LinkReceiver.swift` | 需要两台 iOS 设备 | 中 |
| **配对记录导入（iOS 18–26）** | `PairingRecordStore.swift` + fileImporter | 需要 `idevice_pair` 生成的真实文件 | 中 |

### 5.3 本次 1.4.1 修了什么

用户反馈：iOS 27 点「本机配对」后一直显示「等待系统」，没收到验证码，也不知道码该填哪、配对文件怎么获得。

| 问题 | 根因 | 修复 |
|---|---|---|
| 一直卡「等待系统」 | `Info.plist` **缺 `NSBonjourServices` 声明**。iOS 14 起广播 Bonjour 必须显式声明服务类型，否则 `NetService.publish()` 直接失败，而失败时 phase 仍停在 `waitingForSettings` | 补 `_remotepairing-pairable-host._tcp` 与 `_remotepairing._tcp` |
| 失败无反馈 | `netService(_:didNotPublish:)` 只写日志，界面不显示 | 错误码 -72008/-72007 明确提示去开本地网络权限 |
| 无限干等 | 没有超时兜底 | 加 30 秒 watchdog，超时给三条排查方向 |
| 死逻辑 | `onProgress` 里判断 `waitingForSettings` 再赋同样值 | 改为「系统连上就撤掉超时告警」 |
| 不知道码填哪 | 界面只有一句「去设置里输入」 | 重做引导：4 步说明 + 出码态标注完整路径「设置 → 隐私与安全性 → 开发者模式 → 配对开发设备」 |
| 不知道文件怎么来 | 只有一个导入按钮 | iOS 27 明确写「不用这个文件」；iOS 26 及以下写全 5 步含命令 |

### 5.4 本次 1.4.1 之前的版本历史

| 版本 | 内容 |
|---|---|
| 1.0.0 | 初版：定位共享、液态玻璃 UI、后台保活 |
| 1.1.0 | 激活码校验、局域网扫描、App 图标 |
| 1.2.0 | BLE 发送链路 |
| 1.3.0 | 接收端 + 系统定位注入（骨架） |
| 1.4.0 | 内置设备隧道 + 定位帧 1Hz 心跳续发 |
| **1.4.1** | 修复配对卡「等待系统」+ 补全引导与文档 |

---

## 六、关键实现逻辑（改代码前必读）

### 6.1 AppModel 是唯一状态源

`AppModel` 持有所有子模块，通过 `Combine` 把子模块的 `objectWillChange` 转发上来：

```swift
injector.objectWillChange
    .sink { [weak self] _ in self?.objectWillChange.send() }
    .store(in: &bag)
```

**改子模块状态后必须走这条链路**，否则界面不刷新。

### 6.2 接收端启动流程

```swift
receiver.start(mode:port:sid:)   // 起 UDP 监听或 BLE 广播
injector.start()                  // 起隧道 + 发现服务 + 注入会话
```

`injector.start()` 内部：

1. 检查 `hasRecord`，没有直接失败
2. 拉起隧道（`tunnel.startForSession()`）
3. Bonjour 发现 `_remotepairing._tcp`
4. 调 FFI `wp_location_session_run` 建立加密会话
5. 收到帧就 `injector.update(lat:lon:)`

### 6.3 隧道生命周期

```swift
// 会话开始
if !tunnel.isConnected {
    let ok = await tunnel.startForSession()
    startedTunnel = true
}

// 会话结束
// 延迟 1.5 秒断隧道，等清除坐标命令走完
```

`startedTunnel` 标记用于判断「是不是我们拉起的」，避免误关用户手动开的隧道。

### 6.4 配对记录的三条获取路径

| 路径 | 代码 | 系统要求 |
|---|---|---|
| 六位码配对 | `PairingCoordinator.start()` | iOS 27+ |
| 导入文件 | `LocationInjector.importRecord(from:)` | 全版本 |
| 之前已存 | `PairingRecordStore.load()` | 全版本 |

三条路最终都落到 `store.save(record)` → 钥匙串 → `reloadRecord()` 刷新 `hasRecord`。

### 6.5 安卓兼容的两个关键点

**UDP 侧**（已做）：

1. `HERE` / `SEND` 报文**必须带 `port` 字段**。安卓 `adoptPeer` 用它当业务端口，缺了会退回来包源端口（本机临时端口），对方心跳会打到空气里
2. 接收端启动后每 2 秒往发现端口广播 `FIND`，收到第一帧即停。用**临时 socket** 发，避免本机收到自己的广播白跑一圈

**BLE 侧**（做不了）：

安卓发送端的蓝牙是**经典蓝牙 RFCOMM**（`BtSender.kt` 里的 `createRfcommSocketToServiceRecord`），不是 BLE。
iOS 公开 API **完全不支持 RFCOMM**，只有 MFi 认证的 `ExternalAccessory` 能碰，而 MFi 拿不到。

**所以「iOS 接收端用蓝牙收安卓定位」这条路是死的。** 想实现只能：
- 方案 A：给安卓发送端补一个 BLE Central，由它来连 iOS 的 GATT Server（与 `BleLink.swift` 对称）
- 方案 B：安卓发送端同时做 BLE Peripheral（改 `BtSender.kt`，工作量大）

代码里已删除上一版误加的 `CBCentralManager` 双角色逻辑（安卓发送端没有 BLE 角色，扫不到任何设备，只会白耗电）。

---

## 七、已知问题

### 7.1 阻断性问题（影响核心功能）

| 问题 | 影响 | 建议 |
|---|---|---|
| **隧道 + 注入整条链路未验证** | 接收端核心功能可能完全不可用 | 需要付费开发者账号 + iOS 27 真机做一次完整验证 |
| **六位码配对未验证** | iOS 27 用户可能拿不到码 | 同上 |
| **无付费签名证书** | CI 只能出未签名 IPA，装不了隧道版 | 需要用户提供含 Packet Tunnel 权限的描述文件 |

### 7.2 限制性问题（系统级，无法绕过）

| 限制 | 原因 | 应对 |
|---|---|---|
| 拿不到卫星数据 | CoreLocation 不暴露 GNSS 观测层，Apple 明确无公开 API | 接收端卫星页显示空，导航不受影响 |
| 采样率锁 1Hz | 无频率控制 API，iPhone 内置 GNSS 就是 1Hz | 接收端本来就在 1Hz 输入上做 10Hz 外推 |
| 不能 UDP 广播发现 | iOS 14 起需要 `com.apple.developer.networking.multicast` 授权 | 沿用「手填 IP」+ 接收端主动 FIND |
| 不支持经典蓝牙 | iOS 只开放 BLE | 见 6.5 |
| 后台不保证不中断 | 无 `START_STICKY` 等价物 | 四层保活，但 iOS 仍可能杀进程 |
| 低电量模式降频 | 系统级 | UI 提示 |

### 7.3 小问题

| 问题 | 位置 | 说明 |
|---|---|---|
| 激活码依赖外部服务 | `LicenseManager.swift` | 拉 `https://www.0-66.com/ios.txt`，服务挂了不影响已激活用户（只跳过本次校验） |
| 截图脚本不覆盖配对卡片 | `build.yml` screenshot job | 只截了 5 个基础页，配对/隧道卡片没截图 |

---

## 八、未完成事项（按优先级）

### P0 · 必须做才能交付

1. **真机验证隧道 + 注入整条链路**
   - 需要：付费开发者账号、含 `packet-tunnel-provider` 的描述文件、iOS 27 真机
   - 步骤：签名安装 → 开隧道 → 六位码配对 → 起接收 → 发帧 → 看导航 App 蓝点动不动
   - 如果隧道起不来，先看 `NEVPNErrorDomain` 错误码：code 2 = 缺 Packet Tunnel 权限

2. **验证六位码配对真能用**
   - 重点看：`NetService.publish()` 是否成功（本次已补 `NSBonjourServices`）
   - 系统设置里是否真的出现「配对开发设备」输入框
   - 如果一直不出码，用 Console.app 过滤 `remotepairing` 看系统日志

### P1 · 功能补全

3. **安卓发送端补 BLE Central**（如果要蓝牙收安卓定位）
   - 在 `SendService.kt` 加 `BluetoothLeScanner`
   - 扫 `Protocol.BLE_SERVICE`，连上后写 `BLE_DOWNLINK` 特征
   - 与 iOS `BleLink.swift` 完全对称，可参考实现

4. **接收端界面显示卫星信息位**
   - iOS 发送端不发 `SAT`，接收端应显示「发送端未提供卫星数据」而不是空白

5. **配对流程加截图**
   - CI screenshot job 增加 `GNSSLINK_ROLE=receiver` + 模拟配对态

### P2 · 优化

6. **README 更新**
   - 当前 README 只讲发送端，接收端/隧道/配对完全没提

7. **docs/protocol.md 补 FIND/SEND/SAT**
   - 当前只写了 LOC/ACK/BEAT/WHO/HERE/BYE

8. **隧道断开重连策略**
   - 当前是会话结束就断，没有网络切换重连

---

## 九、环境依赖与命令

### 本机环境（Windows）

| 项 | 路径 / 值 |
|---|---|
| 项目目录 | `C:\Users\Administrator\WorkBuddy\spaces\2026_11_20_14-54-32\gnss-link-ios` |
| 安卓项目 | `C:\Users\Administrator\WorkBuddy\spaces\2026_11_20_14-54-32\gnss-link` |
| 代理（访问 GitHub API） | `http://127.0.0.1:10999` |
| GitHub PAT | 见全局记忆（fine-grained + classic 两个） |
| Shell | Git Bash；需要 PowerShell 语义时用 `pwsh` |

**本机无法编译 iOS**，只能推 CI。

### 常用命令

```bash
# 提交推送（触发 CI）
git add -A && git commit -m "..." && git push origin main

# 查 CI 状态（必须带代理）
export https_proxy=http://127.0.0.1:10999 http_proxy=http://127.0.0.1:10999
curl -s -H "Authorization: token <PAT>" \
  "https://api.github.com/repos/zhaokelei/gnss-link-ios/actions/runs?per_page=3"

# 查 job 详情
curl -s -H "Authorization: token <PAT>" \
  "https://api.github.com/repos/zhaokelei/gnss-link-ios/actions/runs/<RUN_ID>/jobs"

# 下载 artifact
curl -sL -H "Authorization: token <PAT>" \
  "https://api.github.com/repos/zhaokelei/gnss-link-ios/actions/artifacts/<ARTIFACT_ID>/zip" \
  -o out.zip
```

### 关键配置值

| 项 | 值 |
|---|---|
| Bundle ID（主 App） | `cn.iqiq.gnsslink` |
| Bundle ID（隧道扩展） | `cn.iqiq.gnsslink.tunnel` |
| UDP 默认端口 | `7007` |
| 默认房间码 | `8888` |
| 隧道虚拟网卡 | 本机 `10.7.0.2/30`，对端 `10.7.0.1` |
| BLE Service UUID | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a02` |
| BLE Downlink UUID | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a03` |
| BLE Uplink UUID | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a04` |

---

## 十、注意事项（踩过的坑）

1. **`Info.plist` 里的 `NSBonjourServices` 不能删**
   删了配对就永远卡「等待系统」。这是 1.4.1 修复的核心问题。

2. **`project.yml` 是唯一工程配置源**
   不要手改 `.xcodeproj`（仓库里也没有），改完 `project.yml` 要重新 `xcodegen generate`。

3. **隧道扩展必须 `embed: true, codeSign: true`**
   漏了 CI 里「校验扩展已内嵌」那步会失败，报「扩展没有被嵌进 App」。

4. **主 App 和扩展都要 `CODE_SIGN_ENTITLEMENTS`**
   主 App 没权限也创建不了 VPN 配置。

5. **`DeviceTunnel` 不能标 `@MainActor`**
   标了会让 `LocationInjector` 的并发访问报隔离错误。现在改成所有 `@Published` 只在主线程写。

6. **不要给接收端加 `CBCentralManager`**
   安卓发送端没有 BLE 角色，扫不到东西。上一版加过又删了。

7. **`receiverMode` 复用发送端的 `port` 设置**
   默认 7007，正好与安卓 `DISCOVERY_PORT` 对齐。别改成 `localPort`（7008）。

8. **改版本号要改两处**
   `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION` 都要升。

9. **私有仓库编译会被跳过**
   显示 `skipped` 不是失败，别以为是代码问题。

10. **转公开期间别推密钥**
    仓库内容对所有人可见，包括全部提交历史。

---

## 十一、验证清单（接手后建议按序执行）

```
[ ] 1. 仓库转公开 → 手动触发 CI → 确认 build job 通过
[ ] 2. 下载 unsigned IPA + 5 张截图，确认界面正常
[ ] 3. 用 Sideloadly 自签安装，确认 App 能启动、激活码能过
[ ] 4. 发送端：连安卓接收端，确认 UDP 收帧正常（这条已验证，快速回归即可）
[ ] 5. 发送端：连安卓接收端，确认 BLE 收帧正常
[ ] 6. 接收端：开隧道，看是否报 NEVPNErrorDomain code 2（缺权限）
[ ] 7. 接收端：走六位码配对，看是否出码
[ ] 8. 接收端：三件齐了后发帧，看导航 App 蓝点是否移动
[ ] 9. 仓库转回私有
```

---

## 十二、本次交付物

| 文件 | 位置 | 说明 |
|---|---|---|
| 源码 | 本仓库 `main` 分支 `94414d1` | 1.4.1 |
| 未签名 IPA | CI artifact `gnsslink-ipa` | `GNSSLink-1.4.1-unsigned.ipa` |
| 界面截图 | CI artifact `gnsslink-screenshots` | 5 张 |
| 配对手册 | `docs/pairing.md` | 本次新增 |

---

## 十三、一句话总结现状

**发送端已经能用（和安卓联调过）；接收端代码写完了但整条注入链路一次都没在真机上跑通过**，卡在「没有含 Packet Tunnel 权限的签名证书」这一步。接手第一件事应该是拿到能签隧道的证书，然后按第十一节的清单验证第 6~8 步。

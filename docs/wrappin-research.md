# WrapPin 原理调研：iOS 定位注入能否接入 GNSS Link

> 调研对象：https://github.com/suversal/WrapPin （1392 star，Swift，iOS 18+）
> 上游：https://github.com/seanhowarthdev/Roam-Control
> 结论：**技术上完全可行，且与我们的 LOC 帧天然契合。但有 4 个硬门槛必须先决策。**

---

## 一、它到底是怎么做到的

不是劫持，不是 MITM 证书，不是越狱。用的是**苹果给 Xcode 调试用的开发者定位模拟服务**。

### 1.1 完整链路

```
App 内选坐标
   ↓
读钥匙串里的 RPPairing 配对记录
   ↓
通过设备隧道找到本机的远程配对服务（默认 10.7.0.1）
   ↓
校验设备身份 → 建立加密开发者隧道
   ↓
连接 com.apple.dt.simulatelocation 服务
   ↓
写入坐标 → 系统级生效，所有 App 都看到这个位置
```

### 1.2 协议极简

`simulate_location` 服务只有一个 socket，二进制协议：

| 操作 | 字节序列 |
|---|---|
| 设置坐标 | `00 00 00 00` + `[lat_len u32 大端][lat 字符串]` + `[lon_len u32 大端][lon 字符串]` |
| 清除（恢复真实位置） | `00 00 00 01` |

坐标是**字符串**，不是 double。这就是全部协议。

### 1.3 关键依赖

| 组件 | 作用 | 许可 |
|---|---|---|
| `idevice` (jkcoxson) | Rust 库，封装所有 iOS 服务 | **MIT** ✅ |
| `simulate_location.rs` | 定位模拟服务客户端，约 40 行 | MIT ✅ |
| Remote pairing | 建立设备信任 | 系统能力 |
| Packet Tunnel | 让 App 访问本机服务 | 系统能力 |

**`idevice` 是 MIT 许可，可以自由商用。** 这一点很关键，见第四节。

---

## 二、接入 GNSS Link 的可行性

### 2.1 为什么天然契合

WrapPin 的 FFI 里有这个函数：

```c
int32_t wp_location_session_update(
    WPLocationSession *session,
    double latitude,
    double longitude
);
```

**会话运行中可以不断更新坐标。** WrapPin 用它做"模拟步行"。

我们的需求是：接收端收到 LOC 帧 → 更新坐标。正好是同一个调用。

```swift
// 伪代码：接收端逻辑
ble.onFrame = { frame in
    locationSession.update(lat: frame.lat, lon: frame.lon)
}
```

不需要重建会话，1Hz 更新毫无压力。

### 2.2 架构设计

```
┌─────────────────┐        BLE / UDP         ┌──────────────────┐
│  iPhone (有GPS)  │ ───────────────────────> │  iPad (无GPS)     │
│  GNSS Link 发送  │      LOC 帧 1Hz          │  GNSS Link 接收   │
└─────────────────┘                          └────────┬─────────┘
                                                      │
                                                      │ 本地隧道 + 配对
                                                      ↓
                                          com.apple.dt.simulatelocation
                                                      ↓
                                              系统定位被改变
                                                      ↓
                                          高德 / 百度 / Apple 地图
                                            全部看到模拟位置
```

**和 Android 端语义完全一致**：接收端把收到的坐标注入系统，导航 App 正常使用。

### 2.3 工作量评估

| 模块 | 内容 | 量级 |
|---|---|---|
| Rust 桥接 | 编译 idevice 为 xcframework，写 FFI 层 | 大，要配 Rust 交叉编译 |
| 配对流程 | RPPairing 导入 / iOS 27 六位码 | 中 |
| 隧道 | PacketTunnel 扩展，或依赖 LocalDevVPN | 中 |
| 接收端 | BLE/UDP 收帧 + 驱动坐标更新 | 小，复用现有 |
| UI | 配对引导、连接状态、注入开关 | 中 |

**最快路径：不自己写 Rust，直接复用 WrapPin 的 `WrapPinPairingFFI.xcframework`。**
但许可证不允许（见下）。

---

## 三、四个硬门槛（必须决策）

### 门槛 1：必须开「开发者模式」

设置 → 隐私与安全性 → 开发者模式 → 开启 → 重启设备。

这不是可选项，`simulatelocation` 服务只在开发者模式下可用。

**影响**：普通用户看到"开发者模式"会犹豫。需要在 App 里做好引导。

### 门槛 2：必须完成本机配对

| iOS 版本 | 配对方式 |
|---|---|
| iOS 27+ | 设置里输入 6 位码，设备上完成 |
| iOS 18–26 | **必须用电脑**跑 `idevice_pair` 生成 RPPairing 文件，再导入 |

**影响**：iOS 26 及以下的用户，没有电脑就装不了。这是最大的用户流失点。

### 门槛 3：必须有设备隧道

`simulatelocation` 是本机服务，但 iOS 沙盒不让 App 直接访问。
必须通过 VPN 隧道绕到 `10.7.0.1`。

两条路：

| 方案 | 要求 | 评价 |
|---|---|---|
| 内置 PacketTunnel 扩展 | **需要付费 Apple 开发者账号**（$99/年）+ Packet Tunnel entitlement | 体验最好，一键连接 |
| 依赖 LocalDevVPN | 用户自己从 App Store 装一个第三方 App | 免费，但多一步，且国区商店没有 |

WrapPin 两个版本都提供了。README 明确写：

> 隧道版主 App 和扩展都需要带 Packet Tunnel 权限的签名配置，**免费账号无法签名**。

**影响**：如果用免费签名分发，只能走 LocalDevVPN 方案，用户体验会打折。

### 门槛 4：许可证（这条最要紧）

| 代码 | 许可 | 能否商用 |
|---|---|---|
| WrapPin 本体 | **PolyForm Noncommercial 1.0.0** | ❌ **不能** |
| idevice 库 | MIT | ✅ 能 |

PolyForm 的原文：

> Any noncommercial purpose is a permitted purpose.
> Commercial use is not granted by the PolyForm Noncommercial licence.

**所以：**

- ❌ 不能直接拷 WrapPin 的代码 / xcframework 进你的项目（如果项目有任何商业性质）
- ✅ 可以基于 **idevice（MIT）自己写**，思路不受限，实现独立

GNSS Link 目前是免费开源的，但**有激活码机制**。如果激活码是收费的，那就是商业用途，WrapPin 的代码一行都不能碰。

---

## 四、三个可选方案

### 方案 A：独立"注入端"App（推荐）

不做进主 App，单独出一个 `GNSSLink Inject`。

| 优点 | 缺点 |
|---|---|
| 主 App 保持轻量，普通用户无感 | 用户要装两个 App |
| 门槛高的功能隔离，不影响主流程 | 配对、隧道要各做一遍 |
| 许可证风险可控（自己基于 idevice 写） | |

**适用**：只有少数 iPad 用户需要注入功能。

### 方案 B：主 App 内置，可选开关

在接收端页加一个"注入到系统定位"开关，关着的时候完全不碰这些依赖。

| 优点 | 缺点 |
|---|---|
| 一个 App 搞定 | 主 App 要带 Rust 桥接和隧道扩展，体积变大 |
| 体验最连贯 | 签名要求提高，可能影响所有用户的安装 |

**适用**：你确定大部分用户都是 iPad 场景。

### 方案 C：不注入，改用 Web 地图

接收端起 HTTP 服务，浏览器里画蓝点。

| 优点 | 缺点 |
|---|---|
| 零门槛，不用开发者模式、不用配对、不用隧道 | 只能用浏览器看，系统地图 App 不认 |
| 上架 App Store 都没问题 | 导航体验差（没有语音、没有实时路况） |
| 一天就能做完 | |

**适用**：只想看位置，不需要真正的导航。

---

## 五、我的建议

**先做方案 C，同时评估方案 A。**

理由：

1. 方案 C 一天能交付，立刻验证"iPad 上看位置"这个核心需求是否被满足。
2. 如果 C 够用，就不用碰开发者模式、配对、隧道这一堆麻烦，用户门槛低得多。
3. 如果 C 不够（必须用高德/百度原生导航），再做方案 A。

**方案 A 的关键决策点，需要你回答：**

| 问题 | 影响 |
|---|---|
| 激活码是否收费？ | 收费 → 不能碰 WrapPin 代码，必须基于 idevice 重写 |
| 有没有付费 Apple 开发者账号（$99/年）？ | 有 → 可以做内置隧道，体验好；没有 → 只能依赖 LocalDevVPN |
| 目标用户 iOS 版本分布？ | 大量 iOS 18–26 → 必须用电脑配对，流失严重 |

---

## 六、如果要做方案 A，实现路线

### 6.1 最小可行版本

```
1. 编译 idevice 为 xcframework
   - 加 target: aarch64-apple-ios
   - cargo build --release --target aarch64-apple-ios
   - 用 xcodebuild -create-xcframework 打包

2. 写 FFI 层（约 200 行 Rust）
   - 复用 WrapPin 的 FFI 设计思路（函数签名是公开的，思路不受许可限制）
   - 导出：session_create / session_run / session_update / session_cancel / session_destroy

3. 配对模块
   - iOS 27+: 调 remote pairing，拿 6 位码显示给用户
   - iOS 18-26: 文件导入 + 校验

4. 隧道
   - 有付费账号：写 PacketTunnelProvider，反射 10.7.0.1 的包
   - 无付费账号：检测 LocalDevVPN 是否在跑，引导用户打开

5. 接收端
   - BLE/UDP 收 LOC 帧
   - 每帧调 session_update(lat, lon)
   - 停止时调 clear 恢复真实位置
```

### 6.2 关键代码位置

| 功能 | 参考 |
|---|---|
| 定位服务协议 | `idevice/src/services/simulate_location.rs`（40 行） |
| FFI 设计 | WrapPin `Native/WrapPinPairingFFI/include/wrappin_pairing.h` |
| 隧道反射 | WrapPin `WrapPinTunnel/PacketTunnelProvider.swift`（79 行） |
| 配对 | WrapPin `WrapPin/Services/Pairing/` |

**协议和隧道这两块是纯技术，可以自己实现，不受许可证约束。**
FFI 的接口设计属于"思想"，也不受版权保护。只有具体的代码文本不能抄。

---

## 七、风险清单

| 风险 | 说明 | 应对 |
|---|---|---|
| iOS 版本升级失效 | 苹果随时可能改 remote pairing 协议 | 关注 idevice 更新，做降级提示 |
| 免费签名 7 天过期 | 用户每 7 天要重签 | 引导用 SideStore 续签 |
| 和其他 VPN 冲突 | 隧道会占用系统 VPN 位 | 检测并提示用户关闭其他代理 |
| 部分 App 不认模拟位置 | 高德/百度可能做额外校验 | 实测，做兼容性说明 |
| App Store 上架不可能 | 需要开发者模式和特殊 entitlement | 只能侧载分发，和现在一致 |
| 国区无法下载 LocalDevVPN | App Store 国区没有 | 引导换区，或做内置隧道版 |

---

## 八、一句话总结

**能做到，原理是苹果的开发者定位模拟服务，不是劫持。**
**但门槛很高：开发者模式 + 本机配对 + 设备隧道，三者缺一不可。**
**许可证上，WrapPin 本体不能商用，idevice 可以。**

先做 Web 地图方案验证需求，再决定要不要投入做注入端。

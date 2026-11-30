# 给 iOS 开发：安卓 → iOS 定位传输对接说明

> 对应 Android 版本：1.3.12（versionCode 30）
> 对应 iOS 版本：1.3.0（`LinkReceiver.swift` 已存在）
> 本文只描述**对接事实与联调要求**，不要求改 iOS 代码。若联调发现问题再按第 5 节定位。

---

## 1. 结论先说

iOS 1.3.0 已经实现了接收端（`LinkReceiver.swift`，支持 `udp` 与 `ble` 两种模式），
UUID、分片格式、特征值定义与安卓侧**完全一致**，所以这次安卓只补了"主动连接"这一半，iOS 理论上不需要改代码，只需要联调确认。

之前缺的是：安卓作为**发送端**时只有 UDP 和经典蓝牙 RFCOMM 两条路。
RFCOMM 的 iOS 侧没有公开 API，所以安卓发不出去。现在安卓新增了 BLE 主动连接（`BleClient.kt`），角色正好对上 iOS 的 `LinkReceiver`。

## 2. 角色分工（关键，别搞反）

BLE 必须一端是 peripheral（广播方），另一端是 central（连接方）。

| 场景 | iOS 角色 | Android 角色 |
|---|---|---|
| iOS 发送 → 安卓接收 | central（`BleLink.swift`） | peripheral（`BleServer.kt`） |
| **安卓发送 → iOS 接收** | **peripheral（`LinkReceiver.swift`）** | **central（`BleClient.kt`，本次新增）** |

固定约定：**iOS 的 `LinkReceiver` 永远广播，安卓的发送端永远主动扫描连接。**
这样安卓两端设备（发送/接收）的角色也一致：安卓接收端广播、安卓发送端连接。

## 3. 安卓侧实现细节（供你核对 iOS 是否匹配）

| 项 | Android 行为 |
|---|---|
| 服务 UUID | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a02` |
| 下行 UUID（安卓写） | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a03`，写入类型 `WRITE_TYPE_NO_RESPONSE` |
| 上行 UUID（安卓订阅） | `6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a04`，订阅 notify |
| 扫描过滤 | `ScanFilter.setServiceUuid(服务 UUID)`，只认广播里带该 UUID 的设备 |
| MTU | 连接后主动 `requestMtu(185)` |
| 单片业务字节 | `mtu - 3 - 3`（ATT 头 + 3 字节分片头），MTU 未协商时按 17 字节 |
| 分片头 | `[frameId][index][total]`，1 字节各一个，然后才是 JSON |
| 发送间隔 | 每片之间让出 20ms，避免把控制器缓冲打爆 |
| 断开重连 | 3 秒后重新扫描，20 秒没扫到就重扫一轮 |
| 帧内容 | 与 UDP 完全相同的 JSON：`{"v":1,"t":"LOC","sid":"8888","seq":12,"lat":...,"lon":...,...}` |

iOS 侧对应的定义在 `LinkReceiver.swift:59-63`（UUID 与 `headerLength = 3`）、
`LinkReceiver.swift:223-245`（`buildService`，downlink 是 `.writeWithoutResponse + .write`，uplink 是 `.notify`）、
`LinkReceiver.swift:447-470`（分片重组）。这三处与上表一致。

## 4. 局域网 UDP 方向

现状：安卓发送端的 UDP 发送早已存在（端口 7007），iOS 的 `LinkReceiver` 也有 `udp` 模式，理论上可以直接用。

需要你确认两点：

1. **iOS 接收端监听的端口**：`LinkReceiver.start(mode:port:sid:)` 传入的 `port` 是否就是界面上的"端口"字段（默认 7007）？安卓默认发往 7007。
2. **安卓端的发现报文**：安卓 1.3.9 起会额外发 `t:"WHO"` / `t:"FIND"` / `t:"SEND"` 这类发现报文。iOS 的 `parse` 只处理 `LOC / ACK / BEAT / HERE / BYE`，收到不认识的类型忽略即可，**不需要兼容**，但请确认收到未知 `t` 不会触发断线或报错。

## 5. 联调步骤与验收标准

### 第一步：不接 iOS，先验证安卓广播/连接本身

用 **nRF Connect** 连 iOS 设备（或任意一台跑接收端的安卓），确认安卓作为 central 的行为正常：
- 扫描能看到目标设备
- 连接后 `...9a03` 显示 WRITE NO RESPONSE、`...9a04` 显示 NOTIFY
- 安卓日志出现「蓝牙已连接：xxx」

### 第二步：iOS 接收端 + 安卓发送端

1. iOS 切到 **接收端**，模式选 **蓝牙**，点开始（应看到「蓝牙广播已开启，等待发送端连接」）
2. 安卓切到 **发送端**，传输方式选 **通用蓝牙**，点开始
3. 预期：
   - iOS 出现「某设备已连接」
   - 安卓日志出现「蓝牙已连接：iOS 设备名」
   - iOS 的帧数开始增长，坐标跟着动
4. 若 iOS 的 `LocationInjector` 生效，导航 App 里的蓝点应跟随

### 验收清单

- [ ] iOS 接收端 BLE 模式能扫到、能被安卓连上
- [ ] 安卓日志出现「蓝牙已连接」
- [ ] iOS 帧数（`frameCount`）持续增长，不是停在 1
- [ ] 安卓侧不出现「N 秒没有定位帧」
- [ ] UDP 模式同样可用：安卓发 7007，iOS 收到
- [ ] 安卓 ↔ 安卓（RFCOMM）仍正常，不受影响
- [ ] iOS 发送 → 安卓接收仍正常，不受影响

## 6. 如果联调不通，按这个顺序排查

| 现象 | 可能的侧 | 检查点 |
|---|---|---|
| 安卓扫不到 iOS 设备 | iOS | `LinkReceiver.startAdvertising` 是否真的执行；`CBAdvertisementDataServiceUUIDsKey` 是否带上服务 UUID（iOS 在后台时广播包会被裁剪，必须保持 App 在前台） |
| 连上立刻断开 | iOS | peripheral 是否实现了 `peripheralManager(_:didReceiveWriteRequests:)` 并正确响应；`CBMutableCharacteristic` 的 permissions 是否为 `.writeable` |
| 安卓日志「对端缺少下行特征值」 | iOS | `buildService()` 里 characteristics 是否同时包含 `...9a03` 与 `...9a04` |
| 安卓「已连接」但 iOS 帧数不涨 | 双方 | 分片头是否为 3 字节；iOS 的 `handlePacket` 是否从第 4 字节开始切；`total` 是否与实际片数一致 |
| iOS 帧数涨但位置不动 | iOS | `receiver.onFrame` 是否把 frame 交给 `LocationInjector.update(lat:lon:)` |
| 大帧收不到、小帧能收到 | 安卓 | MTU 是否协商成功（安卓日志有「MTU=185，单片业务上限 179」）；若看到 `MTU=23` 说明协商失败，会退化成 17 字节/片 |
| iOS 收到 `BYE` | 双方 | 房间码（`sid`）不一致。安卓默认 `8888`，两端必须相同 |

## 7. 两个已知历史问题（不是本次引入，供参考）

这两条是我们上一轮排查 iOS 作为**发送端**时发现的，如果之后要修可以一起处理：

1. `BleLink.swift:251` 的 `pending = fragment(...)` 是整帧覆盖，上一帧没发完的分片会被新帧顶掉，低 MTU 或信号弱时会导致对方永远拼不出完整帧。
2. `BleLink.swift:338-341` 收到 `BEAT` 只累加计数，不补发；安卓侧发起的"请求补发"实际无效。

安卓侧已经在 1.3.11 把静默提示改成按真实原因说明，不再谎报补发。

---

有任何与代码不一致的地方以代码为准。安卓侧的实现在 `gnss-link` 仓库
`gpslink/app/src/main/java/top/wxip/gpslink/transport/BleClient.kt`（约 330 行），协议常量在 `core/Protocol.kt`。

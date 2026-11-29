# 给 Android 开发者：为 GNSS Link 增加 BLE 接收能力

> 目标：让 iOS 版（以及未来的其他 BLE 客户端）能把定位帧发到 Android 接收端。
> 现有 RFCOMM 蓝牙通道保持不动，新增一条 BLE 通道，两条并存。
> 仓库：`github.com/zhaokelei/gnss-link`，当前版本 1.3.7（versionCode 25）。

---

## 1. 为什么必须改 Android，不能只改 iOS

Android 端现在的蓝牙用的是**经典蓝牙 RFCOMM**：

```kotlin
// transport/BtReceiver.kt:65
server = adapter.listenUsingRfcommWithServiceRecord(Protocol.BT_SERVICE_NAME, Protocol.BT_UUID)

// transport/BtSender.kt:71
s = device.createRfcommSocketToServiceRecord(Protocol.BT_UUID)
```

这两个 API 属于 Android 私有的串口模拟接口。**iOS 没有对应的公开 API**：

| 能力 | iOS | 说明 |
|---|---|---|
| BLE（CoreBluetooth） | 完全支持 | 只能走这条 |
| 经典蓝牙 SPP / RFCOMM | 无公开 API | Android 现在用的就是它 |
| ExternalAccessory 串口 | 仅 MFi 认证配件 | 车机不是 MFi 设备，拿不到 |

所以 iOS 端只能走 BLE。而 BLE 必须有一端做 **GATT server**，
Android 现有的 `BtReceiver` 是 RFCOMM 服务端，不是 GATT server，
iOS 连过去不会有任何响应，扫描也扫不到。

**结论：Android 必须新增一个 GATT server，RFCOMM 那套不用改。**

---

## 2. 需要新增的文件与改动点

| 文件 | 动作 | 说明 |
|---|---|---|
| `transport/BleServer.kt` | **新增** | GATT server + 广播 + 分片重组，核心工作量在这里 |
| `core/Protocol.kt` | 改 | 加 3 个 BLE UUID 常量 |
| `service/ReceiveService.kt` | 改 | 加 BLE 分支，与 UDP / RFCOMM 并列 |
| `AndroidManifest.xml` | 改 | 补蓝牙权限与 `neverForLocation` 标记 |
| `MainActivity.kt` | 改 | 接收模式的链路选择加一个「蓝牙 BLE」选项 |
| `assets/ui/` | 改 | 设置页多一个链路切换项（可选，见第 8 节） |

预计新增代码 250~300 行 Kotlin，不需要动现有传输层。

---

## 3. 协议定义（必须逐字对齐）

iOS 端已经按这套写死了（`GNSSLink/Core/BleLink.swift`），Android 端照抄即可。

### 3.1 UUID

```kotlin
// core/Protocol.kt 追加

/** BLE 服务 UUID。刻意复用 RFCOMM 那个 UUID 的主干，便于识别是同一产品 */
val BLE_SERVICE: UUID = UUID.fromString("6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a02")

/** 下行：iOS → Android，定位帧与心跳。Write Without Response */
val BLE_DOWNLINK: UUID = UUID.fromString("6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a03")

/** 上行：Android → iOS，ACK / BEAT。Notify */
val BLE_UPLINK: UUID = UUID.fromString("6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a04")

/** 广播里的本地名，iOS 扫描时作为兜底过滤条件 */
const val BLE_LOCAL_NAME = "GNSSLink"
```

**注意**：BLE 的 UUID 和 RFCOMM 的 UUID 是两套独立命名空间，复用同一个值不会冲突。

### 3.2 分片格式

BLE 默认单包有效载荷只有 20 字节（MTU 23 - 3 字节 ATT 头），
一帧 `LOC` JSON 约 200 字节，必须分片。

每包结构：

```
┌────────┬────────┬────────┬──────────────┐
│ frameId│ index  │ total  │   payload    │
│ 1 字节 │ 1 字节 │ 1 字节 │  剩余字节     │
└────────┴────────┴────────┴──────────────┘
```

| 字段 | 含义 |
|---|---|
| `frameId` | 帧序号，0~255 循环。用来区分不同帧的分片 |
| `index` | 本片在这一帧里的下标，从 0 开始 |
| `total` | 这一帧总共几片 |

- `total == 1` 时可以直接解析 payload，不用缓存。
- 收齐 `total` 片后按 `index` 顺序拼接，得到的字节流就是完整的 JSON。
- 拼好之后**走与 UDP 完全相同的解析路径**（`Protocol` 里的 `LOC` 处理），不要另写一套。

### 3.3 MTU 协商

iOS 连接后会调用 `maximumWriteValueLength(for: .withoutResponse)`，
典型值 182~185（MTU 185~188）。Android 端收到 `onMtuChanged` 后
记录 `mtu - 3` 作为单包上限，这个值会随请求自动协商，不需要手动指定。

**分片大小按对端声明的上限算，不要硬编码 20。** iOS 端就是这么做的：

```swift
let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
let chunk = max(1, limit - 3)
```

---

## 4. `BleServer.kt` 实现要点

### 4.1 整体结构

```kotlin
class BleServer(
    private val context: Context,
    private val sid: String,
    private val onLine: (String, (ByteArray) -> Boolean) -> Unit,  // 与 BtReceiver 同一签名
    private val onState: (connected: Boolean, desc: String) -> Unit
) {
    // 复用 ReceiveService 现有的 onLine 回调，
    // 这样 LOC 解析、房间码校验、模拟位置注入全都不用改
}
```

**关键设计：`onLine` 签名与 `BtReceiver` 完全一致。**
这样 `ReceiveService` 里只需要多一个 `when` 分支，
业务逻辑（解析 LOC、校验房间码、注入位置、回 ACK）全部复用，零改动。

### 4.2 打开 GATT server

```kotlin
private val serverCallback = object : BluetoothGattServerCallback() {

    override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
        if (newState == BluetoothProfile.STATE_CONNECTED) {
            onState(false, "蓝牙已连接，等待订阅…")
        } else {
            onState(false, "等待蓝牙连接…")
        }
    }

    override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
        // ATT 头占 3 字节，实际可写 mtu - 3
        packetLimit = mtu - 3
        Log.i(TAG, "MTU 协商为 $mtu，单包上限 $packetLimit")
    }

    override fun onDescriptorWriteRequest(
        device: BluetoothDevice, requestId: Int,
        descriptor: BluetoothGattDescriptor,
        preparedWrite: Boolean, responseNeeded: Boolean,
        offset: Int, value: ByteArray
    ) {
        // 客户端订阅 Notify 时写 CCCD，必须回成功，否则 iOS 收不到 ACK
        if (responseNeeded) {
            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }
        if (descriptor.uuid == CCCD_UUID) {
            notifyEnabled = value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
            onState(notifyEnabled, if (notifyEnabled) device.name ?: "已连接" else "等待订阅…")
        }
    }

    override fun onCharacteristicWriteRequest(
        device: BluetoothDevice, requestId: Int,
        characteristic: BluetoothGattCharacteristic,
        preparedWrite: Boolean, responseNeeded: Boolean,
        offset: Int, value: ByteArray
    ) {
        if (responseNeeded) {
            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }
        if (characteristic.uuid == Protocol.BLE_DOWNLINK) {
            handlePacket(value)
        }
    }
}
```

### 4.3 建服务与特征值

```kotlin
val service = BluetoothGattService(
    Protocol.BLE_SERVICE,
    BluetoothGattService.SERVICE_TYPE_PRIMARY
)

// 下行：Write Without Response，不需要读权限
val downlink = BluetoothGattCharacteristic(
    Protocol.BLE_DOWNLINK,
    BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
    BluetoothGattCharacteristic.PERMISSION_WRITE
)

// 上行：Notify，需要客户端写 CCCD 来订阅
val uplink = BluetoothGattCharacteristic(
    Protocol.BLE_UPLINK,
    BluetoothGattCharacteristic.PROPERTY_NOTIFY,
    BluetoothGattCharacteristic.PERMISSION_READ
)
uplink.addDescriptor(BluetoothGattDescriptor(
    CCCD_UUID,
    BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
))

service.addCharacteristic(downlink)
service.addCharacteristic(uplink)

gattServer = adapter.getProfileProxy(
    context, object : ServiceListener {
        override fun onServiceConnected(profile: Int, proxy: BluetoothProfile) {
            gattServer = (proxy as BluetoothGattServer).also {
                it.addService(service)
            }
        }
        override fun onServiceDisconnected(profile: Int) {}
    },
    BluetoothProfile.GATT_SERVER
)
```

### 4.4 广播

```kotlin
val settings = AdvertiseSettings.Builder()
    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
    .setConnectable(true)
    .setTimeout(0)          // 0 = 永不超时
    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
    .build()

val data = AdvertiseData.Builder()
    .setIncludeDeviceName(false)   // 名字放 scanResponse 里，主包留给 UUID
    .addServiceUuid(ParcelUuid(Protocol.BLE_SERVICE))
    .build()

val scanResponse = AdvertiseData.Builder()
    .setIncludeDeviceName(true)
    .build()

advertiser.startAdvertising(settings, data, scanResponse, advertiseCallback)
```

**为什么 UUID 放主包、名字放 scanResponse**：
主广播包只有 31 字节，128 位 UUID 占 18 字节，名字再挤进去会超长被截断。
iOS 端扫描时优先认 UUID，名字只作兜底，所以名字放哪都能被发现。

### 4.5 分片重组

```kotlin
private val fragments = HashMap<Int, HashMap<Int, ByteArray>>()   // frameId -> index -> payload
private var packetLimit = 20

private fun handlePacket(packet: ByteArray) {
    if (packet.size <= 3) return

    val frameId = packet[0].toInt() and 0xFF
    val index = packet[1].toInt() and 0xFF
    val total = packet[2].toInt() and 0xFF
    val payload = packet.copyOfRange(3, packet.size)

    if (total == 1) {
        deliver(payload)
        return
    }

    val bucket = fragments.getOrPut(frameId) { HashMap() }
    bucket[index] = payload

    if (bucket.size < total) {
        // 只留最近 8 帧，丢片时不至于内存一直涨
        if (fragments.size > 8) fragments.clear()
        return
    }

    val joined = ByteArrayOutputStream()
    for (i in 0 until total) {
        val piece = bucket[i] ?: return
        joined.write(piece)
    }
    fragments.remove(frameId)
    deliver(joined.toByteArray())
}

private fun deliver(json: ByteArray) {
    val line = String(json, Charsets.UTF_8)
    if (line.isBlank()) return
    onLine(line) { reply -> notify(reply) }
}
```

### 4.6 回 ACK

```kotlin
fun notify(bytes: ByteArray): Boolean {
    val server = gattServer ?: return false
    val device = connectedDevice ?: return false
    val char = server.getService(Protocol.BLE_SERVICE)
        ?.getCharacteristic(Protocol.BLE_UPLINK) ?: return false
    if (!notifyEnabled) return false

    char.value = bytes
    return server.notifyCharacteristicChanged(device, char, false)
}
```

**注意**：上行 ACK 同样要分片。ACK 报文本身约 80 字节，
在 MTU 185 下能单包发完，但 MTU 没协商成功时（只剩 20 字节）必须拆。
建议上行也复用同一套分片函数。

---

## 5. `Protocol.kt` 改动

只在文件末尾追加第 3.1 节的 4 个常量，其它不动。

---

## 6. `ReceiveService.kt` 改动

现有结构是 UDP 和 RFCOMM 二选一（看 `Protocol` 里的链路枚举）。改成三选一：

```kotlin
private var bleServer: BleServer? = null

private fun startBle() {
    bleServer = BleServer(
        context = this,
        sid = currentSid,
        onLine = ::handleLine,      // 与 BtReceiver 完全同一个函数
        onState = ::onBtState       // 状态回调也复用
    ).also { it.start() }
}
```

**`handleLine` 里已经有房间码校验、LOC 解析、模拟位置注入、回 ACK 全套逻辑，
BLE 直接调用即可，不要复制一份。** 这是这次改动最重要的原则：
新增的只是"怎么收到字节"，"收到之后干什么"完全不动。

---

## 7. `AndroidManifest.xml` 改动

```xml
<!-- 现有：经典蓝牙 -->
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />

<!-- 新增：BLE 广播与连接 -->
<uses-permission android:name="android.permission.BLUETOOTH_ADVERTISE" />

<uses-feature android:name="android.hardware.bluetooth_le" android:required="false" />
```

**`neverForLocation` 必须加在 `BLUETOOTH_SCAN` 上。**
不加的话 Android 12+ 会额外要求定位权限才能扫描 BLE，
而我们的用途是传定位数据、不是探测位置，声明这个标记可以避免多余的权限弹窗。

Android 11 及以下（API ≤ 30）走旧权限模型，只需要：

```xml
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
```

（`ACCESS_FINE_LOCATION` 在 API ≤ 30 上是 BLE 扫描的硬性前置条件，绕不过。）

---

## 8. 界面改动

### 8.1 接收模式的链路选择

`MainActivity` 里现有的链路枚举加一项：

```kotlin
enum class LinkKind { UDP, RFCOMM, BLE }
```

设置页对应多一个选项。文案建议：

| 选项 | 说明文案 |
|---|---|
| 局域网 UDP | 同一个 Wi-Fi，延迟最低 |
| 蓝牙（安卓） | 经典蓝牙，只能和安卓互连 |
| 蓝牙（通用） | BLE，安卓和 iPhone 都能连 |

**这两条蓝牙不是重复功能，要跟用户讲清楚区别**：
RFCOMM 只能在 Android 之间用，BLE 才能让 iPhone 连进来。
如果只留一个，选 BLE；如果两个都留，界面上必须能区分。

### 8.2 状态展示

`onState` 回调里收到的描述文案，建议与 iOS 端对齐：

| 状态 | 文案 |
|---|---|
| 已开广播、无人连 | `等待蓝牙连接…` |
| 已连接未订阅 | `已连接，等待订阅…` |
| 已订阅 | `<设备名>` |

---

## 9. 联调步骤

iOS 端已经写好了，Android 改完之后按这个顺序验证：

### 9.1 不用 iOS 也能验（推荐先做）

装 **nRF Connect for Mobile**（Nordic 官方，免费）：

1. Android 端开 BLE 接收模式
2. nRF Connect 里扫描，应能看到 `GNSSLink`
3. 点 CONNECT，应能看到服务 `6f1d2c3a-...9a02`
4. 展开服务，应有两个特征值：
   - `...9a03`：Properties 显示 `WRITE NO RESPONSE`
   - `...9a04`：Properties 显示 `NOTIFY`
5. 点 `...9a04` 右侧的三个箭头图标，开启 Notify
6. 点 `...9a03` 的向上箭头，随便写一段测试 JSON，看 Android 端日志有没有收到

这一步通过，说明 GATT server 完全正确，iOS 端必然能连上。

### 9.2 用 iOS 联调

1. Android 开 BLE 接收
2. iOS 主界面切到「蓝牙」，点「蓝牙接收端」
3. 列表里应出现 `GNSSLink`，点选
4. iOS 日志出现 `BLE 链路已建立 · GNSSLink · 182 字节`
5. iOS 点「开始共享」，Android 端应立刻开始注入位置

### 9.3 用真实 LOC 帧测试

iOS 发出的一帧长这样（约 200 字节）：

```json
{"v":1,"t":"LOC","sid":"8888","seq":12,"lat":39.908692,"lon":116.397477,
 "alt":45.2,"acc":8.0,"spd":0.0,"brg":0.0,"vacc":3.0,"sacc":0.5,
 "bacc":0.0,"tms":1796000000000,"age":120}
```

MTU 185 下会切成 2 片：

```
第 1 片：[frameId=12][index=0][total=2] + 前 182 字节
第 2 片：[frameId=12][index=1][total=2] + 后 18 字节
```

Android 端拼好后应该是完整合法的 JSON，能直接丢给现有的 LOC 解析器。

---

## 10. 常见坑

| 现象 | 原因 | 解决 |
|---|---|---|
| iOS 扫不到设备 | 广播包里没带服务 UUID | `addServiceUuid()` 必须加在主广播包里 |
| iOS 连上后立刻断开 | 没实现 `onDescriptorWriteRequest` 回成功 | 订阅 CCCD 时必须 `sendResponse(..., GATT_SUCCESS, ...)` |
| iOS 收不到 ACK | 上行特征值没加 CCCD 描述符 | `uplink.addDescriptor(...)` 不能漏 |
| 帧解析失败 | 分片头被当成 JSON 的一部分 | 拼接时从第 4 字节开始，前 3 字节是头 |
| 一帧 200 字节只收到前 20 | 硬编码了单包 20 字节 | 按 `onMtuChanged` 拿到的 `mtu - 3` 动态算 |
| Android 12+ 扫描要定位权限 | `BLUETOOTH_SCAN` 没加 `neverForLocation` | 见第 7 节 |
| 广播 5 分钟后消失 | `setTimeout()` 设了值 | 传 `0` 表示永不超时 |
| 连接数上限只有 1 个 | 正常，BLE GATT server 默认单连接 | 够用，不需要改 |

---

## 11. 交付标准

改完之后应该满足：

- [ ] nRF Connect 能看到服务和两个特征值，属性正确
- [ ] nRF Connect 手动写测试数据，Android 端日志能收到
- [ ] iOS 端能扫描到、能连接、能收到 ACK（RTT 有数值）
- [ ] iOS 点开始共享，Android 端能正常注入位置，车机上蓝点移动
- [ ] 原有 RFCOMM 蓝牙通道不受影响，Android 之间互连仍正常
- [ ] 原有 UDP 通道不受影响
- [ ] 断线后 iOS 端 3 秒内自动重连（iOS 端已实现，Android 端保持广播即可）

---

## 12. 参考资料

- iOS 端实现（已完成）：`gnss-link-ios/GNSSLink/Core/BleLink.swift`
- 现有 RFCOMM 实现：`transport/BtSender.kt`、`transport/BtReceiver.kt`
- 协议常量：`core/Protocol.kt`
- Android BLE 官方文档：https://developer.android.com/develop/connectivity/bluetooth/ble/ble-overview

# LUMIX Lab 3.1.0 BLE 握手、定位与时钟同步协议规范（静态证据 + DC-S9 FW 2.01 实测）

> 静态样本来源：`references/lumix-lab/Panasonic LUMIX Lab_3.1.0.apk`（`classes2.dex`，通过 `jadx` 反编译，关键类保留在本地 `references/lumix-lab/decompiled/`）。
>
> 真机实测样本：**Panasonic LUMIX DC-S9（FW 2.01）+ iPhone（iOS CoreBluetooth）**。下文中凡标注“实测”的内容均来自真机诊断日志与实拍照片 EXIF 验证。

---

## 1. BLE 广播与主服务

- **广播过滤服务 UUID**（见 `H5/j.java:342`，仅出现在广播包中用于低功耗扫描过滤）：
  - `054ac620-3214-11e6-ac0d-0002a5d5c51b`
- **GATT 主服务 UUID**（见 `H5/d.java:929`，连接后 `discoverServices` 必须发现此服务，以下所有 Characteristic 均归属该服务）：
  - `1fe71b85-8344-4e6a-bf1a-ac7acdb3f8af`
- **厂商广播数据**（见 `H5/g.java` + DC-S9 实测 `3A 00 03 3E 05 F9 E3 FE`）：
  - 松下 Company ID：`0x003A`（小端字节 `3A 00`，十进制 `58`）；
  - 6 字节载荷中首字节 `0x03` 表示相机处于蓝牙待配对界面，`0x00` 表示常规广播；
  - 载荷后 4 字节（如 `05 F9 E3 FE`）为稳定设备地址标识（`addressToken`），可用于在相机重启切换 BLE 随机地址（RPA）后自动认回同一台相机。
- **Local Name 清洗规则**（见 `H5/g.java` + DC-S9 实测）：
  - 相机广播的 Local Name 末尾常附带 `0x0A ('\n') + 1 字节状态/机型码`（如 `"S9-FA7843\n..."`），展示前需剥离末尾 2 字节。
- **SMP 绑定与 iOS `AccessorySetupKit` 实测结论**：
  - DC-S9（FW 2.01）**不支持 BLE SMP Bonding**（`LUMIX Lab` Android 侧亦无 `createBond()`），且重启后会轮换 BLE 随机地址（RPA）。
  - 实测 iOS `AccessorySetupKit` 无论是否开启 `.bluetoothPairingLE` 均无法与 S9 建立 GATT 连接（开启返回 `ASErrorDomain 150`，关闭则授权后沙箱内 `connect` 与 `scan` 均无回调）。iOS 端应使用标准 `CoreBluetooth`（与官方 `LUMIX Lab` iOS 版一致）。

---

## 2. 核心 Characteristic UUID 清单（见 `H5/a.java`、`H5/d.java`）

### 2.1 身份识别与初始化握手

| 名称 | UUID | 方向 / 用途 |
| --- | --- | --- |
| `INITIAL_INFORM` | `239c7203-922f-43e9-bdf1-6d1fedf6f43f` | Read：读取 4 字节 XOR 密钥（`key[0..3]`） |
| `APP_UUID` | `bff12e7f-5944-4eb6-a90f-48d8786157ea` | Write：写入加密后的 16 字节客户端 UUID |
| `APP_INFO` | `ed8b1352-5aa7-4155-b7c9-521292dd1932` | Write：写入 32 字节零填充 ASCII 字符串 `"LUMIX LUT Creators APP <ver>"` |
| `FRIENDLY_NAME` | `05a797b6-9c2f-4d18-99a7-fa61a3880bfe` | Write：写入加密后的设备友好名（如 `"iPhone"`） |
| `ACTION_MODE` | `7644371c-1ddc-4b16-832f-f07c322e311b` | Write：动作模式控制 |
| `ACTION_MODE_RESULT` | `6c875728-7636-425e-818a-f1d93a39e075` | Notify：动作模式/配对结果通知 |

### 2.2 定位同步（GPS）

| 名称 | UUID | 方向 / 属性（DC-S9 FW 2.01 实测） | 用途 |
| --- | --- | --- | --- |
| `GPS_ACTION_NOTIFICATION` | `437e6512-321a-4a94-9281-fab1bff49a91` | **Notify (`N`)**（相机 → 手机） | 相机主动通知定位状态变化或请求刷新 |
| `GPS_ACTION_START_CMD` | `c289b6a4-b9ee-49ab-ab06-7099bb5edaa8` | **Write (`W`)**（手机 → 相机；详见下方说明） | 开关相机端定位同步（`0x01` 开 / `0x02` 关） |
| `GPS_INFORMATION` | `565b4253-8bac-46ae-8c5d-ec6f94fc8714` | **Write (`W`)**（手机 → 相机；详见下方说明） | 写入 16 字节小端序定位数据 |

> **iOS 重要实测差异（请勿按 Android 反编译硬编码 `.withoutResponse`）**：
> - Android 版 `LUMIX Lab` 在 `H5/j.java` 与 `C1768k2.java:827` 中调用了 `setWriteType(1)`（`WRITE_TYPE_NO_RESPONSE`），但 **DC-S9 FW 2.01 真实 GATT 属性为 `GPS_INFO=W, GPS_CMD=W, GPS_NOTIFY=N, TIME_INFO=W`，并未声明 `WriteWithoutResponse`（`WNR`）**。
> - **iOS CoreBluetooth 严格校验特征属性位**：对只有 `.write`（无 `.writeWithoutResponse`）的特征强制调用 `.withoutResponse` 会被系统静默丢弃（导致相机 GPS 图标不亮、照片无 EXIF）。
> - 使用 `.withResponse` 时，S9 会在约 **60 ms** 内返回 ATT Write Response，相机 GPS 图标正常点亮且照片 EXIF 写入成功。iOS 实现应根据特征属性选择写入方式并优先 `.withResponse`（仅在某机型只声明 `.writeWithoutResponse` 时回退）。

### 2.3 时钟同步（可选附带）

| 名称 | UUID | 方向 / 属性 | 用途 |
| --- | --- | --- | --- |
| `TIME_INFORMATION` | `39a02c41-c6e3-4b73-a3ea-537f23f0085a` | Write | 写入 10 字节 UTC 时间 + 时区偏移 + 夏令时标记 |
| `TIME_ACTION_NOTIFICATION` | `289270d6-c07d-46de-bf70-70f5120234d1` | Notify | 时钟同步完成通知 |

### 2.4 相机信息（只读，用于 UI 展示与多机识别）

| 名称 | UUID | 编码 |
| --- | --- | --- |
| `CAMERA_MODEL_NAME` | `c623f9bd-beae-443b-b5e6-af4652b81343` | UTF-8 |
| `CAMERA_FM_VERSION` | `d2a2a363-16a4-43df-89f4-7817be9f0cde` | UTF-8 |
| `CAMERA_SERIAL_NUMBER` | `f665a6cb-aac8-4c58-9601-3534a72f47c1` | UTF-8 |

---

## 3. 连接与身份握手流程（见 `RunnableC1846s1` → `S1` → `C1698d2` → `C1688c2` → `C1708e2`）

1. **发现服务并开启通知**（`H5/d.java` `onServicesDiscovered`）：
   - 发现 GATT 主服务 `1fe71b85-8344-4e6a-bf1a-ac7acdb3f8af` 下的所有特征（DC-S9 实测共 38 个特征；注意不是广播 UUID `054ac620-...`）。
   - 对具有 Notify 属性的特征调用开启通知（至少包括 `GPS_ACTION_NOTIFICATION`、`TIME_ACTION_NOTIFICATION`、`ACTION_MODE_RESULT`）。
   - *DC-S9 FW 2.01 实测*：上述 3 个 Notify 特征缺少标准 CCCD（`0x2902`）描述符，CoreBluetooth 会回调 `The attribute could not be found.`；**不能将其视为致命错误**——跳过错误继续握手后，相机仍会正常推送 `GPS_ACTION_NOTIFICATION` 通知。
2. **读取 `INITIAL_INFORM`（`S1.java`）**：
   - 读出 4 字节密钥 `key[0..3]`。
3. **填充与异或编码算法（`C1768k2.d` & `C1768k2.e`）**：
   - **填充 `pad(raw)`**（`C1768k2.d`）：
     1. `zeroPad = (raw.count % 4 == 0) ? 0 : (4 - raw.count % 4)`
     2. `bodyLen = 1 + raw.count + zeroPad`
     3. `totalLen = bodyLen + ((bodyLen % 4 == 0) ? 0 : (4 - bodyLen % 4))`
     4. 分配长度 `totalLen` 的缓冲区并全部填 `0xFF`。
     5. `buf[0] = UInt8(raw.count)`，`buf[1 ..< 1+raw.count] = raw`，`buf[1+raw.count ..< 1+raw.count+zeroPad] = 0x00`。
     - *示例*：对 16 字节 `APP_UUID`，`zeroPad = 0`，`bodyLen = 17`，`totalLen = 20`，结果为 `[0x10, uuid[0..15], 0xFF, 0xFF, 0xFF]`。
   - **块反转 + 异或 `xorTransform(key, padded)`**（`C1768k2.e`）：
     - 按每 4 字节一组处理（`padded.count` 已是 4 的倍数）：
       ```text
       out[i + 0] = padded[i + 3] ^ key[0]
       out[i + 1] = padded[i + 2] ^ key[1]
       out[i + 2] = padded[i + 1] ^ key[2]
       out[i + 3] = padded[i + 0] ^ key[3]
       ```
4. **顺序写入身份信息**：
   - 写 `APP_UUID`（`C1698d2`）：持久化保存一份 16 字节客户端 UUID（32 位十六进制），经 `xorTransform(key, pad(uuid16))` 后以 `WriteWithResponse` 写入。
   - 写 `APP_INFO`（`C1688c2`）：ASCII `"LUMIX LUT Creators APP 3.1.0"`（或等效版本串）零填充至固定 32 字节，以 `WriteWithResponse` 写入。
   - 写 `FRIENDLY_NAME`（`C1708e2`）：ASCII 设备名（如 `"iPhone"`），按相同填充与 `xorTransform(key, padded)` 处理后以 `WriteWithResponse` 写入。

---

## 4. 定位同步状态机与报文格式

### 4.1 状态通知（`GPS_ACTION_NOTIFICATION`，见 `z5/A1.java`）

相机主动推送通知，解析 `value[0]`：
- `0x01`：相机进入 `GPS_ON` 状态，App 应立即启动/维持定位并向 `GPS_INFORMATION` 写入坐标。
- `0x02`：相机进入 `GPS_OFF` 状态，App 应停止定位更新。
- `0x03`：相机在 `GPS_ON` 期间请求刷新坐标（若当前已有新鲜坐标可直接重发，或触发一次定位更新）。

### 4.2 主动启停命令（`GPS_ACTION_START_CMD`，见 `C1766k0.java:88-96`、`C1768k2.java:616`）

App 向 `c289b6a4-b9ee-49ab-ab06-7099bb5edaa8` 写入 1 字节（iOS 按特征属性使用 `WriteWithResponse`）：
- `[0x01]`：开启相机端 GPS 接收（DC-S9 实测握手写完 `FRIENDLY_NAME` 后相机通常在 1–5 ms 内主动推送 `GPS_ACTION_NOTIFICATION = 0x01`，此时无需重复发 `[0x01]`；仅当相机未主动开启时作为兜底命令发送）
- `[0x02]`：关闭相机端 GPS 接收

### 4.3 16 字节定位数据报文（`GPS_INFORMATION`，见 `C1768k2.java:355-397`）

向 `565b4253-8bac-46ae-8c5d-ec6f94fc8714` 写入 **固定 16 字节（Little-Endian 小端序）**（DC-S9 FW 2.01 实测属性仅为 `Write`，iOS 必须使用 `WriteWithResponse`，单次往返确认约 60 ms）：

```text
Offset  Size  Type      Description
------  ----  --------  -------------------------------------------------------
0       4     Int32 LE  GPS Epoch seconds = Int32(unixTimestampSec - 315964800)
                        (1980-01-06T00:00:00Z = Unix 315964800)
4       4     Int32 LE  Latitude  * 10_000_000  (e.g. 31.230416 -> 312304160)
8       4     Int32 LE  Longitude * 10_000_000  (e.g. 121.473701 -> 1214737010)
12      2     Int16 LE  Altitude in meters (truncated to signed 16-bit integer)
14      1     UInt8     0x41 (65, ASCII 'A' = Active/Valid GPS fix)
15      1     UInt8     0x00 (Reserved / padding)
```

> 实机注意：
> - `C1768k2.s()` 使用的 `unixTimestampSec - 315964800` 未额外加 18 秒 GPS 闰秒；当前实现严格对齐 LUMIX Lab 官方公式，已验证 S9 照片可写入地理位置 EXIF，是否需要 18 秒闰秒微调可在对比 EXIF `GPSTimeStamp` 后确认。
> - `C1768k2` 与 `C1.java` 在连接期间还维持 **5 秒首次心跳 + 25 秒周期补发**（刷新当前时间戳），防止相机长时间静止未移动时丢失 GPS 锁定态；iOS 端已按同样周期实现。

---

## 5. 时钟同步报文格式（可选，`TIME_INFORMATION`，见 `C1768k2.java:315-353`）

向 `39a02c41-c6e3-4b73-a3ea-537f23f0085a` 写入 **10 字节**：

| 偏移 | 长度 | 含义 |
| --- | --- | --- |
| `0..1` | 2B | UTC 年份（2 字节大端十六进制，如 `2026` → `0x07, 0xEA`；具体需核对 `C0615v.b` 字节序） |
| `2` | 1B | UTC 月（`1..12`） |
| `3` | 1B | UTC 日（`1..31`） |
| `4` | 1B | UTC 时（`0..23`） |
| `5` | 1B | UTC 分（`0..59`） |
| `6` | 1B | UTC 秒（`0..59`） |
| `7..8` | 2B | 本地时区原始偏移（分钟，如 UTC+8 = `+480`；具体字节序需核对 `C0615v.b`） |
| `9` | 1B | 夏令时标志（`0x00` 非夏令时 / `0x01` 夏令时） |

> 注：时钟同步属于 P2 增强项，上线前需单独确认 `C0615v.b` 的大/小端字节顺序并在真机实测。

---

## 6. iOS 源码实现状态与测试向量（静态验证）

当前 `LumixGeo/Protocol/` 已实现握手、GPS 与时间报文编解码，`LumixGeo/Tests/LumixCodecTests.swift` 覆盖以下已知向量：

```text
# pad + XOR（key = 01 02 03 04，raw = 00..0F）
03 03 03 14 07 07 07 07 0B 0B 0B 03 0F 0F 0F 0F FE FD FC 0B

# GPS_INFORMATION
unix = 1796548110, lat = 31.230416, lon = 121.473701, alt = 12.9
8E E8 3F 58 20 62 9D 12 72 6A 67 48 0C 00 41 00

# TIME_INFORMATION（UTC+8）
07 EA 0C 06 09 08 1E 01 E0 00
```

时间报文的时区字段按 Android 侧 `TimeZone.getRawOffset()` 语义写入，即**不包含夏令时**的原始偏移；夏令时单独写入第 9 字节。例如 `America/New_York` 夏令时期间写入 `-300` 分钟并置 `daylightSaving = 1`。

### 已在 DC-S9（FW 2.01）真机验证项

- 广播 UUID（`054ac620-...`）与 GATT 主服务 UUID（`1fe71b85-...`，38 个特征）分离。
- `INITIAL_INFORM -> APP_UUID -> APP_INFO -> FRIENDLY_NAME` 异或握手闭环与相机信息读取（`DC-S9 · FW 2.01`）。
- 特征真实属性：`GPS_INFO=W, GPS_CMD=W, GPS_NOTIFY=N, TIME_INFO=W`；Notify 特征无 CCCD（`0x2902`）但仍正常推送 `GPS_ACTION_NOTIFICATION = 0x01`。
- `GPS_INFORMATION` 以 `.withResponse` 写入约 60 ms 确认，S9 屏幕 GPS 图标点亮，实拍照片 EXIF 包含地理坐标。
- `AP_STATE`（`dcba3a74-80bc-4919-8ef4-0c9f99cc20dd`，属性 `N`）：相机手动开启 Wi-Fi 进入连接/待配对态时推送 `0x01`，关机前推送 `0x05`；若 BLE 继续占用，其他 Wi-Fi 客户端发 `req_acc_e` 会收到 `err_others_requesting`。据此 iOS 端在收到 `AP_STATE = 0x01` 时自动断开 BLE 并让出 15 分钟。
- 关机断连（`GPS_ACTION_NOTIFICATION = 0x02` → 2 秒后断开）与重启轮换随机地址（RPA）后台自动认回重连均已通过真机实测。

### 仍待真机补充验证项

- EXIF `GPSTimeStamp` 是否存在 18 秒 GPS 闰秒偏差。
- 后台锁屏状态下的相机开机自动重连、Jetsam 冷启恢复及 1 小时待机零定位耗电实测。
- `TIME_INFORMATION` 字节序与相机对时结果。

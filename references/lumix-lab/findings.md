# LUMIX Lab 3.1.0 反编译结论汇总

> 证据等级标注：
> - **【静态】** 反编译代码可证（附类/方法位置）；
> - **【实测】** 真机日志或 EXIF 验证（附机型固件）；
> - **【推断】** 尚未证实，需真机确认。
>
> 产物位置：`references/lumix-lab/decompiled/`（完整 jadx 产物，约 13495 个 `.java`，已 gitignore）。
> 复现方式见 [`获取与分析状态.md`](获取与分析状态.md) 与仓库根目录 [`AGENTS.md`](../../AGENTS.md) 第 3 节。

---

## 1. 相册 / Wi-Fi 会话的断链检测机制

### 1.1 结论：Lumix Lab **没有任何 HTTP 轮询看门狗**

**【静态】** 断链完全由系统网络事件与 BLE 状态驱动，代码中不存在周期性 HTTP 探测。

| 触发源 | 处理逻辑 | 证据位置 |
| --- | --- | --- |
| 系统网络丢失 | `NetworkCallback.onLost` → 清 authToken、置 `WIFI_UNCONNECTED`、清空相册缓存 Map | `I5/b.java`、`z5/C3984s2.java` |
| 系统 Wi-Fi 关闭 | 广播 `WIFI_STATE_CHANGED`，`wifi_state == 3` 判定已关闭 | `z5/A2.java` |
| BLE 断开 | `MainActivity.f0()` → 断开网络绑定、清凭证、置 `WIFI_UNCONNECTED` | `MainActivity.java:184` |
| 网络不可用 | `NetworkCallback.onUnavailable` → 弹重连引导 | `z5/C3984s2.java` |
| 响应 401 | 清空 authToken（见 1.3） | `L5/g.java`、`h6/h.java:b()` |

排查方法（供参考）：搜 `postDelayed` / `scheduleAtFixedRate` / `ScheduledExecutor` / `Timer(` 后逐个确认，
命中的均为一次性超时、UI 动画或连接等待，**没有**周期性健康探测。

### 1.2 我方实现映射

- `LumixGeo/Services/CameraWiFiManager.swift`：`NWPathMonitor` 对应 `NetworkCallback.onLost`；
  BLE 断开回调对应 `MainActivity.f0()`。
- **禁止**再引入周期性 `media/gallery/count` 探测 —— 相机嵌入式 HTTPS 服务脆弱，
  额外请求会打断正在进行的批量下载。

### 1.3 401 处理

**【静态】** 任何响应返回 401 都立即清空 authToken，包含两种来源：

- HTTP 状态码 401：`h6/h.java` 的 `b(Throwable)`；
- body 内 `Header.ResponseCode == 401`：`L5/g.java` 等各接口回调。

**我方原先缺失该行为，已补**：`CameraHTTPSClient.performRequest` 与 `validate(header:)` 两处清 token，
避免后续请求带着失效 token 空转。

### 1.4 超时配置

**【静态】** `h6/h.java` 中所有客户端 connect / read / write 超时统一 15 秒，**无重试**：

- `h6/h.java:f()` / `i()` / `h()` / `d()` / `j()`：`q0Var.a(15L, SECONDS)` 等。
- 我方 `timeoutIntervalForRequest = 15` 与之一致。

### 1.5 相机 AP 拉起与等待

**【静态】** `CameraWifiConnectFragment.onViewCreated` 写 `ACTION_MODE` 后，
通过 LiveData 观察 `AP_STATE`；`F()` 中另有 30 秒兜底 `postDelayed`。

---

## 2. HTTPS 接口清单

**【静态】** `h6/InterfaceC2329a.java`（Retrofit）。相册相关：

| 端点 | 方法 | 说明 |
| --- | --- | --- |
| `auth` | POST | 鉴权，返回 `AuthToken` |
| `media/gallery/count` | POST | 条目总数（`C` 带 body / `c0` 空 body） |
| `media/gallery/info` | POST | 分页列表 |
| `media/gallery/thumbnail` | POST | 缩略图（`@Streaming`） |
| `media/gallery/current-sd` | POST | 切卡（见 3.1） |
| `media/burst/info` | POST | 连拍帧 |
| `media/image` | POST | 原图，支持 `Range`（`@Streaming`） |
| `remote/camcmd` | POST | 相机指令（如 `wifioff`） |

### 2.1 鉴权头格式

**【静态 + 实测】** `Authorization` 值带英文单引号包裹：`'Bearer <token>'`。
`h6/h.java` 另有无引号变体（`h6/e.java` 拦截器），我方保留 401 后自动切换一次重试。

---

## 2.2 缩略图请求的 `BurstId` 规则（关键）

**【静态】** `BurstId` **不能无条件透传**，必须按条目来源区分：

| 场景 | 请求 JSON 字段 | 证据位置 |
| --- | --- | --- |
| 相册网格缩略图 | 仅 `ImageId` + `ThumbnailCategory`（**无 `BurstId`**） | `f5/X.java` case 0 |
| 连拍组内帧缩略图 | `ImageId` + `ThumbnailCategory` + `BurstId` | `Y5/C1002d.java` case 2 |
| 大图预览（category 0） | 仅当 `BurstId != "-1"` 时才带 | `com/panasonic/jp/lumixlab/widget/L0.java:377` |

Bean 构造处同样印证：网格（`e5/C1782F.java`）**从不调用** `setBurstId`；
连拍组（`e5/C1854s.java:83`）才调用。预览用 `"-1"` 作为「无连拍」的哨兵值
（`L0.java:252`），请求前再判断是否省略。

**【实测】** 违反该规则会导致相机**卡到请求超时**而非报错：
2026-12-09 22:39 日志中「加载缩略图：The request timed out」即为此因。

**我方修复**：`thumbnailImage` / `loadPreviewImage` 新增 `isBurstFrame` 参数，
仅连拍组展开后的帧才携带 `BurstId`，相册网格条目一律省略。

---

## 2.3 `/auth` 请求字段格式（关键）

**【静态】** 请求体由 `AuthRequestBean`（`com/panasonic/jp/lumixlab/bean/AuthRequestBean.java`）构造，
三个字段都有精确格式要求：

| 字段 | 格式 | 证据 |
| --- | --- | --- |
| `AppInfo` | `"LUMIX LUT Creators APP" + " " + versionName`（如 `LUMIX LUT Creators APP 3.1.0`） | `AuthRequestBean` 构造器 + `C1559v.H()` |
| `Uuid` | **32 位无连字符**十六进制（`UUID.randomUUID().toString().replaceAll("-", "")`） | `C1559v.C0()`，其中 `DEFAULT_SERVICE_PATH = ""` |
| `FriendlyName` | `android.os.Build.MODEL`（机型，非用户自定义设备名） | `com/panasonic/jp/lumixlab/util/M.java:82` |

**【实测】** 传带连字符的 36 位 `UUID.uuidString` 会被相机以
`err_critical`（異常終了，`K5/C0661x0.java` 中 code `1`）拒绝，鉴权直接失败。

**我方修复**：鉴权前对 `clientUUID.uuidString` 去掉连字符；`FriendlyName` 改用 `UIDevice.current.model`。
`AppInfo` 经字节比对与 Lab 完全一致（28 字节）。

### 2.4 `/auth` 成功判定

**【静态】** `i6/p.java`：必须 `ResponseCode == 200` 且 `Data.AuthToken` 非空，否则视为失败；
`401` 时清空本地 authToken。

### 2.5 错误码含义表

**【静态】** `K5/C0661x0.java` / `K5/C0638l0.java`（code → 含义）：

| code | 标识 | 含义 |
| --- | --- | --- |
| 0 | `ok` | 正常终了 |
| 1 | `err_critical` | 异常终了（通用失败） |
| 2 | `err_param` | 参数非法 |
| 3 | `err_busy` | 资源使用中 |
| 4 | `err_retry` | 要求立即重发命令 |
| 5 | `err_non_support` | 不支持的命令 |
| 6 | `err_sysytem_error` | 相机系统错误（注意官方拼写有误） |
| 10 | `err_already_connected` | 已有其他设备连接 |
| 12 | `err_reject` | 命令被拒 |
| 17 | `err_db` | 内容 DB 未生成 |
| 18 | `err_others_requesting` | 其他终端正在请求连接 |
| 21 | `err_user_refused` | 用户操作拒绝 |
| 22 | `err_unsuitable_app` | App 版本不符 |
| 26 | `err_sdcard_access` | SD 访问中 |

排查鉴权失败时先对照此表，比只看 `Messages` 文本更快定位。

---

## 3. 存储卡槽

### 3.1 接口存在，但该机型无卡槽概念

**【静态】** `media/gallery/current-sd` 端点确实存在（`InterfaceC2329a.java:Q`），
`L5/g.java` 判定成功条件为 `ResponseCode == 200 && Data.Result == 0`；
返回体只有 `Result`，**不回传当前卡槽名**。

**【实测】** DC-S9 上切换 SD2 / SSD 后列表内容不随切换变化，切卡无效。

**结论**：相册不暴露任何卡槽切换入口，`CameraAlbumService.selectSD` 保持 private，
仅在会话初始化时固定调用一次。控制页"存储卡槽"展示的是 BLE 特征
`SD_CARD_SLOTS_INFO`（`H5/a.java` 映射 `d6bbd828-eb91-4b00-acfc-b2c5821ff0f7`）读回的硬件状态，
属事实展示而非切换能力。

---

## 4. BLE 协议（摘录，详见 `ble-gps-protocol.md`）

**【静态】** UUID→名称映射见 `H5/a.java`（含 `WIFI_PASSWORD`、`INITIAL_INFORM`、`APP_INFO`、
`FRIENDLY_NAME`、`APP_UUID`、`ACTION_MODE`、`AP_STATE`、`SD_CARD_SLOTS_INFO`、`GPS_INFORMATION` 等）。

**【实测】** DC-S9 FW 2.01：

- 不支持 BLE SMP Bonding，重启会轮换随机地址（RPA）；
- `AccessorySetupKit` 无法建立 GATT 连接（`ASErrorDomain 150`），必须用标准 `CoreBluetooth`；
- `AP_STATE = 0x01` 表示相机手动开启 Wi-Fi；此时 BLE 继续占用会导致其他 Wi-Fi 客户端
  `req_acc_e` 收到 `err_others_requesting`。

---

## 5. 结论变更记录

| 日期 | 原结论 | 新结论 | 依据 |
| --- | --- | --- | --- |
| 2026-12-09 | 相册需 8 秒周期性 `media/gallery/count` 探活 | **删除轮询**，改用 `NWPathMonitor` 系统事件 | 完整反编译确认 Lab 无任何 HTTP 轮询（见 1.1） |
| 2026-12-09 | 通信失败只需写 `lastError` | 新增 `linkLost` 态 + 重连入口 | 用户真机日志：相册失败后无断连提示、无重连口子 |
| 2026-12-09 | 判断取消只判 `CancellationError` | 必须同时判 `URLError(.cancelled)` | `URLSession` 取消抛的是后者，导致关闭预览被误记为通信失败 |
| 2026-12-09 | 401 无需特殊处理 | 401 必须清空 authToken | 对齐 `h6/h.java:b()` / `L5/g.java`（见 1.3） |
| 2026-12-09 | 缩略图请求可无条件透传 `item.burstID` | 只有连拍组内帧才带 `BurstId`，网格条目必须省略 | `f5/X.java` vs `Y5/C1002d.java`（见 2.2）；真机表现为请求卡到超时 |
| 2026-12-09 | 超时 / 5xx 视为断链 | 超时与 5xx 只算 busy，链路与鉴权均正常 | 真机日志 22:39：缩略图超时触发误判，整段相册会话被清空 |
| 2026-12-09 | 鉴权 UUID 直接传 `UUID.uuidString` | 必须为 32 位无连字符格式 | `C1559v.C0()`（见 2.3）；带连字符会被相机以 `err_critical` 拒绝 |
| 2026-12-09 | `FriendlyName` 用 `UIDevice.current.name` | 改用 `UIDevice.current.model`（对齐 `Build.MODEL`） | `util/M.java:82`；设备名可能含 emoji 等特殊字符 |

---

## 6. `/auth` 被 `err_critical` 拒绝的根因（2026-12-09 追查）

**现象**：beta.8 / beta.9 真机两次在 `/auth` 收到 `ResponseCode=400` + `Messages=err_critical`，
而 beta.7 同一台 DC-S9 成功两次。

**【静态】关键结论**：

1. **`err_critical` 对应错误码 `1`，不是 `400`**。Lab 的两张错误码表
   （`K5/C0661x0.java`、`K5/C0638l0.java`）只有 `0`–`28`，`1` = `異常終了 / err_critical`。
   相机返回的 `400` 不在码表内，说明这是相机对**该次请求**的特定拒绝，不能用码表反推原因。
2. **身份在 BLE 握手阶段就已登记**，`/auth` 只是同值回传：
   - `z5/RunnableC3983s1.java` → 握手链 `S1`（读 `INITIAL_INFORM`）→ `C3835d2`（写 `APP_UUID`）
     → `C3825c2`（写 `APP_INFO`）→ `C3845e2`（写 `FRIENDLY_NAME`）→ `C4033x1`；
   - 三者写入的值与 `/auth` body 完全同源：`APP_UUID` = `DATA_STORE_UUID`（`C1559v.C0()`，
     32 位无连字符）、`APP_INFO` = `"LUMIX LUT Creators APP " + versionName`、
     `FRIENDLY_NAME` = `Build.MODEL`（`util/M.java:82`）。
   - **因此 BLE 写入的身份与 `/auth` 回传的身份必须逐字节一致**。
3. **Lab 只在 `ACTION_MODE_RESULT == 1` 时才推进到「连热点 + `/auth`」**：
   - `z5/C3955p2.java`：`actionModeResult != 1` 直接 `return`，`== 1` 才置 `f17569b0 = true` 并 `O()`；
   - `decompiled-legacy/H5/d.java:94-101`：`ACTION_MODE_RESULT`（`6c875728-…`）的 `value[0]`
     存入 `r`（LiveData），`CameraWifiConnectFragment` 观察它决定是否继续。
   - `ACTION_MODE_RESULT` 与 `AP_STATE` 是**两个独立特征**，不能互相替代。

**【实测】真机日志对比（2026-12-09）**：

| 场景 | 是否出现 `相机动作模式结果：00` | `/auth` |
| --- | --- | --- |
| beta.7 20:41 | 有 | 成功 |
| beta.7 22:39 | 有 | 成功 |
| beta.8 23:17 | **无** | `err_critical` |
| beta.9 23:30 | **无** | `err_critical` |

**本次修复**：

- `LumixBLEConstants.clientFriendlyName` 成为身份名的**唯一来源**，
  BLE 握手写 `FRIENDLY_NAME` 与 `/auth` 的 `FriendlyName` 共用同一值
  （此前握手写 `UIDevice.current.name`、鉴权发 `UIDevice.current.model`，两者不一致）；
- BLE 层转发 `ACTION_MODE_RESULT` 通知（`didReceiveActionModeResult`），
  相册流程记录是否收到 `== 1`，缺失时写警告日志；
- `/auth` 被拒时把 `AppInfo` / `Uuid` / `FriendlyName` / `AuthToken` 空值一并写进诊断日志，
  下次可直接定位，无需再靠猜。

**遗留待验证**：修复后若仍报 `err_critical`，需用新日志确认
`Uuid` 位数、`FriendlyName` 与握手值是否一致，以及相机是否回 `ACTION_MODE_RESULT = 1`。

---

## 7. 身份字段一致后仍 `err_critical`：两个真正根因（2026-12-09）

beta.10 真机日志确认 `AppInfo` / `Uuid`（32 位）/ `FriendlyName=iPhone` 全部正确，
相机**仍然** `err_critical` —— 推翻第 6 节「身份字段不一致」是主因的判断。

**根因 A：鉴权失败后从不拆除相机侧会话（主因）**

- 我们的 `wifioff` 只在 `state == .ready` 时发送（`CameraWiFiManager.disconnect()`）；
- 鉴权失败走 `fail()`，此时 `state == .failed`，**既没发 `wifioff` 也没复位相机 AP**；
- 相机嵌入式 HTTPS 服务是单会话的：上一个 App 内会话没关干净时，
  下一次 `/auth` 直接被拒，表现为「重启 App / 重新连接都失败，直到相机重启」。
- **这与真机现象完全吻合**：beta.8、beta.9 各自失败后，后续尝试连续失败；
  而 23:18:38 出现过 `AP_STATE：05` 后相机断连（相机侧自行复位），之后 23:30 的尝试仍失败。

**根因 B：`ACTION_MODE` 写入类型与 Lab 不一致**

- Lab 强制 `setWriteType(1)` = `WRITE_TYPE_NO_RESPONSE`
  （`CameraWifiConnectFragment.java:490`）；
- 我们用 `.withResponse` 等待 ACK。相机不保证对该特征回 ACK，
  等待应答会与相机推送 `ACTION_MODE_RESULT` 通知的时序冲突，
  这解释了失败时日志里**完全没有** `相机动作模式结果：xx`。

**本次修复**

- `fail()` 新增 `releaseCameraAP(reason:)`：写 `ACTION_MODE = 0x00` 复位相机 AP，
  清理残留会话（鉴权失败时没有 token，发不了 `wifioff`）；
- `writeActionMode` 改为 `preferWithResponse: false`，对齐 Lab 的 NO_RESPONSE；
- 诊断日志导出头部新增版本号与构建号。

**结论修正**：第 6 节把「身份字段不一致」列为根因是**误判**，
该改动本身与 Lab 一致（应保留），但不是 `err_critical` 的原因。

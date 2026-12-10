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
| 2026-12-10 | `ACTION_MODE_RESULT == 1` 为成功放行门禁 | **`0x01` 为失败弹窗，`0x00` 为无错；实际由 `AP_STATE == 0x01` 触发入网** | `CameraWifiConnectFragment.java:320,539-579`、`z5/C3955p2.java:20-33` |
| 2026-12-10 | `/auth` 首次被拒即直接失败 | **首次无 `AuthToken` 时等待 5 秒重试一次** | `z5/C4024w2.java:92-138` → `z5/C4014v2.java` |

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

---

## 8. `ACTION_MODE_RESULT` 语义反转、`/auth` 5 秒重试与 23:52 日志版本核查（2026-12-10）

### 8.1 推翻第 6 节第 3 条对 `ACTION_MODE_RESULT` 的误读

**原结论错误点**：第 6 节第 3 条将 `z5/C3955p2.java` 中 `actionModeResult == 1` 触发 `O()` 误读为「收到 `1` 才继续连热点 + `/auth`」。

**【静态】实际代码语义**：

- `CameraWifiConnectFragment.java:309-322`：`O()` 弹出的是 **`ACTION_MODE_RESULT_FAILED_DIALOG_FRAGMENT`**（失败对话框），`f17569b0 = true` 是「动作模式失败」标志；
- `z5/C3955p2.java:20-33`：`actionModeResult != 1` 直接 `return`（不报错）；只有 `== 1` 才置 `f17569b0 = true` 并调 `O()` 中止；
- `CameraWifiConnectFragment.java:539-579`：真正驱动入网与 `/auth` 的是 `f31594p`（`AP_STATE == 1`），仅在 `!f17569b0`（未收到失败结果）且 `isWifiInfoReadComplete`（`f31588j`）为真时调用 `I()`；
- `decompiled-legacy/H5/d.java:76-117`：与【实测】beta.7 两次成功日志一致——成功时相机推送 `ACTION_MODE_RESULT = 0x00`（`相机动作模式结果：00`），`0x01` 才是失败。

### 8.2 Lab 在 `/auth` 首次无 `AuthToken` 时会等 5 秒重试一次

**【静态】** `z5/C4024w2.java:92-138` → `z5/C4014v2.java`：

- `RunnableC4034x2` 联网后立即发起第一次 `POST /auth`；
- 若相机返回 HTTP 200 但响应未含有效 `Data.AuthToken`（例如 `ResponseCode=400, Messages=err_critical`），`C4024w2.c()` 不写入 `f31901q.data`，`onComplete()` 走 `Thread.sleep(5000L)` 后**再发一次 `POST /auth`**（由 `C4014v2` 接管），并非首次拒绝即宣告失败。
- 我方此前首次收到 `err_critical` 即直接走 `fail()`。

### 8.3 `Uuid` 大小写与 `ACTION_MODE` 特征属性实测补充

- **【静态】** `C1559v.C0()`：`UUID.randomUUID().toString().replaceAll("-", "")` 输出**小写** 32 位十六进制字符串；Swift `UUID.uuidString` 为大写，鉴权请求已同步 `.lowercased()`。
- **【实测】** DC-S9（FW 2.01）诊断日志 `23:52:46.242` 实测 `ACTION_MODE` 的 CoreBluetooth 特征属性仅为 `W`（仅 `.write`，无 `.writeWithoutResponse`），因此 iOS 侧对 `ACTION_MODE` 只能以 `.withResponse` 写入。第 7 节推断「Android 用 NO_RESPONSE 才能收到 `ACTION_MODE_RESULT`」在 iOS CoreBluetooth 上无法绕过 `.write` 属性限制，需通过后续真机日志继续验证 `beta.11/12` 及本次修复后的 `ACTION_MODE_RESULT` 行为。

### 8.4 `beta.11` 新连接实测复核与 `fail()` 清理遗漏

- **【实测】** 用户补发的 `beta.11 (14)` 完整日志（`2026-12-10 00:47:14–00:47:32`，本地时间）显示：
  相机**全新建立 BLE 连接**并完成握手后，`ACTION_MODE` 特征属性仅声明 `W`（仅 `.write`），写入 `0x01` 后 `2296ms` 收到 `AP_STATE：01`，仍未收到 `ACTION_MODE_RESULT`；加入热点并探测到 `192.168.54.1` 后，首次 `POST /auth`（`AppInfo=LUMIX LUT Creators APP 3.1.0`、`Uuid` 32 位大写、`FriendlyName=iPhone`）仍被拒为 `ResponseCode=400 err_critical`，随后已正常执行 `ACTION_MODE=0x00` 复位。
  - 这证实问题**并不限于**「前次会话未关干净」：即使全新连接，首次 `/auth` 在我方未做 5 秒重试与小写 `Uuid` 时仍会触发 `err_critical`。
- **【静态】** 此外 `fail()` 此前未调用 `sessionManager.endInAppWiFiWorkflow` 也未移除 `NEHotspotConfiguration`，导致失败后工作流锁一直处于进行中并滞留热点配置（例如前一份 `23:52` 历史日志在失败 39 秒后收到 `AP_STATE：05` 仍被抑制自动让出）。

### 8.5 本次修复

- `CameraWiFiManager` 修正 `ACTION_MODE_RESULT` 语义：`0x00` 为成功，`0x01` 为失败并立即中止；
- `authenticateWithLabRetry` 对齐 `C4024w2.java`，首次业务拒绝后等待 5 秒重试一次 `/auth`；
- `/auth` 的 `Uuid` 改为小写 32 位以对齐 `C1559v.C0()`；
- `fail()` 与 `handleCameraLinkLost()` 补齐 `endInAppWiFiWorkflow` 与 `NEHotspotConfigurationManager.removeConfiguration`，`disconnect()` 在建链半途取消时同步复位相机 AP，同时将 `resumeAfterManualJoin` 纳入可取消的任务句柄；
- `LumixBLEManager` 特征探测摘要补充 `ACTION_MODE_RESULT`，便于下次直接确认其真实属性。

---

## 9. 相册浏览、连拍与原图下载链路完整对齐核查（2026-12-10）

基于对 LUMIX Lab 3.1.0 相册、连拍、原图下载及断链路径的反编译（含对 jadx 跳过方法 `i6/g.call`、`LlcService.f/p`、`BurstActivity.s` 的 `baksmali` 字节码核查），梳理关键协议与调度结论：

### 9.1 缩略图串行队列与翻页/下载互斥（重要）

- **【静态】** `CameraGalleryActivity.java:2353-2373`、`BurstActivity.java:159-175`：
  - 主相册与连拍页的缩略图均通过 `LinkedHashMap` + `Handler`（`what = 25`）**严格单路串行（每次仅 1 个 `media/gallery/thumbnail` 请求）**；单张回调 `x0()` / `d0()` 结束后才从队列摘除并派发下一张。
  - 在列表翻页加载（`f16746f1` / `f16706Q0`）或文件传输期间（`f16751k1` / `f16712W0`），`x0()` / `d0()` 直接 `return` **暂停后续缩略图请求**，待加载/下载完成后通过 `M0()` 恢复派发。
  - **【推断】** 相机嵌入式 HTTPS 服务对并发连接非常敏感，此前真机缩略图偶发超时与我方当前 4 路并发且不与翻页/下载互斥有关。

### 9.2 列表建链阶段重试策略与分页参数

- **【静态】** `CameraGalleryActivity.java:486-495, 2077, 2157, 2180`（`what = 28, 29`）：
  - `POST media/gallery/current-sd`（`C0`）与 `POST media/gallery/count`（`L0`）在遇到瞬时失败时均**最多重试 5 次、每次间隔 `1000ms`**；
  - `count` 分页默认 `pageSize = 50`（`L5/h.java:67-80`），从末尾倒序算起 `StartIndex = count - limit`。
- **【静态】** `BurstActivity.s()`（`baksmali` 核查）与 `BurstActivity.java:121-155`、`J5/f.java`：
  - 连拍展开以 `pageSize = 50` 从 `StartIndex = 0` 分页请求 `media/burst/info`（由 `BurstCount` 算 `pageCount`，滚动触底继续按页拉取）；
  - `BurstInfoResponseBean.DataBean.DataChild` 包含 `BurstId`、`Date`、`DateWithMs`、`Orientation`、`OriginalFileName`、`RawSize`、`Size`，其中 `Type` 定义在 `DataBean` 层（`BurstInfoResponseBean.java:33-69`）。

### 9.6 缩略图旋转方向与 `Orientation` 字段（2026-12-10）

- **【静态】** `e5/C1782F.java:75,89`、`L5/j.java:58-64`、`com/panasonic/jp/lumixlab/widget/G0.java:57`、`com/panasonic/jp/lumixlab/util/C1559v.java:2814-2829`：
  - `media/gallery/thumbnail` 返回的 JPEG 缩略图流本身常不含旋转 EXIF Orientation（或为 `1`），竖拍照片若只读取 JPEG 内嵌 EXIF 会显示为横图；
  - LUMIX Lab 在列表与预览解码缩略图后，显式读取 `media/gallery/info` / `media/burst/info` 响应中的 `Orientation`（`1→0°`、`3→180°`、`6→90°`、`8→270°`）通过 `Matrix.postRotate` 转正。
  - `GalleryInfoResponseBean.java:87` 同时下发 `Resolution`（如 `"6000x4000"`），结合 `Orientation ∈ 5...8` 交换宽高即可在缩略图到达前预知正立宽高比。

### 9.3 `RawSize`、`ImageSize` 与 `media/image` 分块下载协议

- **【静态】** `GalleryInfoResponseBean` 与 `ImageRequestBean.java:118-141`：
  - 复合格式（`RAW+JPEG`、`RAW+HEIF`）条目在列表/连拍元数据中同时携带 `Size`（JPEG/HEIF 体积）和 `RawSize`（RAW 体积）；
  - `ImageRequestBean.getUnNullSize()` 按目标下载类型动态取值：`type == 1`（RAW）取 `rawSize`，其余类型取 `size`。
- **【静态】** `i6/g` 与 `LlcService.f/p`（`baksmali` 核查 `LlcService.smali:1881-2250, 2433-3350`）以及 `h6/InterfaceC2329a.java:193-196`：
  - `POST media/image` 声明 `Content-Type: application/octet-stream`、`Accept: binary/octet-stream`（与 `media/gallery/thumbnail` 的 `Content-Type: application/json` 不同），请求体实为 JSON 字符串，包含 `ImageId`、`Type`、`ImageSize`，连拍文件附加 `BurstId`；
  - **压缩小图分支**：仅当 `Type == 2`（JPEG）且开启压缩开关时传 `ImageSize = 2`，且 **不带 `Range` 请求头** 直接整包下载；其余传 `ImageSize = 1`；
  - **分块条件与块大小**：Wi-Fi 模式下单块上限为 `0xffffff` 字节（16 MiB - 1，`bytes=<start>-<end>`），仅当目标预期大小 `>= 16 MiB`（`0x1000000`）或属于部分视频分辨率/大视频判断分支时启用 `Range` 分块；每块完成后**流式以 128 KiB 缓冲**写入本地文件（`OutputStream` `"wa"` 追加模式），多块之间固定 `Thread.sleep(500)` 毫秒退避让相机喘息。
  - **EXIF 方向兜底**：普通（非超过 16 MiB 分块、手选传输 `i15 == 2`）照片下载完成后，若 EXIF 缺方向标签而列表元数据 `Orientation ∈ 2..8`，会补写方向元数据。

### 9.4 `media/transfer/notify`、传输间隔与断链退出（反例核实）

- **【静态】** `LlcService.java:45-60, 560-640`、`z5/E0.java:25,38`、`z5/J0.java:25,38`：
  - **反例**：`POST media/transfer/notify`（`{"Value":"ok"|"ng"|"skip"|"cancel", "ImageId":...}`）**仅在 `i12 == 2`（相机主动自动传输 `z5/J0`）时发送**；手动相册多选下载（`z5/H0` → `z5/E0`）传入 `i12 == 0`，**不发送** `media/transfer/notify`，也不会在文件之间追加 1000ms/6000ms 的 `i12 == 2` 等待（仅在两次任务间隔不满 `1000ms` 时于 `i6/g` 开头等待 `1000ms`）。
- **【静态】** `z5/D.java:202-204, 373-390, 469-485`、`Z5/c.java`：
  - 正常断链时若 BLE 未连接或当前 Wi-Fi 已连接但无 BLE 护航，发送 `POST remote/camcmd`（`{"Command":"wifioff"}`）；若 BLE 在线，`D.java:480` 走相机状态切换 `n0((byte) 3)`。
  - 此外 `z5/C4024w2.java:38-49` 在联网 `/auth` 前会检测系统是否激活 VPN 传输（`NetworkCapabilities.TRANSPORT_VPN`）并弹窗提醒用户，否则 192.168.54.1 局域网请求易被 VPN 劫持。

### 9.5 `media/gallery/info` 与 `media/burst/info` 响应字段核对

- **【静态】** `GalleryInfoResponseBean.java:19-103`、`CameraGalleryActivity.java:536`、`h6/InterfaceC2329a.java`：
  - `DataList` 中文件名为 `OriginalFileName`，体积为 `Size` 与 `RawSize`；**不存在** `FileName`、`FileSize`、`BurstId`、`ThumbnailCategory` 字段。
  - 另含 `Orientation`、`DateWithMs`（格式 `yyyyMMddHHmmssSSS`，见 `CameraGalleryActivity.java:536` 与 `C1559v.java:160`）、`Resolution`、`PhotoStyle`、`RealTimeLutName`、`RealTimeLutName2`、`BitRate`、`HiresoMode`、`Synthesis`、`Time` 等元数据字段。
  - **反例**：相机 HTTPS 接口（`InterfaceC2329a.java`）**没有**独立的 EXIF / 镜头 / GPS 查询端点；详细 EXIF（镜头、焦距、ISO、光圈、快门、曝光补偿、GPS）仅存于图像文件本身，预览阶段可通过 `POST media/image` 携带 `Range` 头仅拉取文件头字节（如 128 KiB / RAW 256 KiB）解析。
- **【静态】** `BurstInfoResponseBean.java:22-70`、`com/panasonic/jp/lumixlab/util/E.java:73-100`：
  - 连拍帧数组位于 `Data.DataList`，其中每个元素包含 `BurstId`、`OriginalFileName`、`Size`、`RawSize`、`Date`、`DateWithMs`、`Orientation`，而 `Type` 位于上层 `Data.Type`；
  - 连拍元素自身**不声明** `ImageId` 字段，由客户端从父级连拍条目继承 `imageId` 与 `type`（`E.java:81-82`），并以 `BurstId` 唯一区分各帧。

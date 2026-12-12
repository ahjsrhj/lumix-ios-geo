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

**【静态】** `h6/h.java` 中不同客户端超时并不统一（均**无重试**）：

- `h6/h.java:f()` / `i()` / `d()` / `j()`（含 `l()` 使用的 `i()`）：connect / read / write 均为 **15 秒**；
- `h6/h.java:h()`（`:223-258`）及基于它构建的 `c()`（`:79-110`）：connect / read / write 均为 **5 秒**，`e6/C1888c.f()`（`remote/camcmd`，`:469`）走 `h6.h.c()` → **5 秒**；
- 我方相册默认 `timeoutIntervalForRequest = 15`，控制/监看短超时可对齐 `h()` 的 5 秒策略。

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
| 2026-12-11 | 主路径 `remote/start-stream` 请求体与端口分配为【静态】，证据 `f5/P2.smali` / `f5/Q2.smali` | **降级为【推断】**：`run()` jadx 完全失败，smali 产物已清理，行号不可复核 | `f5/P2.java:26-32`、`f5/Q2.java:26-36`；全仓库 `UDPPortNumber` 仅见 `f5/RunnableC2057r1.java:444`（见 10.2.1） |
| 2026-12-11 | 上条「降级为【推断】」 | **再次推翻：定向 baksmali 已复核，主路径请求体/端口分配/顺序均恢复为【静态】**：先 `stop-stream`，再 `start-stream`（`{"UDPPortNumber": ...}`），后 `get-lvport`，最后才 bind/connect 收流 | baksmali `Lf5/P2;` 的 startStream case、`Lf5/Q2;` 的收流 case（见 10.2.2） |
| 2026-12-11 | UDP 加密封装证据为 `ea/v`、`ha/f`（BouncyCastle provider）、`m6/a` | **`ea/v.java` 不存在；`m6/a` 实为丢包模拟器 `m6/C2807a.java`；`ha/f` 是 TLS 密钥调度**。改用 `ea/C1916k0.java:60,62`（DTLS 1.0/1.2 常量）与 `ea/y1.java:20-21` 作证据 | `ha/f.java:4`、`ga/a.java:4`、`m6/C2807a.java:21,24`（见 10.5） |
| 2026-12-11 | 帧重组「按 `seqno` / `dataflag` / `pts` 重组」 | **补三条遗漏分支**：直通包不重组；首片条件为 `seqno == 0`；丢包后回到「等首片」而非从新帧继续 | `RemoteShootingActivity.java:713-724,735-745,783-788`（见 10.6） |
| 2026-12-11 | 载荷长度 `totalsize - 32 - exheadersize`（字段表累加为 34） | **34 vs 32 是真实偏差**，Lab 两处硬编码 32；且载荷**从包尾截取**，与 `dataoffset` 无关 | `K5/Q0.java:207-221,396,401`、`RemoteShootingActivity.java:765`（见 10.6） |
| 2026-12-11 | 推翻上条「34 vs 32 真实偏差」，并补全分片完整帧截取分支 | **固定头就是 32 字节（偏移 0..31 到 `exheadersize`）**，`exheadertype`（偏移 32，2 字节）及后续遥测位于 `exheadersize` 扩展头内，`32 + exheadersize` 完全自洽；此外重组后完整帧（`totaldatasize != ffffffff`）走 `Q0.m()` 从包尾取 **`totaldatasize`** 字节，而非 `Q0.l()` 的 `totalsize - 32 - exheadersize` | `K5/Q0.java:209-221,395-426,886-938,1935-1939`、`RemoteShootingActivity.java:765`（见 10.6） |
| 2026-12-11 | 字节序与 `C0638l0` 错误码表标为「待真机确认」 | 均为【静态】已证实：多字节字段为 **Big-Endian**（`Q0.a()` 调 `C1559v.c()` 高位在前转 hex）；`K5/C0638l0.java:6-36` 已有完整 `0..28` 错误码表（即第 2.5 节） | `K5/Q0.java:345-353`、`C1559v.java:1380-1399`、`K5/C0638l0.java:6-36`（见 10.6、10.8） |
| 2026-12-11 | 用 `ea/C1916k0` 常量与 `ea/y1` 的 `28`/`92`（误称 DTLS 记录头）作为 DTLS 证据 | 纠正证据链：`ea/` 是打包的 BouncyCastle TLS 库，`y1` 的 `i10-28`/`i10-92` 是最小/最大 IP+UDP 头开销；**真正【静态】铁证**在业务类 `f5/C1985c3`（`RemoteShootingActivity`）与 `f5/C1974a2`（`RemotePhotostyleActivity`），均覆写 `o()` 返回 `DTLS 1.2..1.0`、`n()` 指定 `util/M.f17893C` 15 个标准证书套件（无 PSK）、`q()` 跳过服务端证书校验 | `f5/C1985c3.java:5-26`、`f5/C1974a2.java:5-26`、`f5/C1980b3.java:5-17`、`util/M.java:91`、`ea/y1.java:16-21`（见 10.5） |
| 2026-12-11 | 遥控拍摄页快门走 `remote/camctrl`；端口范围 `1235…2048` | 快门/录像实走 **`remote/camcmd`**（`"capture"`/`"capture_cancel"`/`"video_recstart"`/`"video_recstop"`），`remote/camctrl` 仅用于 `"pinch"`/`"touch"`；端口计数器到达 2048 回绕置回 `1234` 后立即发出，实际范围为 **`1234…2048`**（仅首次为 `1235`） | `e6/C1888c.java:464-500`、`f5/X2.java:33825-33877`、`f5/RunnableC2057r1.java:431-445`（见 10.2、10.3） |
| 2026-12-11 | `Q0.rotate` 是 `W0()` 画面旋转的依据 | **反例**：`Q0.j()`（`rotate` 的 getter）在全仓库没有调用点；`W0()` 的角度来自 `f16934G0.f7985b`，由传感器/UI 偏移更新，不是 `Q0.rotate` | `K5/Q0.java:387`、`K5/K0.java:82`、`f5/X2.java:658-660,863-865`、`RemoteShootingActivity.java:1618`（见 10.6） |
| 2026-12-11 | 推翻上条「`Q0.rotate` 无调用点」反例，并纠正「两路径端口计数器不同字段」 | `RemoteShootingActivity.Y0(K5.Q0)` 在 jadx 中 `Method not decompiled`（`:1991-1996`）；`baksmali` 证实 `Y0` 确实调用 `Q0.j()` 按 EXIF `3→180° / 6→90° / 8→270°` 写入 `K0.d (f7987d)`，再与传感器/UI 偏移 `f7986c` 相加模 360 写入 `f7985b` 供 `W0()` 绘制；另 smali 的 `util/v;->d:I` 就是 jadx 的 `C1559v.f18183d`，主路径与 Photo Style 共用同一静态计数器 | `baksmali` `RemoteShootingActivity.Y0`（`smali:9110-9195`）、`f5/X2.java:658,863`、`C1559v.java:17`（见 10.2.2、10.6） |
| 2026-12-12 | 「`ea/v.java` 不存在」且 `m6/C2807a` 仅调试组件 | **推翻**：jadx 因大小写冲突将 `ea.v` 重命名为 `ea/C1936v.java`（`:2-3`），其 `b(AbstractC1895a, m6.C2807a) -> ea.H` 即 BC `DTLSClientProtocol.createClient`，被 `f5/Q2.smali:137` 与 `f5/t1.smali:386` 实际调用（`m6/C2807a` 以 0% 丢包率挂在生产 `ea.y1` 之上）——此为 DTLS 收流最直接【静态】证据；另补充 `M.f17893C` 经 `ea.w1.I()` 运行时能力过滤，表内含 4 个 SHA-1 CBC 与 4 个 DHE_RSA 套件（无 DES/3DES） | `ea/C1936v.java:2-60`、`baksmali` `f5/Q2.smali:128-163` / `f5/t1.smali:360-386`、`ea/w1.java:1458-1551`（见 10.5） |
| 2026-12-12 | 「Photo Style 未前置 `stop-stream`」与「Lab 退出/暂停时调 `stop-stream`」 | **推翻**：`f5/RunnableC2057r1.java:416-420` 同样先调 `stop-stream` + `recmode`（失败 200ms 重试），两条路径启动序列完全一致；且 `e6/C1888c.j()` 全仓仅在启动前清理调用（3 处），`onPause`/`onDestroy` 均不调 `stop-stream` | `f5/RunnableC2057r1.java:416-420`、`RemoteShootingActivity.java:2726-2795`、`RemotePhotostyleActivity.java:622-633`（见 10.2、10.2.2） |
| 2026-12-12 | §1.4 称 `h6/h.java` 所有客户端超时统一 15 秒 | **纠正**：`h6/h.java:h()`（`:223-258`）及 `c()`（`:79-110`）实为 **5 秒**，`remote/camcmd`（`e6/C1888c.f():469`）走 `c()` → 5 秒；另补记两个 33ms `scheduleAtFixedRate` 均无 HTTP 轮询 | `h6/h.java:79-110,223-258`、`e6/C1888c.java:469`、`RemoteShootingActivity.java:2801`、`RemotePhotostyleActivity.java:639`（见 1.4、10.2） |
| 2026-12-12 | §10.2/10.3 称启动前「读/查 `recmode`」，且退出仅写 `onPause`/`onDestroy` 不调 `stop-stream`（漏记 finish 路径） | **推翻并补全**：①`recmode` 并非只读查询，而是 `POST remote/camcmd {"Command":"recmode"}` 模式切换命令（`e6/C1888c.f(token, "recmode")`，走 5 秒客户端 `h6.h.c()`）；②遥控拍摄与 Photo Style 的 **finish 退出路径**会先清指令队列并发送 `POST remote/camcmd {"Command":"playmode"}` 切回回放模式（调用链【静态】，对相册 `media/gallery/*` 的影响【推断】） | `f5/RunnableC2057r1.java:416-420`、`e6/C1888c.java:464-479`、`h6/InterfaceC2329a.java:140-142`、`z5/RunnableC3992t0.java:32,54`、`f5/K2.java:28`、`f5/F2.java:31-42`、`f5/D1.java:255`、`f5/E1.java:30-33`、`f5/D2.java:55`、`N6/c.java:83-97`（见 10.2、10.3） |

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

---

## 10. 控制页实时监看（Live View）可行性（2026-12-11）

### 10.1 结论

**【静态】可以做，但必须先连相机 Wi-Fi（相机 AP `192.168.54.1`）并完成 HTTPS 鉴权；纯 BLE 不支持实时画面。**

LUMIX Lab 的控制页把「控制」和「监看」放在同一条 Wi-Fi 会话上：

- 控制命令走 `remote/set-setting`、`remote/camctrl`（`"pinch"`/`"touch"` 变焦与触摸对焦）、`remote/camcmd`（`"recmode"`/`"playmode"` 模式切换，以及 `"capture"`/`"capture_cancel"`/`"video_recstart"`/`"video_recstop"` 快门与录像）；
- 监看先通过 HTTPS 申请 UDP 端口，再接收相机推送的 UDP 媒体包；
- BLE 只负责配对、拉起/关闭相机 AP、握手与状态遥测，不承载视频帧。

### 10.2 主路径：`RemoteShootingActivity`（遥控拍摄）

| 步骤 | 行为 | 证据位置 |
| --- | --- | --- |
| 1 | 连相机 AP，HTTPS 基址为 `https://192.168.54.1/` | `h6/C2330b.java:8` |
| 2 | 启动前先调 `remote/stop-stream` 清理残留推流（失败忽略），再发 **`POST remote/camcmd {"Command":"recmode"}`**（`e6/C1888c.f(token, "recmode")`，5 秒客户端 `h6.h.c()`）切入拍摄/遥控模式；返回 `-1` 时 200ms 后重试同一 case | `e6/C1888c.java:464-479`、`h6/InterfaceC2329a.java:140-142`、baksmali `Lf5/P2;`（见 10.2.2） |
| 3 | 端口计数器 `util.v.d` 初值 1234，`<2048` 时 +1，否则回 1234；随后向 `remote/start-stream` 发送 `{"UDPPortNumber": <v.d>}`，校验 `Header`/`Data` 非 null、`Header.ResponseCode == 200`、`Data.Result == 0` | baksmali `f5/P2` startStream case（见 10.2.2） |
| 4 | 推流成功后调 `remote/get-lvport`（`v0(5)`，6 次尝试），取 `Data.LvPort` 并校验 `0 < port < 65535` | `h6/InterfaceC2329a.java:77-78`、`K5/B.java:7-12`、`K5/C0664z.java:8`、`e6/C1888c.java:37-54`、`RemoteShootingActivity.java:3262-3268`、baksmali `f5/P2`（见 10.2.2） |
| 5 | 收流线程才创建 `DatagramSocket(v.d)` 绑定本机端口，`connect(192.168.54.1, LvPort)`，再用 DTLS 客户端收包；`LvPort` 作为远端 peer 端口是【静态】，但相机实际发包源端口是否等于它仍需抓包确认 | baksmali `f5/Q2` 收流 case、`ea/y1.java:15-31`（见 10.2.2） |
| 6 | 从 UDP socket `receive` 收包，按包头序号重组完整帧 | `ea/y1.java:15-31`、`RemoteShootingActivity.java:708-798` |
| 7 | 重组帧 → `K5.Q0.n()` 解析出 `f8147o0` → `BitmapFactory.decodeByteArray` 解码；`Y0(Q0)` 把 `Q0.rotate`（`3/6/8 → 180/90/270°`）写入 `f7987d`，与传感器/UI 偏移 `f7986c` 相加模 360 得 `f7985b` 供 `W0()` 旋转绘制 | `f5/X2.java:158-171,658,863`、`K5/Q0.java:229,387,428,1935-1939`、`RemoteShootingActivity.java:1609-1678`、baksmali `RemoteShootingActivity.Y0`（见 10.6） |
| 8 | 退出/暂停时：`RemoteShootingActivity.onPause`/`onDestroy` **不调 `remote/stop-stream`**，仅置标志位并中断收流线程（`remote/stop-stream` 仅在下次启动前清理调用）；但 **finish 退出路径**会清空指令队列并发送 **`POST remote/camcmd {"Command":"playmode"}`**（`e6/C1888c.f(token, "playmode")`）切回回放模式 | `RemoteShootingActivity.java:2726-2795`、`f5/K2.java:28`、`f5/F2.java:31-42`、`f5/D2.java:55`、`N6/c.java:83-97`、`e6/C1888c.java:464-479,527-540`、`K5/Z0.java:4-21` |

`onResume()` 会重新发起 `startStream`（`RemoteShootingActivity.java:2798-2808`），说明监看是进入控制页后按会话启动，而不是常驻 BLE 能力。另注：`RemoteShootingActivity.java:2801` 与 `RemotePhotostyleActivity.java:639` 的 33ms `scheduleAtFixedRate` 仅刷新 UI 图标 / 非 PTP 直接返回，**均无 HTTP 轮询**。

#### 10.2.1 【推断】降级说明（2026-12-11 复核，已被 10.2.2 推翻）

本节初版把步骤 3、4 记为【静态】并引用 `f5/Q2.smali` / `f5/P2.smali` 行号，**该结论不成立**：

- `f5/P2.java:26-32`、`f5/Q2.java:26-36` 的 `run()` 在 jadx 中**完全失败**
  （`throw new UnsupportedOperationException("Method not decompiled")`）；
- 对应 smali 为临时产物，**已清理**，行号无法用仓库内现有产物复核；
- 全仓库 `UDPPortNumber` **只出现在** `f5/RunnableC2057r1.java:444`（Photo Style 路径）；
  `K5.W0`（`remote/start-stream` 响应）除 `h6/InterfaceC2329a.java:235` 的接口声明外
  **没有任何 Java 调用点**。

因此**主路径的请求体与端口分配当时没有可核实的静态证据**，只能按 10.3 的 Photo Style 路径类比。
**该结论已被 10.2.2 的定向 baksmali 复核推翻。**
复核方式：重跑 baksmali 或真机抓包。

#### 10.2.2 【静态】baksmali 定向复核（2026-12-11，推翻 10.2.1）

`f5/P2`、`f5/Q2` 的 `run()` 虽无法被 jadx 还原，但可对 `classes2.dex` 定向反汇编复核：

```sh
baksmali d --classes 'Lf5/P2;,Lf5/Q2;' -o <临时目录> \
  "references/lumix-lab/Panasonic LUMIX Lab_3.1.0.apk/classes2.dex"
```

复核结论（【静态】）：

- `f5/P2.run()` 的 `startStream` case（`packed-switch` 27，指令特征 `const-string "recmode"` → `invoke-virtual Le6/c;->f(...)I`）顺序为：
  1. `e6.C1888c.j(authToken)` → `remote/stop-stream`，先清理残留推流（失败忽略）；
  2. `e6.C1888c.f(authToken, "recmode")` → **`POST remote/camcmd {"Command":"recmode"}`** 切入拍摄模式，返回 `-1` 则 200ms 后重试同一 case；
  3. `util.v.d` 端口计数器（初值 1234，`<2048` 时 +1，否则回 1234）后，构造 `{"UDPPortNumber": <v.d>}` 调 `remote/start-stream`，校验 `W0.Header`/`W0.Data` 非 null、`Header.ResponseCode == 200`，取 `Data.Result`；
  4. 仅当 `Result == 0` 才调 `v0(5)` → `remote/get-lvport`（6 次尝试，`0 < port < 65535`）；
  5. 启动 `Q2` 收流线程。
- `f5/Q2.run()` 的收流 case（`packed-switch` 1）在 `get-lvport` 之后才 `new DatagramSocket(util.v.d)`，随后 `connect(192.168.54.1, LvPort)`，经 `ea.y1` + `m6.C2807a`（0% 丢包包装）调 `ea.C1936v.b(f5.c3, m6.a)`（BC `DTLSClientProtocol.createClient`）完成 DTLS 握手并循环 `ea.H.a()` 收包。
- 因此主路径的请求体、端口分配、`start-stream` 先于 `get-lvport` 均为【静态】。`LvPort` 被 `connect` 当作远端 peer 端口使用也是【静态】；但“相机实际发包源端口一定等于 `LvPort`”仍需抓包确认。
- 与 Photo Style 的对比（2026-12-12 纠正）：**两条路径的启动与退出序列完全一致**——启动均先 `stop-stream` 再发 `camcmd recmode`（`f5/RunnableC2057r1.java:416-420`，失败 200ms 重试），退出 finish 路径均清队列并发 `camcmd playmode`（`f5/F2.java:31-42`、`f5/E1.java:30-33`），唯一差异是启动端点路径（`remote/start-stream` vs `photostyle/start-stream`）；两者共用**同一个全局静态端口计数器**（smali 中的 `util/v;->d:I` 即 jadx 重命名后的 `C1559v.f18183d`）。

### 10.3 第二条路径：`RemotePhotostyleActivity`（Photo Style 页面）

**【静态】** 该页面在 Wi-Fi 模式下启动与退出序列与主路径完全一致，仅启动端点不同：

- 启动前同样先调 `e6.C1888c.j()`（`remote/stop-stream`）并发送 `e6.C1888c.f(token, "recmode")`（`POST remote/camcmd {"Command":"recmode"}`，返回 `-1` 时 200ms 重试，`f5/RunnableC2057r1.java:416-420`）；finish 退出时清队列并发 `e6.C1888c.f(token, "playmode")`（`f5/D1.java:255`、`f5/E1.java:30-33`）；
- 启动端点：`photostyle/start-stream`（`h6/InterfaceC2329a.java:30-31`）；
- 发送 `{"UDPPortNumber": ...}`，在 `Header`/`Data` 非 null 且 `Header.ResponseCode == 200` 且 `Data.Result == 0` 后才起收流线程（`f5/RunnableC2057r1.java:417,443-460`）；
  **注意取端口在推流成功之后**：`l0(5)` 无间隔立即递归重试最多 5 次（共 6 次尝试），且要求 `0 < port < 65535`
  （`RemotePhotostyleActivity.java:583-590`、`f5/RunnableC2057r1.java:454-459`）；
- 收包后进入 `RemotePhotostyleActivity.q0(byte[])` 做同样的帧重组（`RemotePhotostyleActivity.java:659-750`）。

**端口计数器（【静态】）**：`C1559v.f18183d` 初值 `1234`（`com/panasonic/jp/lumixlab/util/C1559v.java:17`），
小于 `2048` 时加 1，达到 `2048` 时置回 `1234`，随后立即发出当前值（`f5/RunnableC2057r1.java:431-445`）。
因此**实际发出范围是 `1234…2048`（仅首次为 `1235`，回绕后会发出 `1234`）**，且无条件递增、不检测端口占用。

因此「Wi-Fi + UDP」不是遥控拍摄页的特例，而是 Lab 两条监看路径的共同实现。

### 10.4 与 USB/PTP 路径的区分

**【静态】** `K5/C0657v0.java:501-511` 中确实存在 `LumixCtrlLiveView` / `LiveViewStart`，但外层条件是
`isPtpConnected()`，属于 USB/PTP 通道；不能据此认为 Wi-Fi 监看走 PTP，也不能把两者混为一条链路。

### 10.5 DTLS 封装（【静态】业务类 + `DTLSClientProtocol` 闭环证据，2026-12-12 订正）

`ea/` 包本身是打包进来的 BouncyCastle TLS/DTLS 库（`ea/C1916k0` 即 `ProtocolVersion`、`ea/Y0` 即 `TlsFatalAlert`、`ea/y1` 即 `UDPTransport`），单靠库内类定义不足以证明直播流使用了 DTLS。**真正构成【静态】直接闭环的是业务子类 + 收流线程对 `DTLSClientProtocol` 的实际调用**：

- **【静态】** `ea/C1936v.java:2-60`（`renamed from: ea.v`，此前误判为“不存在”）的 `static b(AbstractC1895a, m6.C2807a) -> ea.H` 即 BouncyCastle `DTLSClientProtocol.createClient`，被两条收流线程直接调用：`f5/Q2.smali:137`（遥控拍摄）与 `f5/t1.smali:386`（Photo Style），随后循环 `ea.H.a()` 读解密后的应用数据喂给 `E0`/`q0`；
- **【静态】** `f5/C1985c3.java:5-26`（`RemoteShootingActivity`）与 `f5/C1974a2.java:5-26`（`RemotePhotostyleActivity`）均继承 `ea.AbstractC1895a`（BC `DefaultTlsClient`，静态确认客户端发起握手）；
- **【静态】** 两者均覆写 `o()` 明确返回 **`DTLS 1.2` (`f20329i`) 到 `DTLS 1.0` (`f20328h`)**（`:18-20`，对应 `ea/C1916k0.java:60,62`）；
- **【静态】** 两者均覆写 `n()` 调用 `ea.w1.I(this.f20258a, M.f17893C, ...)` 按运行环境能力过滤 `com/panasonic/jp/lumixlab/util/M.java:91` 的 15 个候选套件（全部为证书类套件，无 PSK、无 DES/3DES，含 3 个 ChaCha20-POLY1305、4 个 AES-128-GCM（含 `TAG_SCENE_ASSIST = 156 = 0x009C`）、4 个 AES-128-CBC-SHA256 及 4 个较老的 AES-128-CBC-SHA1 套件；按密钥交换分为 8 个 ECDHE、4 个 DHE_RSA 与 3 个静态 RSA 套件 `0x009C`/`0x003C`/`0x002F`）；
- **【静态】** 两者均覆写 `q()` 返回 `f5/C1980b3.java:5-17` / `f5/Z1.java:4-16`（`TlsAuthentication` 空实现：不发客户端证书，**且 `notifyServerCertificate` 空实现、跳过服务端证书校验**）。

**纠正此前对 `ea/` 及相关类的误读**：

- `ea/C1936v.java` 即原 `ea.v`（因大小写冲突被 jadx 改名），此前「`ea/v.java` 不存在」系误判；
- `m6/C2807a.java` 是 BC `UnreliableDatagramTransport`，在 Lab 生产收流路径中被以 **0% 丢包率**包装在 `ea.y1` 之上（`f5/Q2.smali:128-132`），属收流链路一环但不改变传输语义；
- `ea/y1.java:20-21` 在构造器中将 `f20504b = i10 - 28`、`f20505c = i10 - 92` 赋值（`c()`/`d()` 只是 getter），这是 BouncyCastle `UDPTransport` 的最小/最大 IP+UDP 头开销（`20+8` / `84+8`），**不是**「再扣 DTLS 记录头」；`:16-18` 仅断言 socket **已 bind 且已 connect**，未断言二者先后顺序；
- `D0/I.java` 是 Media3 / ExoPlayer 的 `UdpDataSource`（与相机直播无关）；`ha/f` 是 TLS 密钥调度实现。

### 10.6 包头解析与分片重组（【静态】，2026-12-11 二次复核订正）

**固定头就是 32 字节（纠正此前「34 vs 32 真实偏差」的误判）**：

- 字段表（`K5/L0.f8012a`，`K5/Q0.java:209-221, 886-938`）中，偏移 `0..31`（`totalsize` 到 `exheadersize`）恰好为 **32 字节固定头**；
- 偏移 `32` 起的 `exheadertype`（2 字节）以及紧随其后的 `crntzoomval`、`camstatus` 等遥测字段属于扩展区；需注意 `Q0.n()` 是按固定字段表 `K5/L0.f8012a` + 4 个变长子表（schema 驱动）逐项累加偏移，**不是**按 `exheadersize` 字节切片，`exheadersize` 主要用于 `Q0.l()` 载荷长度计算（`totalsize - 32 - exheadersize`）与末片头拷贝（`exheadersize + 32`）。

**字节序为 Big-Endian**：`K5/Q0.a()`（`:345-353`）调 `C1559v.c(byte[])`（`C1559v.java:1380-1399`）按原字节顺序（高位在前）转十六进制字符串，再经 `Integer.parseInt(..., 16)` 解析。因此所有多字节整数字段均为**大端序**（另注意 Java `Integer.parseInt` 有 31 位有符号上限，我方 Swift 侧直接按无符号 `UInt32` 解码更安全）。

**载荷从包尾截取，且分「单片 / 直通包」与「重组后完整帧」两条分支**（均与 `dataoffset` 无关）：

- **单片截取 / 直通包（`totaldatasize == "ffffffff"`）**：走 `Q0.l(bArr)`（`K5/Q0.java:395-408, 1935-1936`），从包尾取 **`totalsize - 32 - exheadersize`** 字节；
- **分片重组后的完整帧（`totaldatasize != "ffffffff"`）**：走 `Q0.m(bArr, totaldatasize, exheadersize)`（`K5/Q0.java:410-426, 1937-1939`），从包尾取 **`totaldatasize`** 字节（末片拼接出的包头里 2 字节 `totalsize` 仅代表最后一片长度，4 字节 `totaldatasize` 才是完整帧长度）。

**重组分支**（`RemoteShootingActivity.java:708-798`，初版只记了「按序号重组」，遗漏三处）：

- **直通分支**：`seqno == ffffffff && dataflag == 00` 时**不重组**，整包直接入队（`:713-724`）；
- **首片条件**是 `seqno == 0 && (dataflag & 1) == 1`（`:783-788`），不是任意包都可开始累积；
- `pts` 不符或 `seqno` 不连续时是**清空缓冲区并回到「等首片」**（`:735-745`），
  **不是**「从新帧重新开始」——丢包恢复行为不同；
- 末片拼上 `exheadersize + 32` 字节包头（`:765-774`），**结果不是纯图像**，
  必须再经 `K5.Q0.n()`（`K5/Q0.java:428`）解析出 `f8147o0`（`:1936-1939`）才能解码；
- **画面旋转链路（【静态】，`baksmali` 推翻此前误判）**：`RemoteShootingActivity.Y0(K5.Q0)` 在 jadx 中 `Method not decompiled`（`:1991-1996`），直接搜 Java 会漏掉 `Q0.j()` 调用点；经 `baksmali` 反汇编 `RemoteShootingActivity.Y0`（`smali:9110-9195`）实证：`Y0` 调用 `Q0.j()`（`rotate`）按 EXIF 朝向码映射为角度（`3 → 180°`、`6 → 90°`、`8 → 270°`、其余 `0°`）写入 `K0.d`（`f7987d`），再由 `f5/X2.java:658,863` 与传感器/UI 偏移 `f7986c` 相加模 360 写入 `f7985b` 供 `W0()`（`:1618-1678`）旋转绘制。因此相机侧画面朝向确实来自 `Q0.rotate`（与手机传感器偏移叠加）。

**缓冲区参数与反例**：`ByteBuffer.allocate(1048576)`（1 MiB 重组缓冲上限）+ `LinkedBlockingDeque(1)`（`f16988h1`，帧消费队列，`RemoteShootingActivity.java:302,306`）；另 `f5/Q2.smali:121-123,144` 中 `0x100000`（1 MiB）也分别用作 `ea.y1` 最大传输尺寸与单次收包缓冲。
另注意 `RemoteShootingActivity.java:299` 还有一个 `LinkedBlockingDeque(100)`（`f16978c1`），
生产者为 `c0(L, Runnable)`（`:2249-2268`）、消费者在 `f5/P2.smali:134-138,280-282`（`pollFirst`/`clear`），它是 **HTTPS 控制命令的去重串行队列**，不是 UDP 收包缓冲。

### 10.7 包头附带的相机遥测（【静态】，可复用）

同一个包头里还解析出机身状态，Lab 用 `F0()` 画对焦框、用 `camstatus` 判断状态：

- 曝光与画幅：`Av_*` / `Tv_*` / `Sv_*` / `currentexposure` / `crntfocaldist`（`K5/Q0.java:235-254`）、
  `whitebalance`（`:306`）；
- 机身状态：`camstatus` / `recmode`（`K5/Q0.java:230-231`）、`Shut_state`（`:260`）、
  `shootNum` / `shootTime` / `battery` / `sdIcon*`（`:287-291`）；
- 对焦框：`focusframeleft/top/right/bottom` + 颜色 + 形状（`K5/Q0.java:272-281`）；
- 设置项：`numSettingValue` / `numIconCont2`（`K5/Q0.java:269-270`），
  解析结果落在 `settingValueList` / `iconContList` / `iconCont2List`（`:1943` 的 `toString()` 可证字段存在）；
- `liveviewsize` 既是推下来的状态字段（`K5/Q0.java:319`），也有响应模型（`K5/C0620c0.java:76`）
  与候选表（`C1559v.java:680` 的 `liveviewsize_list.json`）。

**并发注意**：`f5/X2.java:160-165` 显示 `camstatus == "1c"` 时 Lab 会清空 gallery info / paging /
filter 三张 map。

### 10.8 判定细节与坑（【静态】）

- `e6/C1888c.java:41` 要求 `Header` 与 `Data` **均非 null** 且 `ResponseCode == 200`；
  `catch` 块只做 `synchronized (G0.class)` 空转，**异常被完全静默吞掉**（`:47-49`），
  失败统一返回 `-1`（`:51-53`）。
- `K5/U0.java:8`、`K5/X0.java:8`、`K5/R0.java:8` 的 `Result` **默认值是 `-1`**，
  缺字段时解码得到 `-1` 而非 `0`，**不能把「字段缺失」当成功**；而 `K5/C0664z.java:8-9` 的 `LvPort` 无初始值（Java `int` 默认 `0`）。
- `photostyle/start-stream` 非 0 时走 `K5.C0644o0.f8346n` 错误码表（`f5/RunnableC2057r1.java:461-463`），
  `K5/C0644o0.java:8` 实例化的是 `K5/C0638l0.java:6-36`，**完整 `0..28` 错误码表已静态明确**（见第 2.5 节，如 `3=err_busy`、`4=err_retry`、`10=err_already_connected`、`12=err_reject`）；真机仅需观察推流失败时实际落到哪些码值子集。
- `remote/get-lvport` 与 `remote/stop-stream` 在 `h6/InterfaceC2329a.java:77-78, 149-150` 中均为**无 `@Body` 的 `@POST`**（0 字节 body），不同于带 JSON 请求体的端点。

### 10.9 DC-S9 真机实测结论与剩余未验证项

**【实测】DC-S9（2026-12-12，LumixGeo `1.0.0-beta.22`）**：

- **Wi-Fi + DTLS 1.2 原生 `Network.framework` 直接跑通**：
  - 建链后控制握手 `stop-stream`（无流时返回 `ResponseCode=403 / err_critical`，忽略并继续）→ `camcmd recmode` → `start-stream`（本地端口 `1235`）→ `get-lvport`（相机返回高位动态端口，如 `49754`）约 1.26 秒完成；
  - `NWConnection` 客户端 DTLS 1.2 握手仅耗时 **55 ms** 直接成功，**且 DTLS 服务端叶证书 SHA-256 指纹与 BLE 下发的 HTTPS `pinnedFingerprint` 完全一致**，同时直接证实相机发包源端口等于 `LvPort`；
  - DTLS 就绪后 **21 ms** 收到首帧并正常渲染画面，`Authorization` 头格式为 `'Bearer <token>'`（带单引号）。
- **Wi-Fi 监看与 BLE 快门互斥（实测证实 + 静态闭环 + 纠正单拍松开语义）**：
  - 监看推流期间（相机处于 Wi-Fi `recmode`），BLE 写入 `SHUTTER_ACTION_COMMAND` `0x04`（按下）/ `0x05`（松开）虽然 GATT 层全部返回确认，但**DC-S9 机身完全忽略 BLE 快门**；
  - 静态反编译 `Lf5/G2;->onTouch`（`baksmali` 复核）、`f5/RunnableC2083w2.java:120-124`、`f5/ViewOnClickListenerC2093y2.java:86-98`、`f5/X2.java:33825-33877` 与 `e6/C1888c.java:464-478` 证实：LUMIX Lab 遥控拍摄页的快门/连拍/Bulb/录像全部走 **HTTPS `POST remote/camcmd`**，命令值为 `"capture"`（按下快门）、`"capture_cancel"`（松开快门 / 停止连拍或 Bulb）、`"video_recstart"`（开始录像）、`"video_recstop"`（停止录像）；
  - **推翻上一版「单拍不发 `capture_cancel`」的误判（【实测】DC-S9 `1.0.0-beta.23` + 【静态】`RunnableC2083w2.java:120-124`）**：`H0.f7890T` 实为 `selftimer`（`"0x0000"` = 自拍定时关闭），而非单拍/连拍标记；常规拍摄时 Lab 在 `ACTION_DOWN` 发 `"capture"` 后，会在 `ACTION_UP` 紧跟发 `"capture_cancel"` 释放虚拟快门。DC-S9 `1.0.0-beta.23` 真机实测只发 `"capture"` 不发 `"capture_cancel"` 时，相机会视为快门持续按下并连续拍出多张照片；因此单拍必须串行发 `"capture"` → `"capture_cancel"`。
- **对焦与半按快门能力核查（【静态】）**：
  - LUMIX Lab 3.1.0 在 BLE（`0x01`..`0x07`）与 Wi-Fi `remote/camcmd`（`util/L.java` 全表）中**均无独立半按快门（`half_shutter` / `oneshot_af`）命令**；
  - 仅对焦不拍照的官方通道是 **`POST remote/camctrl` 触摸对焦**（`RemoteShootingActivity.java:427-430`、`f5/Y2.java:38-45`、`f5/Z2.java:73,87`、`e6/C1888c.java:481-490`）：归一化坐标 `0...1000`（`int(x/width*1000)/int(y/height*1000)`），先发 `{"Type":"touch","Value":"<x>/<y>","Value2":"on"}`，约 50ms 后发 `{"Type":"touch","Value":"<x>/<y>","Value2":"off"}`；取消触摸对焦框走 `POST remote/camcmd {"Command":"touchafrelease"}`（`f5/X2.java:146`）。DC-S9 `1.0.0-beta.24` 真机实测点击画面触摸对焦、`touchafrelease` 复位与 `capture → capture_cancel` 单拍全部正常。
- **主动断开 Wi-Fi 后的 `AP_STATE=0x01` 尾包与 BLE 随机地址轮换（【实测】DC-S9 FW 2.01 `1.0.0-beta.24`）**：
  - 主动发 `wifioff` 后约 330 ms，相机在关闭热点过程中（`AP_STATE 03 → 01 → 00`）仍会通过 BLE 推送一条 `AP_STATE=0x01`；若断开时立刻恢复自动让出，会把该尾包误判为“相机主动开启 Wi-Fi”，触发 15 分钟自动让出并断开蓝牙；需在 `endInAppWiFiWorkflow` 后保留 10 秒关闭宽限期（收到 `AP_STATE=0x00` 可提前结束）。
  - 蓝牙断开进入让出后，DC-S9 会在 ~200 ms 内轮换新的 BLE 随机地址并广播；让出期间被动扫描发现匹配设备时须更新 `targetPeripheralID`，并在结束让出时先停再启被动扫描以清空 CoreBluetooth 去重缓存，否则手动恢复连接会卡在旧地址直到相机休眠唤醒再次换址。
- **仍待真机观察项**：
  - 退出时发与不发 `camcmd playmode` 对相册 `media/gallery/*` 的实测差异；
  - `liveviewsize`（低/标准/精细）对分辨率与带宽的影响；
  - 横/竖拍 `Q0.rotate` 实际码值与画面朝向一致性；
  - Wi-Fi 监看期间 HTTPS `"capture"` / `"capture_cancel"` / `"video_recstart"` / `"video_recstop"` 实机验证。

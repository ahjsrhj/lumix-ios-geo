import CryptoKit
import Foundation
import Security

enum CameraHTTPError: LocalizedError {
    case invalidBaseURL
    case notAuthenticated
    case httpStatus(Int)
    case malformedResponse
    /// 响应 JSON 结构与预期模型不符（附带原始响应摘要，便于真机定位字段差异）。
    case decodingFailed(path: String, detail: String, payload: String)
    case cameraRejected(code: Int?, messages: [String])
    case certificateMismatch
    case transport(Error)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "相机 HTTPS 地址无效。"
        case .notAuthenticated:
            return "尚未完成相机鉴权。"
        case .httpStatus(let status):
            return "相机返回 HTTP \(status)。"
        case .malformedResponse:
            return "相机响应格式无法解析。"
        case .decodingFailed(let path, let detail, let payload):
            return "相机响应结构与预期不符（\(path)）：\(detail)；原始响应：\(payload)"
        case .cameraRejected(let code, let messages):
            let detail = messages.isEmpty ? "无附加信息" : messages.joined(separator: "；")
            if let code {
                return "相机拒绝请求（ResponseCode=\(code)）：\(detail)"
            }
            return "相机拒绝请求：\(detail)"
        case .certificateMismatch:
            return "相机证书指纹校验失败，已中止连接。"
        case .transport(let error):
            return "与相机通信失败：\(error.localizedDescription)"
        }
    }

    /// 是否属于「链路不可用」类错误（相机断电 / 热点消失 / Wi-Fi 被系统切走 / 鉴权失效）。
    ///
    /// 这类错误说明相册会话已经不可继续，相册层必须立刻回落到「相机已断开」并给出重连入口，
    /// 而不是让界面停留在「加载失败」但仍显示旧数据的假在线状态。
    var isLinkFailure: Bool {
        switch self {
        case .notAuthenticated, .invalidBaseURL, .certificateMismatch:
            return true
        case .httpStatus(let status):
            // 只认鉴权失效。相机嵌入式服务在过载 / 请求异常时会返回 5xx，
            // 此时相机仍在网且链路正常，把它算作断链会误杀整个相册会话。
            return status == 401 || status == 403
        case .transport(let error):
            return CameraHTTPSClient.isLinkFailure(error)
        case .malformedResponse, .decodingFailed, .cameraRejected:
            return false
        }
    }

    /// 是否属于「请求被主动取消」（视图销毁 / 用户取消 / 会话重置），不应记为通信故障。
    var isCancellation: Bool {
        guard case .transport(let error) = self else {
            return false
        }
        return CameraHTTPSClient.isCancellation(error)
    }
}

/// 相机 HTTPS 客户端：TLS 叶证书 SHA-256 指纹 Pinning + `'Bearer <token>'` 鉴权头。
final class CameraHTTPSClient: NSObject, @unchecked Sendable {
    static let defaultBaseURLString = "https://192.168.54.1/"
    /// 分块下载阈值（16 MiB）。
    static let chunkedDownloadThreshold = 0x1000000
    /// `media/image` 分块下载单块上限（4 MiB，减少往返并避免单块过长占满相机连接）。
    private static let downloadChunkSize = 4 << 20
    /// 多块下载的块间喘息间隔（300ms，参考 LUMIX Lab 块间 `500ms` 退避策略）。
    private static let interChunkPauseNanoseconds: UInt64 = 300_000_000
    /// 流式拷贝缓冲区大小（128 KiB，对齐 LUMIX Lab `LlcService.p` 的 `0x20000` 缓冲）。
    private static let streamCopyBufferSize = 128 * 1024

    private(set) var baseURL: URL
    private(set) var pinnedFingerprint: Data?
    private(set) var authToken: String?

    /// 当前实际使用的 `Authorization` 头格式（用于诊断日志）。
    var authorizationHeaderFormat: String {
        didRetryWithUnquotedAuthorization ? "Bearer <token>（无引号）" : "'Bearer <token>'（带单引号）"
    }

    private var session: URLSession!
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// 诊断日志回调（`CameraHTTPSClient` 不直接依赖 `EventLogStore`，避免循环持有）。
    var eventLogHandler: ((String, String) -> Void)?

    /// 收到未加引号的 401 后是否已尝试过备选鉴权头格式。
    private var didRetryWithUnquotedAuthorization = false

    init(baseURL: URL? = nil) {
        self.baseURL = baseURL ?? URL(string: Self.defaultBaseURLString)!
        super.init()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: nil
        )
    }

    // MARK: - 配置

    func configure(baseURL: URL, pinnedFingerprint: Data?) {
        self.baseURL = baseURL
        self.pinnedFingerprint = pinnedFingerprint
        authToken = nil
        didRetryWithUnquotedAuthorization = false
    }

    func reset() {
        authToken = nil
        didRetryWithUnquotedAuthorization = false
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    /// 判断任意错误是否属于「相机链路不可用」（用于相册层统一触发断链回落）。
    static func isLinkFailure(_ error: Error) -> Bool {
        // 用户 / 视图主动取消不算断链，否则返回列表或关闭预览都会被误判成相机掉线。
        if isCancellation(error) {
            return false
        }
        if let cameraError = error as? CameraHTTPError {
            return cameraError.isLinkFailure
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost,
                 .cannotConnectToHost,
                 .notConnectedToInternet,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired,
                 .appTransportSecurityRequiresSecureConnection,
                 .cannotParseResponse,
                 .badServerResponse:
                return true
            default:
                // `.timedOut` / `.networkConnectionLost` 不算断链：
                // 相机嵌入式 HTTPS 服务过载时会卡到超时，此时链路与鉴权均正常。
                // 真机日志（2026-12-09 22:39）证明把超时当断链会误杀整段相册会话，
                // 缩略图请求超时后应只归为 busy，由调用方按需重试。
                return false
            }
        }
        if error is CancellationError {
            return false
        }
        // 其余 Foundation 传输错误（NSURLErrorDomain 包装等）一律按断链处理，避免假在线。
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }

    /// 判断任意错误是否属于「主动取消」。
    ///
    /// `URLSession` 在任务被取消时抛的是 `URLError(.cancelled)`，会被包装成 `.transport`；
    /// 相册层若只判断 `CancellationError`，就会把「返回列表 / 关闭预览」误记为「与相机通信失败」。
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let cameraError = error as? CameraHTTPError {
            return cameraError.isCancellation
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    // MARK: - 鉴权

    func authenticate(
        appInfo: String,
        uuid: String,
        friendlyName: String
    ) async throws -> String {
        let request = CameraAuthRequest(
            appInfo: appInfo,
            uuid: uuid,
            friendlyName: friendlyName
        )
        let body = try encoder.encode(request)
        let responseData = try await performRequest(
            path: "auth",
            body: body,
            requiresAuth: false
        )
        let response: CameraAuthResponse
        do {
            response = try decoder.decode(CameraAuthResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "auth", error: error, payload: responseData)
        }
        // `err_critical` 的拒绝原因无法从错误码表推出（Lab 的码表只有 0–28），
        // 因此失败时保留相机返回的原始 `Header`，交给调用方写进诊断日志。
        do {
            try validate(header: response.header)
        } catch {
            throw CameraHTTPError.cameraRejected(
                code: response.header?.responseCode,
                messages: [
                    response.header?.messages
                        ?? "无 Messages",
                    "AppInfo=\(appInfo)",
                    "Uuid=\(uuid)（\(uuid.count) 位）",
                    "FriendlyName=\(friendlyName)",
                    "AuthToken=\(response.data?.authToken?.isEmpty == false ? "非空" : "空")",
                    // 相机返回的原始 body：400 不在 Lab 错误码表（0–28）内，
                    // 只看解析后的字段无法判断相机到底在拒绝什么。
                    "原始响应=\(Self.summarize(responseData))"
                ]
            )
        }
        guard let token = response.data?.authToken, !token.isEmpty else {
            throw CameraHTTPError.malformedResponse
        }
        authToken = token
        return token
    }

    // MARK: - 相册接口

    /// 切换当前卡槽。
    ///
    /// LUMIX Lab 3.1.0 实测（`CameraGalleryActivity.C0` + `L5.g`）：该端点是**切卡**接口，
    /// body 必须携带 `CurrentSd`，空 body 会被相机以 `ResponseCode=400 err_param` 拒绝；
    /// 成功判定为 `ResponseCode == 200 && Data.Result == 0`。
    func setCurrentSD(_ slot: String) async throws {
        let response: CameraCurrentSDResponse = try await post(
            path: "media/gallery/current-sd",
            body: CameraCurrentSDRequest(currentSD: slot)
        )
        try validate(header: response.header)
        guard response.data?.result == 0 else {
            throw CameraHTTPError.cameraRejected(
                code: response.header?.responseCode,
                messages: ["相机未确认切换到 \(slot)（Result=\(response.data?.result.map(String.init) ?? "缺失")）"]
            )
        }
    }

    func fetchCount(
        rating: String? = nil,
        date: String? = nil
    ) async throws -> Int {
        let response: CameraCountResponse = try await post(
            path: "media/gallery/count",
            body: CameraGalleryCountRequest(rating: rating, date: date)
        )
        try validate(header: response.header)
        guard let count = response.data?.count else {
            throw CameraHTTPError.malformedResponse
        }
        return count
    }

    func fetchGalleryInfo(
        startIndex: Int,
        limit: Int,
        rating: String? = nil,
        date: String? = nil
    ) async throws -> [CameraGalleryItem] {
        let response: CameraGalleryResponse = try await post(
            path: "media/gallery/info",
            body: CameraGalleryInfoRequest(
                startIndex: startIndex,
                limit: limit,
                rating: rating,
                date: date
            )
        )
        try validate(header: response.header)
        return response.data?.dataList ?? []
    }

    func fetchBurstInfo(
        imageID: String,
        parentMediaType: Int? = nil,
        startIndex: Int,
        limit: Int
    ) async throws -> [CameraGalleryItem] {
        let response: CameraBurstInfoResponse = try await post(
            path: "media/burst/info",
            body: CameraBurstInfoRequest(
                imageID: imageID,
                startIndex: startIndex,
                limit: limit
            )
        )
        try validate(header: response.header)
        return response.resolvedItems(
            parentImageID: imageID,
            parentMediaType: parentMediaType
        )
    }

    func fetchThumbnail(
        imageID: String,
        category: Int,
        burstID: String? = nil
    ) async throws -> Data {
        let body = try encoder.encode(
            CameraThumbnailRequest(
                imageID: imageID,
                thumbnailCategory: category,
                burstID: burstID
            )
        )
        // 对齐 LUMIX Lab (`InterfaceC2329a.java:164`)：缩略图请求 Content-Type 为 application/json。
        return try await postBinary(
            path: "media/gallery/thumbnail",
            body: body,
            contentType: "application/json"
        )
    }

    /// 发送 `wifioff` 等相机指令。
    func sendCommand(_ command: String) async throws {
        let response: CameraEmptyResponse = try await post(
            path: "remote/camcmd",
            body: CameraCommandRequest(command: command)
        )
        try validate(header: response.header)
    }

    // MARK: - 原图 / 视频下载

    /// 下载单张原图或视频到内存（建议仅用于小文件）。
    func downloadImage(_ request: CameraDownloadRequest) async throws -> Data {
        let body = try encoder.encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        return try await postBinary(
            path: "media/image",
            body: body,
            contentType: "application/octet-stream"
        )
    }

    /// 仅读取原图文件头字节（默认 128 KiB），用于在不下载整包原图的前提下快速提取 EXIF / GPS 元数据。
    func fetchImageHeader(
        _ request: CameraDownloadRequest,
        maxBytes: Int = 131_072
    ) async throws -> Data {
        let body = try encoder.encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        let endByte = max(0, maxBytes - 1)
        return try await postBinary(
            path: "media/image",
            body: body,
            range: 0...endByte,
            contentType: "application/octet-stream"
        )
    }

    /// 流式 / Range 分块下载到临时文件，返回实际写入字节数（避免整包滞留内存）。
    ///
    /// - Parameters:
    ///   - request: 下载请求。
    ///   - destination: 临时文件路径（已存在则覆盖）。
    ///   - expectedSize: 预期总字节数（未知或压缩图时传 `nil`，直接流式单请求落盘且不带 `Range`）。
    ///   - onProgress: 进度回调（0...1）。
    func downloadImageToFile(
        _ request: CameraDownloadRequest,
        destination: URL,
        expectedSize: Int?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        let body = try encoder.encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }

        // 对齐 LUMIX Lab (`InterfaceC2329a.java:193`)：`media/image` Content-Type 为 application/octet-stream。
        guard let expectedSize,
              expectedSize >= Self.chunkedDownloadThreshold else {
            let (tempURL, _) = try await performDownloadRequest(
                path: "media/image",
                body: body,
                requiresAuth: true,
                contentType: "application/octet-stream",
                accept: "binary/octet-stream"
            )
            do {
                try fileManager.moveItem(at: tempURL, to: destination)
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
            let attributes = try? fileManager.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            onProgress(1)
            return size
        }

        let chunkSize = Self.downloadChunkSize
        fileManager.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer {
            try? handle.close()
        }

        var written = 0
        while written < expectedSize {
            try Task.checkCancellation()
            let end = min(written + chunkSize - 1, expectedSize - 1)
            let tempURL: URL
            do {
                (tempURL, _) = try await performDownloadRequest(
                    path: "media/image",
                    body: body,
                    requiresAuth: true,
                    range: written...end,
                    contentType: "application/octet-stream",
                    accept: "binary/octet-stream"
                )
            } catch CameraHTTPError.httpStatus(416) where written > 0 {
                // 实际文件小于预期（例如复合格式拆出 JPEG），已读完时把 416 视为 EOF。
                break
            }
            defer {
                try? fileManager.removeItem(at: tempURL)
            }

            let chunkBytes = try Self.appendFile(from: tempURL, to: handle)
            guard chunkBytes > 0 else {
                break
            }
            written += chunkBytes
            onProgress(min(1, Double(written) / Double(expectedSize)))
            if chunkBytes < chunkSize {
                break
            }
            if written < expectedSize {
                try await Task.sleep(nanoseconds: Self.interChunkPauseNanoseconds)
            }
        }
        onProgress(1)
        return written
    }

    // MARK: - 请求封装

    private func post<T: Decodable, B: Encodable>(
        path: String,
        body: B,
        requiresAuth: Bool = true
    ) async throws -> T {
        let data = try encoder.encode(body)
        let responseData = try await performRequest(
            path: path,
            body: data,
            requiresAuth: requiresAuth
        )
        do {
            return try decoder.decode(T.self, from: responseData)
        } catch {
            throw Self.decodingError(path: path, error: error, payload: responseData)
        }
    }

    private func postEmpty<T: Decodable>(path: String) async throws -> T {
        let responseData = try await performRequest(
            path: path,
            body: Data("{}".utf8),
            requiresAuth: true
        )
        do {
            return try decoder.decode(T.self, from: responseData)
        } catch {
            throw Self.decodingError(path: path, error: error, payload: responseData)
        }
    }

    /// 解码失败时保留路径、底层原因与响应摘要（截断），避免只报「格式无法解析」无从排查。
    private static func decodingError(
        path: String,
        error: Error,
        payload: Data
    ) -> CameraHTTPError {
        return .decodingFailed(
            path: path,
            detail: error.localizedDescription,
            payload: summarize(payload)
        )
    }

    /// 把相机原始响应压成可写进诊断日志的一行摘要（截断到 400 字符）。
    static func summarize(_ payload: Data) -> String {
        let text = String(data: payload, encoding: .utf8) ?? "<\(payload.count) 字节非 UTF-8>"
        return text.count > 400 ? String(text.prefix(400)) + "…（已截断）" : text
    }

    private func postBinary(
        path: String,
        body: Data,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/octet-stream"
    ) async throws -> Data {
        try await performRequest(
            path: path,
            body: body,
            requiresAuth: true,
            range: range,
            contentType: contentType,
            accept: "binary/octet-stream"
        )
    }

    private func buildURLRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>?,
        contentType: String,
        accept: String
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw CameraHTTPError.invalidBaseURL
        }

        if requiresAuth, authToken == nil {
            throw CameraHTTPError.notAuthenticated
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let range {
            request.setValue(
                "bytes=\(range.lowerBound)-\(range.upperBound)",
                forHTTPHeaderField: "Range"
            )
        }
        if requiresAuth, let authToken {
            // LUMIX Lab 3.1.0 (`v.smali:1240-1252`) 实测：Authorization 值带英文单引号包裹。
            request.setValue(
                didRetryWithUnquotedAuthorization
                    ? "Bearer \(authToken)"
                    : "'Bearer \(authToken)'",
                forHTTPHeaderField: "Authorization"
            )
        }
        return request
    }

    private func performRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/json",
        accept: String = "application/json"
    ) async throws -> Data {
        let request = try buildURLRequest(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: range,
            contentType: contentType,
            accept: accept
        )

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw CameraHTTPError.malformedResponse
            }

            if http.statusCode == 401,
               requiresAuth,
               !didRetryWithUnquotedAuthorization {
                // 个别固件可能不接受带引号的 Authorization，重试一次无引号格式。
                didRetryWithUnquotedAuthorization = true
                return try await performRequest(
                    path: path,
                    body: body,
                    requiresAuth: requiresAuth,
                    range: range,
                    contentType: contentType,
                    accept: accept
                )
            }

            // 对齐 LUMIX Lab：任何响应（含 body 内 ResponseCode）返回 401 时立即清空鉴权令牌，
            // 避免后续请求继续带着已失效的 token 空转（`L5/g.java`、`h6/h.java:b()` 均如此处理）。
            if requiresAuth, http.statusCode == 401 {
                authToken = nil
            }

            guard (200...299).contains(http.statusCode) else {
                // 带上原始 body：相机把业务错误放在 body 里，只报状态码会丢掉 `Messages`。
                eventLogHandler?(
                    "相机返回 HTTP \(http.statusCode)（\(path)）：\(Self.summarize(data))",
                    "Wi-Fi"
                )
                throw CameraHTTPError.httpStatus(http.statusCode)
            }
            return data
        } catch let error as CameraHTTPError {
            throw error
        } catch {
            throw CameraHTTPError.transport(error)
        }
    }

    private func performDownloadRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/octet-stream",
        accept: String = "binary/octet-stream"
    ) async throws -> (URL, HTTPURLResponse) {
        let request = try buildURLRequest(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: range,
            contentType: contentType,
            accept: accept
        )

        do {
            let (tempURL, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: tempURL)
                throw CameraHTTPError.malformedResponse
            }

            if http.statusCode == 401,
               requiresAuth,
               !didRetryWithUnquotedAuthorization {
                try? FileManager.default.removeItem(at: tempURL)
                didRetryWithUnquotedAuthorization = true
                return try await performDownloadRequest(
                    path: path,
                    body: body,
                    requiresAuth: requiresAuth,
                    range: range,
                    contentType: contentType,
                    accept: accept
                )
            }

            if requiresAuth, http.statusCode == 401 {
                authToken = nil
            }

            guard (200...299).contains(http.statusCode) else {
                let previewData = Self.readPrefix(from: tempURL, maxBytes: 512)
                try? FileManager.default.removeItem(at: tempURL)
                eventLogHandler?(
                    "相机返回 HTTP \(http.statusCode)（\(path)）：\(Self.summarize(previewData))",
                    "Wi-Fi"
                )
                throw CameraHTTPError.httpStatus(http.statusCode)
            }
            return (tempURL, http)
        } catch let error as CameraHTTPError {
            throw error
        } catch {
            throw CameraHTTPError.transport(error)
        }
    }

    private static func readPrefix(from url: URL, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Data()
        }
        defer {
            try? handle.close()
        }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    private static func appendFile(from sourceURL: URL, to destinationHandle: FileHandle) throws -> Int {
        let readHandle = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? readHandle.close()
        }
        var copied = 0
        while true {
            try Task.checkCancellation()
            let chunk = try readHandle.read(upToCount: streamCopyBufferSize) ?? Data()
            if chunk.isEmpty {
                break
            }
            try destinationHandle.write(contentsOf: chunk)
            copied += chunk.count
        }
        return copied
    }

    private func validate(header: CameraResponseHeader?) throws {
        guard let header else {
            return
        }
        if let code = header.responseCode, code != 0, code != 200 {
            // 对齐 LUMIX Lab：body 内 ResponseCode=401 同样清空令牌（`L5/g.java` 等回调）。
            if code == 401 {
                authToken = nil
            }
            throw CameraHTTPError.cameraRejected(
                code: code,
                messages: header.messages.map { [$0] } ?? []
            )
        }
    }
}

extension CameraHTTPSClient: URLSessionDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod ==
                NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // 相机使用自签证书：仅在叶证书 SHA-256 与 BLE 读取的指纹一致时放行。
        guard let leaf = Self.leafCertificateData(trust: trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let digest = Data(SHA256.hash(data: leaf))
        guard let fingerprint = pinnedFingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard digest == fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    private nonisolated static func leafCertificateData(trust: SecTrust) -> Data? {
        // 最低部署目标为 iOS 26.0，直接使用 `SecTrustCopyCertificateChain`。
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }
}

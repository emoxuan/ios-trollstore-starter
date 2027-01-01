import Foundation

/// 与服务端通信的完整客户端
///
/// 地址与令牌来自 SBStore（App Group，用户在主 App 里填写），
/// 不打包进 IPA。
///
/// 地址策略：局域网优先，网络层失败自动回落公网。
final class SBUploader {

    static let shared = SBUploader()

    private let session: URLSession
    private var observers: [TaskProgressObserver] = []
    private let observersLock = NSLock()

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 1800
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    // MARK: - 诊断日志

    /// 最近一次请求的精简记录，用于界面上直接看到发生了什么
    struct Trace: Identifiable {
        let id = UUID()
        let time: Date
        let method: String
        let url: String
        let status: String        // "200" / "超时" / "连不上"
        let detail: String        // 服务端返回的 error 字段或异常描述
        let ok: Bool
    }

    // MARK: - 全量抓包（SBLog）

    /// 记一条请求。headers 里 X-Token 只打前 4 位。
    private func capReq(_ method: String, _ url: URL,
                        headers: [String: String] = [:],
                        bodyBytes: Int? = nil) {
        SBLog.i(SBLog.Cat.http, "→ \(method) \(url.absoluteString)")
        var parts: [String] = []
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) {
            if k.lowercased() == "x-token" {
                parts.append("\(k)=\(v.prefix(4))...(len=\(v.count))")
            } else {
                parts.append("\(k)=\(v)")
            }
        }
        if !parts.isEmpty {
            SBLog.i(SBLog.Cat.http, "   headers: " + parts.joined(separator: " "))
        }
        if let n = bodyBytes {
            SBLog.i(SBLog.Cat.http, "   body: \(n) B")
        }
    }

    /// 记一条响应。响应头全打，体打前 400 字节。
    private func capResp(_ url: URL, status: Int,
                         headers: [AnyHashable: Any]?,
                         body: Data?) {
        SBLog.i(SBLog.Cat.http, "← 状态码 \(status)")
        if let h = headers {
            for (k, v) in h {
                SBLog.d(SBLog.Cat.http, "   resp header \(k): \(v)")
            }
        }
        if let b = body, !b.isEmpty {
            let s = String(data: b, encoding: .utf8) ?? "(非 UTF-8)"
            SBLog.i(SBLog.Cat.http, "   响应体 \(b.count) B: \(s.prefix(400))")
        } else {
            SBLog.i(SBLog.Cat.http, "   响应体: 空")
        }
    }

    /// 记一条网络错误，含完整 NSError 链
    private func capErr(_ url: URL, _ err: NSError) {
        SBLog.e(SBLog.Cat.http, "← 网络错误 \(url.absoluteString)")
        SBLog.e(SBLog.Cat.http, "   domain=\(err.domain) code=\(err.code) \(err.localizedDescription)")
        if let u = err.userInfo[NSUnderlyingErrorKey] as? NSError {
            SBLog.e(SBLog.Cat.http, "   underlying [\(u.domain) \(u.code)] \(u.localizedDescription)")
        }
        if let f = err.userInfo[NSURLErrorFailingURLErrorKey] {
            SBLog.e(SBLog.Cat.http, "   failingURL=\(f)")
        }
    }

    private(set) var traces: [Trace] = []
    private let traceQueue = DispatchQueue(label: "sb.trace")

    private func log(_ t: Trace) {
        traceQueue.sync {
            traces.insert(t, at: 0)
            if traces.count > 30 { traces = Array(traces.prefix(30)) }
        }
    }

    func clearTraces() {
        traceQueue.sync { traces.removeAll() }
    }

    /// 供界面「复制诊断信息」用
    func diagnosticText() -> String {
        var lines: [String] = []
        lines.append("== ShareBridge 诊断 ==")
        lines.append("时间: \(Self.stamp(Date()))")
        lines.append("")
        lines.append("-- 配置 --")
        lines.append("App Group: \(SBStore.appGroupAvailable ? "可用" : "不可用")")
        lines.append("局域网: \(SBStore.lan.isEmpty ? "(未配置)" : SBStore.lan)")
        lines.append("公网: \(SBStore.wan.isEmpty ? "(未配置)" : SBStore.wan)")
        lines.append("令牌长度: \(SBStore.token.count)")
        lines.append("系统: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("")
        lines.append("-- 存储路径 --")
        for url in SBStore.candidatePaths {
            let exists = FileManager.default.fileExists(atPath: url.path)
            lines.append("\(exists ? "有" : "无")  \(url.path)")
        }
        lines.append("")
        lines.append("-- 最近请求 --")
        if traces.isEmpty {
            lines.append("(无)")
        } else {
            for t in traces.prefix(10) {
                lines.append("[\(Self.stamp(t.time))] \(t.method) \(t.status)")
                lines.append("    \(t.url)")
                if !t.detail.isEmpty { lines.append("    \(t.detail)") }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: d)
    }

    /// 取文件大小，失败返回 0
    private static func fileSize(_ url: URL) -> Int64 {
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (a?[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - 探活

    struct PingResult {
        let base: String
        let ok: Bool
        let host: String?
        let message: String
    }

    func ping(_ base: String, completion: @escaping (PingResult) -> Void) {
        guard let url = URL(string: base + "/api/ping") else {
            SBLog.e(SBLog.Cat.http, "ping: URL 构造失败 base=\(base)")
            completion(PingResult(base: base, ok: false, host: nil, message: "地址无效"))
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        capReq("GET", url, headers: req.allHTTPHeaderFields ?? [:])

        session.dataTask(with: req) { [weak self] data, resp, err in
            if let e = err as NSError? {
                self?.capErr(url, e)
                let msg = Self.describe(e)
                self?.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                                status: "失败", detail: msg, ok: false))
                completion(PingResult(base: base, ok: false, host: nil, message: msg))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            self?.capResp(url, status: code,
                          headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                          body: data)
            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                self?.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                                status: "200", detail: "", ok: true))
                completion(PingResult(base: base, ok: true,
                                      host: obj["host"] as? String, message: "正常"))
            } else if code == 401 {
                self?.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                                status: "401", detail: "令牌无效", ok: false))
                completion(PingResult(base: base, ok: false, host: nil, message: "令牌错误"))
            } else {
                self?.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                                status: "\(code)", detail: "", ok: false))
                completion(PingResult(base: base, ok: false, host: nil, message: "HTTP \(code)"))
            }
        }.resume()
    }

    // MARK: - 统一错误

    enum SBError: LocalizedError {
        case noCandidate
        case serverRejected(Int, String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .noCandidate:
                return "所有地址都连不上，检查电脑端是否运行、手机是否同 Wi-Fi"
            case .serverRejected(let code, let body):
                return "服务端拒绝（HTTP \(code)）：\(body)"
            case .network(let msg):
                return msg
            }
        }
    }

    static func describe(_ e: NSError) -> String {
        switch e.code {
        case NSURLErrorNotConnectedToInternet: return "无网络"
        case NSURLErrorCannotConnectToHost: return "连不上主机"
        case NSURLErrorTimedOut: return "超时"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: return "被 ATS 拦截"
        case NSURLErrorNetworkConnectionLost: return "连接中断"
        default: return e.localizedDescription
        }
    }

    // MARK: - 上传

    struct UploadResult {
        let savedName: String
        let bytes: Int64
        let viaLan: Bool
    }

    func upload(fileURL: URL,
                filename: String,
                progress: @escaping (Double) -> Void,
                completion: @escaping (Result<UploadResult, Error>) -> Void) {

        // 小文件这条通道本身有「失败后换下一个地址」的逻辑，
        // 这里只把顺序换掉：上次可用的排前面，手机走蜂窝网时少等一轮超时。
        let list = orderedCandidates()
        guard !list.isEmpty else {
            completion(.failure(SBError.noCandidate))
            return
        }
        attemptUpload(list: list, index: 0, fileURL: fileURL, filename: filename,
                      progress: progress, completion: completion)
    }

    private func attemptUpload(list: [String],
                               index: Int,
                               fileURL: URL,
                               filename: String,
                               progress: @escaping (Double) -> Void,
                               completion: @escaping (Result<UploadResult, Error>) -> Void) {

        guard index < list.count else {
            completion(.failure(SBError.noCandidate))
            return
        }

        let base = list[index]
        let isLan = (base == SBStore.lan)

        guard var comps = URLComponents(string: base + "/api/upload") else {
            attemptUpload(list: list, index: index + 1, fileURL: fileURL,
                          filename: filename, progress: progress, completion: completion)
            return
        }
        comps.queryItems = [URLQueryItem(name: "name", value: filename)]
        guard let url = comps.url else {
            attemptUpload(list: list, index: index + 1, fileURL: fileURL,
                          filename: filename, progress: progress, completion: completion)
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "file"
        req.setValue(encodedName, forHTTPHeaderField: "X-Filename")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device")

        SBLog.i(SBLog.Cat.http, "upload: name='\(filename)' size=\(Self.fileSize(fileURL)) B")
        SBLog.i(SBLog.Cat.http, "   candidate 顺序: \(list)")
        capReq("POST", url, headers: req.allHTTPHeaderFields ?? [:],
               bodyBytes: Int(Self.fileSize(fileURL)))

        var uploadTaskRef: URLSessionUploadTask?
        let task = session.uploadTask(with: req, fromFile: fileURL) { [weak self] data, resp, err in
            guard let self else { return }
            if let t = uploadTaskRef { self.dropObservers(uploadTask: t) }

            if let e = err as NSError? {
                self.capErr(url, e)
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                if e.domain == NSURLErrorDomain, e.code != NSURLErrorCancelled, index + 1 < list.count {
                    SBLog.w(SBLog.Cat.http, "换下一个地址重试")
                    self.attemptUpload(list: list, index: index + 1, fileURL: fileURL,
                                       filename: filename, progress: progress, completion: completion)
                    return
                }
                completion(.failure(SBError.network(msg)))
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            self.capResp(url, status: code,
                         headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                         body: data)

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "200", detail: "", ok: true))
                let saved = obj["saved"] as? String ?? filename
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
                self.rememberGood(base)
                completion(.success(UploadResult(savedName: saved, bytes: bytes, viaLan: isLan)))
                return
            }

            self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                           status: "\(code)", detail: String(body.prefix(120)), ok: false))
            // 5xx（如 Cloudflare 502/503/504）说明当前线路不可用，尝试切换备用地址
            if code >= 500, index + 1 < list.count {
                SBLog.w(SBLog.Cat.http, "HTTP \(code)，换下一个地址重试")
                self.attemptUpload(list: list, index: index + 1, fileURL: fileURL,
                                   filename: filename, progress: progress, completion: completion)
                return
            }
            completion(.failure(SBError.serverRejected(code, String(body.prefix(200)))))
        }
        uploadTaskRef = task

        let observer = TaskProgressObserver(uploadTask: task) { [weak self] p in
            progress(p)
            if p >= 1.0 { self?.dropObservers(uploadTask: task) }
        }
        observersLock.lock()
        observers.append(observer)
        observersLock.unlock()
        task.resume()
    }

    // MARK: - 地址选择

    /// 按「上次可用 → 局域网 → 公网」排序（通过 App Group 与分享扩展共享）
    func orderedCandidates() -> [String] {
        SBStore.orderedCandidates
    }

    /// 记录某个地址可用（写入 App Group，主 App 与扩展共享）
    func rememberGood(_ base: String) {
        SBStore.setLastGoodBase(base)
    }

    /// 依次尝试候选地址，返回第一个能连通的
    ///
    /// 每个地址单独算超时，局域网不通会很快失败（连接被拒/无路由），
    /// 公网慢一点但能兜住。
    func resolveBase(completion: @escaping (String?) -> Void) {
        let list = orderedCandidates()
        guard !list.isEmpty else {
            completion(nil)
            return
        }

        func attempt(_ i: Int) {
            guard i < list.count else {
                completion(nil)
                return
            }
            let base = list[i]
            guard let url = URL(string: base + "/api/ping") else {
                attempt(i + 1)
                return
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
            self.capReq("GET", url, headers: req.allHTTPHeaderFields ?? [:])

            session.dataTask(with: req) { data, resp, err in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let e = err as NSError? {
                    self.capErr(url, e)
                } else {
                    self.capResp(url, status: code,
                                 headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                                 body: nil)
                }
                if err == nil, code == 200 {
                    self.rememberGood(base)
                    completion(base)
                } else {
                    SBLog.w(SBLog.Cat.http, "resolveBase: \(base) 不可用，试下一个")
                    attempt(i + 1)
                }
            }.resume()
        }
        attempt(0)
    }

    private func dropObservers(uploadTask: URLSessionUploadTask) {
        observersLock.lock()
        observers.removeAll { $0.task === uploadTask }
        observersLock.unlock()
    }

    // MARK: - 分块上传（大文件 + 断点续传）

    /// 超过这个大小改走分块
    ///
    /// 小文件走一次性裸字节通道更省事；大文件必须分块，
    /// 否则公网会被 Cloudflare 的 100MB / 100 秒限制拦下，
    /// 而且断了只能从头再来。
    static let chunkThreshold: Int64 = 8 * 1024 * 1024

    /// 分块大小：局域网快、公网小（要在 100 秒内传完一块）
    static func chunkSize(forLan isLan: Bool) -> Int {
        isLan ? 4 * 1024 * 1024 : 1 * 1024 * 1024
    }

    // 取消标记
    private var cancelFlag = false
    private let cancelLock = NSLock()

    /// 取消当前上传
    func cancelUpload() {
        cancelLock.lock()
        cancelFlag = true
        cancelLock.unlock()
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    private func resetCancel() {
        cancelLock.lock()
        cancelFlag = false
        cancelLock.unlock()
    }

    private var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelFlag
    }

    // 分块会话缓存：key = "文件名|字节数|分块大小"（防止局域网 4MB 与公网 1MB 混用损坏文件）
    private static let chunkSessionsKey = "sb_chunk_sessions"

    private struct ChunkSession: Codable {
        let uploadId: String
        let name: String
        let size: Int64
        let chunkBytes: Int?
        var sent: [Int]
    }

    private func loadSessions() -> [String: ChunkSession] {
        guard let d = UserDefaults.standard.data(forKey: Self.chunkSessionsKey),
              let m = try? JSONDecoder().decode([String: ChunkSession].self, from: d)
        else { return [:] }
        return m
    }

    private func saveSessions(_ m: [String: ChunkSession]) {
        if let d = try? JSONEncoder().encode(m) {
            UserDefaults.standard.set(d, forKey: Self.chunkSessionsKey)
        }
    }

    /// 清掉所有分块会话记录（服务端残留由电脑端自行清理）
    func clearChunkSessions() {
        UserDefaults.standard.removeObject(forKey: Self.chunkSessionsKey)
    }

    /// 分块上传
    ///
    /// 断点续传的实现：把「已成功发送的块序号」存在本机，
    /// 同一文件（同名同大小）再次上传时从断点继续。
    /// 服务端的块文件按 uploadId 落盘，重发同一块是幂等的。
    func uploadChunked(fileURL: URL,
                       filename: String,
                       size: Int64,
                       isLan: Bool,
                       progress: @escaping (Double) -> Void,
                       completion: @escaping (Result<UploadResult, Error>) -> Void) {

        resetCancel()

        // 不要直接用 candidates.first（永远是局域网）。
        // 手机用蜂窝网时局域网必然不通，这里先探一次可用地址。
        resolveBase { [weak self] resolved in
            guard let self else { return }
            guard let base = resolved else {
                completion(.failure(SBError.noCandidate))
                return
            }

            // 到达这里说明已经探测过，用真实可用地址判断走哪条链路
            let reallyLan = (base == SBStore.lan)
            self.startChunkedTransfer(
                base: base,
                fileURL: fileURL,
                filename: filename,
                size: size,
                isLan: reallyLan,
                progress: progress,
                completion: completion
            )
        }
    }

    private func startChunkedTransfer(base: String,
                                      fileURL: URL,
                                      filename: String,
                                      size: Int64,
                                      isLan: Bool,
                                      progress: @escaping (Double) -> Void,
                                      completion: @escaping (Result<UploadResult, Error>) -> Void) {

        let chunkBytes = Self.chunkSize(forLan: isLan)
        let total = Int((size + Int64(chunkBytes) - 1) / Int64(chunkBytes))
        guard total > 0 else {
            completion(.failure(SBError.serverRejected(0, "文件为空")))
            return
        }

        // 找可复用的会话（必须同分块大小，防止局域网 4MB / 公网 1MB 混用导致合并损坏）
        let key = "\(filename)|\(size)|\(chunkBytes)"
        var sessions = loadSessions()
        var session: ChunkSession
        if let old = sessions[key], old.size == size, old.chunkBytes == chunkBytes {
            session = old
        } else {
            session = ChunkSession(uploadId: UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                                   name: filename, size: size, chunkBytes: chunkBytes, sent: [])
        }
        var sentSet = Set(session.sent.filter { $0 >= 0 && $0 < total })

        // 已经全部传过（上次卡在合并那一步），直接合并
        if sentSet.count == total {
            finishChunks(base: base, session: session, filename: filename,
                         size: size, isLan: isLan, completion: completion)
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            completion(.failure(SBError.serverRejected(0, "读不到文件")))
            return
        }

        var index = 0
        var retried = 0

        func cleanup() {
            try? handle.close()
        }

        func next() {
            if isCancelled {
                cleanup()
                completion(.failure(SBError.network("已取消")))
                return
            }
            // 跳过已发送的块
            while index < total, sentSet.contains(index) { index += 1 }
            if index >= total {
                cleanup()
                sessions[key] = session
                saveSessions(sessions)
                finishChunks(base: base, session: session, filename: filename,
                             size: size, isLan: isLan, completion: completion)
                return
            }

            let i = index
            let offset = UInt64(i) * UInt64(chunkBytes)
            let len = min(chunkBytes, Int(size - Int64(offset)))
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.read(upToCount: len), !data.isEmpty else {
                cleanup()
                completion(.failure(SBError.serverRejected(0, "读取第 \(i + 1) 块失败")))
                return
            }

            guard var comps = URLComponents(string: base + "/api/chunk") else {
                cleanup()
                completion(.failure(SBError.serverRejected(0, "地址无效")))
                return
            }
            comps.queryItems = [
                URLQueryItem(name: "uploadId", value: session.uploadId),
                URLQueryItem(name: "name", value: filename),
                URLQueryItem(name: "index", value: "\(i)"),
                URLQueryItem(name: "total", value: "\(total)")
            ]
            guard let url = comps.url else {
                cleanup()
                completion(.failure(SBError.serverRejected(0, "地址无效")))
                return
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 120
            req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = data

            // 分块很多时不能每块都记完整日志，会淹掉。只记每 10 块 + 首末块。
            let verbose = (i == 0 || i == total - 1 || i % 10 == 0)
            if verbose {
                capReq("POST", url,
                       headers: ["X-Token": SBStore.token,
                                 "Content-Type": "application/octet-stream"],
                       bodyBytes: data.count)
                SBLog.i(SBLog.Cat.http, "   分块 \(i + 1)/\(total) offset=\(offset) len=\(len)")
            }

            self.session.dataTask(with: req) { respData, resp, err in
                if self.isCancelled {
                    cleanup()
                    completion(.failure(SBError.network("已取消")))
                    return
                }

                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if verbose || code != 200 {
                    self.capResp(url, status: code,
                                 headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                                 body: respData)
                }
                var chunkOK = false
                if code == 200, let d = respData,
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   (obj["ok"] as? Bool) == true {
                    chunkOK = true
                }

                if chunkOK {
                    sentSet.insert(i)
                    session.sent = Array(sentSet)
                    sessions[key] = session
                    self.saveSessions(sessions)
                    retried = 0
                    index += 1
                    let done = Double(sentSet.count) / Double(total)
                    DispatchQueue.main.async { progress(done) }
                    next()
                    return
                }

                // 失败重试 2 次，仍不行就报错
                if retried < 2 {
                    retried += 1
                    if let e = err as NSError? {
                        self.capErr(url, e)
                    } else {
                        SBLog.e(SBLog.Cat.http, "分块 \(i + 1)/\(total) HTTP \(code)")
                    }
                    let msg = err != nil
                        ? Self.describe(err! as NSError)
                        : "HTTP \(code)"
                    self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                                   status: "重试", detail: msg, ok: false))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { next() }
                    return
                }

                cleanup()
                let body = respData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                SBLog.e(SBLog.Cat.http, "分块 \(i + 1)/\(total) 最终失败 HTTP \(code): \(body.prefix(160))")
                completion(.failure(SBError.serverRejected(
                    code, "第 \(i + 1)/\(total) 块失败 \(body.prefix(80))")))
            }.resume()
        }

        next()
    }

    /// 所有块到齐，让服务端合并
    private func finishChunks(base: String,
                              session: ChunkSession,
                              filename: String,
                              size: Int64,
                              isLan: Bool,
                              completion: @escaping (Result<UploadResult, Error>) -> Void) {
        guard var comps = URLComponents(string: base + "/api/chunk/complete") else {
            completion(.failure(SBError.serverRejected(0, "地址无效")))
            return
        }
        comps.queryItems = [URLQueryItem(name: "uploadId", value: session.uploadId)]
        guard let url = comps.url else {
            completion(.failure(SBError.serverRejected(0, "地址无效")))
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 300      // 合并大文件要时间
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device")
        req.setValue("0", forHTTPHeaderField: "Content-Length")

        SBLog.i(SBLog.Cat.http, "分块合并: uploadId=\(session.uploadId) name=\(filename) size=\(size)")
        capReq("POST", url, headers: req.allHTTPHeaderFields ?? [:], bodyBytes: 0)

        self.session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let e = err as NSError? {
                self.capErr(url, e)
                completion(.failure(SBError.network(Self.describe(e))))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            self.capResp(url, status: code,
                         headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                         body: data)

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                // 合并成功，清掉这个会话，下次同名文件从头开始
                var sessions = self.loadSessions()
                sessions.removeValue(forKey: "\(filename)|\(size)")
                self.saveSessions(sessions)

                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "200", detail: "合并完成", ok: true))
                let saved = obj["saved"] as? String ?? filename
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? size
                self.rememberGood(base)
                completion(.success(UploadResult(savedName: saved, bytes: bytes, viaLan: isLan)))
                return
            }

            self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                           status: "\(code)", detail: String(body.prefix(120)), ok: false))
            completion(.failure(SBError.serverRejected(code, "合并失败：\(body.prefix(100))")))
        }.resume()
    }

    // MARK: - 文件列表

    /// 服务端返回的文件条目
    ///
    /// Codable 是为了缓存列表：冷启动时先显示上次的结果，
    /// 拿到新数据再覆盖，避免每次打开都是空白。
    struct RemoteFile: Identifiable, Codable {
        let id: String
        let name: String
        let size: Int64
        let time: String
        let status: String
        let exists: Bool
        let path: String
    }

    func listFiles(via base: String,
                   completion: @escaping (Result<[RemoteFile], Error>) -> Void) {
        guard let url = URL(string: base + "/api/uploads") else {
            completion(.failure(SBError.serverRejected(0, "地址无效")))
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        capReq("GET", url, headers: req.allHTTPHeaderFields ?? [:])

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let e = err as NSError? {
                self.capErr(url, e)
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                completion(.failure(SBError.network(msg)))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            self.capResp(url, status: code,
                         headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                         body: data)
            guard code == 200, let d = data,
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let items = obj["items"] as? [[String: Any]] else {
                self.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                               status: "\(code)", detail: "", ok: false))
                completion(.failure(SBError.serverRejected(code, "读取列表失败")))
                return
            }

            let list: [RemoteFile] = items.compactMap { it in
                guard let id = it["id"] as? String,
                      let name = it["name"] as? String else { return nil }
                return RemoteFile(
                    id: id,
                    name: name,
                    size: (it["size"] as? NSNumber)?.int64Value ?? 0,
                    time: it["time"] as? String ?? "",
                    status: it["status"] as? String ?? "",
                    exists: it["exists"] as? Bool ?? false,
                    path: it["path"] as? String ?? ""
                )
            }
            self.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                           status: "200", detail: "\(list.count) 条", ok: true))
            completion(.success(list))
        }.resume()
    }

    // MARK: - 删除

    func delete(id: String,
                removeFile: Bool = true,
                via base: String,
                completion: @escaping (Result<Void, Error>) -> Void) {
        guard let url = URL(string: base + "/api/delete") else {
            completion(.failure(SBError.serverRejected(0, "地址无效")))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: Any] = ["id": id, "remove_file": removeFile]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        SBLog.i(SBLog.Cat.http, "delete: id=\(id) removeFile=\(removeFile)")
        capReq("POST", url, headers: req.allHTTPHeaderFields ?? [:],
               bodyBytes: req.httpBody?.count ?? 0)

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let e = err as NSError? {
                self.capErr(url, e)
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                completion(.failure(SBError.network(msg)))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            self.capResp(url, status: code,
                         headers: (resp as? HTTPURLResponse)?.allHeaderFields,
                         body: data)
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = (obj?["ok"] as? Bool) ?? false

            self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                           status: "\(code)", detail: ok ? "" : (obj?["message"] as? String ?? ""),
                           ok: ok))
            if ok { completion(.success(())) }
            else { completion(.failure(SBError.serverRejected(code, obj?["message"] as? String ?? ""))) }
        }.resume()
    }

    // MARK: - 下载地址

    /// 生成可直接打开的下载链接（服务端支持 token 走 query）
    func fileURL(id: String, via base: String) -> URL? {
        var comps = URLComponents(string: base + "/api/file")
        comps?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "token", value: SBStore.token)
        ]
        return comps?.url
    }

    // MARK: - 本地上传记录

    struct Record: Identifiable, Codable {
        var id = UUID()
        let name: String
        let bytes: Int64
        let date: Date
        let viaLan: Bool
        let success: Bool
        let note: String
    }

    private static let recordsKey = "sb_records"

    func loadRecords() -> [Record] {
        guard let d = UserDefaults.standard.data(forKey: SBUploader.recordsKey),
              let list = try? JSONDecoder().decode([Record].self, from: d) else { return [] }
        return list
    }

    func addRecord(_ r: Record) {
        var list = loadRecords()
        list.insert(r, at: 0)
        if list.count > 100 { list = Array(list.prefix(100)) }
        if let d = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(d, forKey: SBUploader.recordsKey)
        }
    }

    func clearRecords() {
        UserDefaults.standard.removeObject(forKey: SBUploader.recordsKey)
    }
}

/// 用 KVO 观察 uploadTask 的上传进度
final class TaskProgressObserver: NSObject {
    let task: URLSessionUploadTask
    private let progress: (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(uploadTask: URLSessionUploadTask, progress: @escaping (Double) -> Void) {
        self.task = uploadTask
        self.progress = progress
        super.init()
        observation = uploadTask.observe(\.countOfBytesSent) { [weak self] t, _ in
            guard let self else { return }
            let sent = t.countOfBytesSent
            let total = t.countOfBytesExpectedToSend
            guard total > 0 else { return }
            let p = Double(sent) / Double(total)
            DispatchQueue.main.async { self.progress(p) }
        }
    }
}

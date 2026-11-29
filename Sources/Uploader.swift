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

    // MARK: - 探活

    struct PingResult {
        let base: String
        let ok: Bool
        let host: String?
        let message: String
    }

    func ping(_ base: String, completion: @escaping (PingResult) -> Void) {
        guard let url = URL(string: base + "/api/ping") else {
            completion(PingResult(base: base, ok: false, host: nil, message: "地址无效"))
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")

        session.dataTask(with: req) { [weak self] data, resp, err in
            if let e = err as NSError? {
                let msg = Self.describe(e)
                self?.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                                status: "失败", detail: msg, ok: false))
                completion(PingResult(base: base, ok: false, host: nil, message: msg))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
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

        let list = SBStore.candidates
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
        req.setValue(filename, forHTTPHeaderField: "X-Filename")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device")

        let task = session.uploadTask(with: req, fromFile: fileURL) { [weak self] data, resp, err in
            guard let self else { return }

            if let e = err as NSError? {
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                if e.domain == NSURLErrorDomain, index + 1 < list.count {
                    self.attemptUpload(list: list, index: index + 1, fileURL: fileURL,
                                       filename: filename, progress: progress, completion: completion)
                    return
                }
                completion(.failure(SBError.network(msg)))
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "200", detail: "", ok: true))
                let saved = obj["saved"] as? String ?? filename
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
                completion(.success(UploadResult(savedName: saved, bytes: bytes, viaLan: isLan)))
                return
            }

            self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                           status: "\(code)", detail: String(body.prefix(120)), ok: false))
            completion(.failure(SBError.serverRejected(code, String(body.prefix(200)))))
        }

        let observer = TaskProgressObserver(uploadTask: task) { [weak self] p in
            progress(p)
            if p >= 1.0 { self?.dropObservers(uploadTask: task) }
        }
        observers.append(observer)
        task.resume()
    }

    private func dropObservers(uploadTask: URLSessionUploadTask) {
        observers.removeAll { $0.task === uploadTask }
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

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let e = err as NSError? {
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "GET", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                completion(.failure(SBError.network(msg)))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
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

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let e = err as NSError? {
                let msg = Self.describe(e)
                self.log(Trace(time: Date(), method: "POST", url: url.absoluteString,
                               status: "失败", detail: msg, ok: false))
                completion(.failure(SBError.network(msg)))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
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

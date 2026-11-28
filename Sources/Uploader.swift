import Foundation

/// 与服务端通信的轻量客户端
///
/// 地址与令牌来自 SBStore（App Group，用户在主 App 里填写），
/// 不打包进 IPA。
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

        session.dataTask(with: req) { data, resp, err in
            if let e = err as NSError? {
                let msg: String
                switch e.code {
                case NSURLErrorNotConnectedToInternet: msg = "无网络"
                case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut: msg = "连不上"
                case NSURLErrorAppTransportSecurityRequiresSecureConnection: msg = "被 ATS 拦截"
                default: msg = e.localizedDescription
                }
                completion(PingResult(base: base, ok: false, host: nil, message: msg))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                completion(PingResult(base: base, ok: true,
                                      host: obj["host"] as? String,
                                      message: "正常"))
            } else if code == 401 {
                completion(PingResult(base: base, ok: false, host: nil, message: "令牌错误"))
            } else {
                completion(PingResult(base: base, ok: false, host: nil, message: "HTTP \(code)"))
            }
        }.resume()
    }

    // MARK: - 上传

    enum UploadError: LocalizedError {
        case noCandidate
        case serverRejected(Int, String)

        var errorDescription: String? {
            switch self {
            case .noCandidate:
                return "所有地址都连不上，检查电脑端是否运行、手机是否同 Wi-Fi"
            case .serverRejected(let code, let body):
                return "服务端拒绝（HTTP \(code)）：\(body)"
            }
        }
    }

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
            completion(.failure(UploadError.noCandidate))
            return
        }
        attempt(list: list, index: 0, fileURL: fileURL, filename: filename,
                progress: progress, completion: completion)
    }

    private func attempt(list: [String],
                         index: Int,
                         fileURL: URL,
                         filename: String,
                         progress: @escaping (Double) -> Void,
                         completion: @escaping (Result<UploadResult, Error>) -> Void) {

        guard index < list.count else {
            completion(.failure(UploadError.noCandidate))
            return
        }

        let base = list[index]
        let isLan = (base == SBStore.lan)

        guard var comps = URLComponents(string: base + "/api/upload") else {
            attempt(list: list, index: index + 1, fileURL: fileURL,
                    filename: filename, progress: progress, completion: completion)
            return
        }
        comps.queryItems = [URLQueryItem(name: "name", value: filename)]
        guard let url = comps.url else {
            attempt(list: list, index: index + 1, fileURL: fileURL,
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
                if e.domain == NSURLErrorDomain, index + 1 < list.count {
                    self.attempt(list: list, index: index + 1, fileURL: fileURL,
                                 filename: filename, progress: progress, completion: completion)
                    return
                }
                completion(.failure(e))
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                let saved = obj["saved"] as? String ?? filename
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
                completion(.success(UploadResult(savedName: saved, bytes: bytes, viaLan: isLan)))
                return
            }

            completion(.failure(UploadError.serverRejected(code, String(body.prefix(200)))))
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

    // MARK: - 记录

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

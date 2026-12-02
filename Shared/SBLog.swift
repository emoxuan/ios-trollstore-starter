import Foundation

/// 全量日志：把每一步都记下来，出问题时不用猜。
///
/// 设计要点：
///   1. **落盘即时**。扩展随时可能被系统杀掉，只在内存里留一份等于没留。
///      每条日志立刻 append 到文件，杀进程也不丢。
///   2. **环形缓冲**。内存里保留最近 N 条供界面展示，文件不设上限但按需可清。
///   3. **分类 + 级别**。出问题能按 provider / file / http 过滤，不用翻几百行。
///   4. **主 App 也能读**。文件优先放 App Group 容器，主 App 的诊断页能一起看。
enum SBLog {

    enum Level: String {
        case debug = "DBG"
        case info  = "INF"
        case warn  = "WRN"
        case error = "ERR"
    }

    /// 分类常量。抓包时按这些分组看。
    enum Cat {
        static let life     = "life"      // 生命周期、版本
        static let config   = "config"    // 配置读取/写入
        static let provider = "provider"  // NSItemProvider 原始信息
        static let file     = "file"      // 文件读取每一步
        static let http     = "http"      // 网络请求/响应
        static let ui       = "ui"        // 界面状态
    }

    struct Line {
        let at: Date
        let level: Level
        let cat: String
        let text: String

        var formatted: String {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss.SSS"
            return "\(f.string(from: at)) \(SBLog.procTag) \(level.rawValue) [\(cat)] \(text)"
        }
    }

    /// 谁写的：app / ext
    ///
    /// 主 App 和扩展写同一个文件，没有这个标记就分不清哪行是谁的。
    static let procTag: String = {
        // 扩展进程的 bundle 是 .appex，主 App 是 .app
        let b = Bundle.main.bundleURL
        return b.pathExtension.lowercased() == "appex" ? "EXT" : "APP"
    }()

    // MARK: - 存储

    private static let lock = NSLock()
    private static var ring: [Line] = []
    private static let ringLimit = 3000

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// 日志文件位置。优先 App Group（主 App 可读），否则本进程临时目录。
    static var fileURL: URL {
        if let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SBStore.appGroup) {
            return base.appendingPathComponent("sb_diag.log")
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("sb_diag.log")
    }

    // MARK: - 写

    static func d(_ cat: String, _ text: String) { write(.debug, cat, text) }
    static func i(_ cat: String, _ text: String) { write(.info, cat, text) }
    static func w(_ cat: String, _ text: String) { write(.warn, cat, text) }
    static func e(_ cat: String, _ text: String) { write(.error, cat, text) }

    private static func write(_ level: Level, _ cat: String, _ text: String) {
        let line = Line(at: Date(), level: level, cat: cat, text: text)

        // 锁要包住「进环形缓冲 + 落盘」两步。
        // 只保护 ring 的话，两个线程的 appendToFile 会交错写同一文件，
        // 日志会串行。
        lock.lock()
        ring.append(line)
        if ring.count > ringLimit {
            ring.removeFirst(ring.count - ringLimit)
        }
        appendToFile(line.formatted)
        lock.unlock()
    }

    /// 立即落盘。失败就静默 —— 日志本身不能成为新的故障源。
    private static func appendToFile(_ s: String) {
        guard let data = (s + "\n").data(using: .utf8) else { return }
        let url = fileURL

        if !FileManager.default.fileExists(atPath: url.path) {
            try? data.write(to: url)
            return
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data)
    }

    // MARK: - 读

    /// 内存里的最近日志
    static func recent(limit: Int = 400) -> [Line] {
        lock.lock()
        defer { lock.unlock() }
        if ring.count <= limit { return ring }
        return Array(ring.suffix(limit))
    }

    /// 完整日志文本（优先读文件，包含重启之前的记录）
    ///
    /// **这个才是共享的**：App Group 可用时，主 App 和扩展写同一个
    /// sb_diag.log，所以这里能读到对方的日志。
    static func exportText(header: String = "") -> String {
        var out = ""
        if !header.isEmpty {
            out += header + "\n"
            out += String(repeating: "=", count: 60) + "\n\n"
        }

        let url = fileURL
        if let data = try? Data(contentsOf: url),
           let s = String(data: data, encoding: .utf8),
           !s.isEmpty {
            out += s
        } else {
            // 文件读不到就退回内存
            out += recent(limit: ringLimit).map { $0.formatted }.joined(separator: "\n")
        }
        return out
    }

    /// 界面显示用的文本：**内存 + 文件合并**
    ///
    /// 只读内存的话，App 里看不到扩展写的日志（反过来也一样），
    /// 而用户最需要看的恰恰是「扩展那边发生了什么」。
    ///
    /// 合并规则：以文件内容为骨架（含历史），把本进程内存里有但文件里
    /// 还没落盘的行补在末尾。去重按整行文本比对。
    static func mergedText(limit: Int = 4000) -> String {
        let mem = recent(limit: ringLimit).map { $0.formatted }

        let fileURL = self.fileURL
        var fileLines: [String] = []
        if let data = try? Data(contentsOf: fileURL),
           let s = String(data: data, encoding: .utf8) {
            fileLines = s.split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        }

        // 文件通常已包含内存里的大部分行，先取尾部 limit 行
        var merged = fileLines
        if merged.count > limit {
            merged = Array(merged.suffix(limit))
        }

        let existing = Set(merged)
        for l in mem where !existing.contains(l) {
            merged.append(l)
        }

        if merged.isEmpty {
            return mem.joined(separator: "\n")
        }
        return merged.joined(separator: "\n")
    }

    /// 当前进程自己的日志（调试用）
    static func ownText(limit: Int = 4000) -> String {
        recent(limit: limit).map { $0.formatted }.joined(separator: "\n")
    }

    /// 文件当前大小（给诊断页显示）
    static var fileSizeText: String {
        let url = fileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else {
            return "无"
        }
        return ByteCountFormatter.string(fromByteCount: n.int64Value, countStyle: .file)
    }

    /// 落盘文件是否落在 App Group 容器里（= 主 App 与扩展共享同一个）
    static var isSharedFile: Bool {
        fileURL.path.contains("/Shared/AppGroup/")
    }

    static func clear() {
        lock.lock()
        ring.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - 便捷

    /// 记一条错误，带上完整 NSError 链
    static func error(_ cat: String, _ what: String, _ err: Error?) {
        guard let e = err as NSError? else {
            write(.error, cat, what)
            return
        }
        var parts: [String] = []
        parts.append("\(what): \(e.localizedDescription)")
        parts.append("domain=\(e.domain) code=\(e.code)")
        if !e.userInfo.isEmpty {
            let kv = e.userInfo.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            parts.append("userInfo={\(kv)}")
        }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=[\(underlying.domain) \(underlying.code)] \(underlying.localizedDescription)")
        }
        write(.error, cat, parts.joined(separator: " | "))
    }
}

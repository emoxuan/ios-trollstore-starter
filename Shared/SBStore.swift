import Foundation

/// 配置存取：主 App 与分享扩展共享
///
/// 存储位置按优先级依次尝试，写的时候全部写一遍：
///   1. App Group 的 UserDefaults（标准做法，需 entitlements 生效）
///   2. App Group 容器里的 JSON 文件
///   3. 无沙盒环境下可写的共享路径
///
/// 令牌和服务器地址**不打包进 IPA**，由用户在主 App 首次填写。
enum SBStore {

    static let appGroup = "group.com.example.sharebridge"

    private static let kLan = "sb_lan"
    private static let kWan = "sb_wan"
    private static let kToken = "sb_token"
    private static let kLastGoodBase = "sb_last_good_base"
    private static let fileName = "sb_config.json"

    // MARK: - 后端探测

    /// App Group 是否可用（entitlements 真的生效时才有值）
    static var appGroupAvailable: Bool {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
        ) != nil
    }

    /// 可写的配置路径，按优先级排列
    static var candidatePaths: [URL] {
        var list: [URL] = []
        if let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
        ) {
            list.append(base.appendingPathComponent(fileName))
        }
        // 无沙盒时的共享位置
        list.append(URL(fileURLWithPath: "/var/mobile/Library/Preferences/\(fileName)"))
        // 各进程自己的临时目录（最后兜底）
        list.append(FileManager.default.temporaryDirectory.appendingPathComponent(fileName))
        return list
    }

    // MARK: - 数据模型

    private struct Payload: Codable {
        var lan: String?
        var wan: String?
        var token: String?

        var isEmpty: Bool {
            (lan ?? "").isEmpty && (wan ?? "").isEmpty && (token ?? "").isEmpty
        }
    }

    // MARK: - 读

    private static func read() -> Payload {
        // 1) App Group 的 UserDefaults
        if let d = UserDefaults(suiteName: appGroup) {
            let p = Payload(lan: d.string(forKey: kLan),
                            wan: d.string(forKey: kWan),
                            token: d.string(forKey: kToken))
            if !p.isEmpty { return p }
        }
        // 2) App Group / 共享路径文件
        for url in candidatePaths {
            if let data = try? Data(contentsOf: url),
               let p = try? JSONDecoder().decode(Payload.self, from: data),
               !p.isEmpty {
                return p
            }
        }
        // 3) 本进程自己的 UserDefaults
        //
        // 这一层是 App Group 失效时的保险：扩展可以自己存一份，
        // 这样即使主 App 写的读不到，用户在扩展里填一次也能用。
        let std = UserDefaults.standard
        let p = Payload(lan: std.string(forKey: kLan),
                        wan: std.string(forKey: kWan),
                        token: std.string(forKey: kToken))
        if !p.isEmpty { return p }

        return Payload()
    }

    // MARK: - 写

    /// 返回写入过程中遇到的错误描述（为空表示全部成功）
    @discardableResult
    private static func write(_ p: Payload) -> [String] {
        var errors: [String] = []

        if let d = UserDefaults(suiteName: appGroup) {
            d.set(p.lan, forKey: kLan)
            d.set(p.wan, forKey: kWan)
            d.set(p.token, forKey: kToken)
            d.synchronize()
        } else {
            errors.append("App Group UserDefaults 不可用")
        }

        // 本进程自己的 UserDefaults 也写一份
        let std = UserDefaults.standard
        std.set(p.lan, forKey: kLan)
        std.set(p.wan, forKey: kWan)
        std.set(p.token, forKey: kToken)
        std.synchronize()

        guard let data = try? JSONEncoder().encode(p) else {
            errors.append("编码失败")
            return errors
        }
        for url in candidatePaths {
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                errors.append("\(url.path): \(error.localizedDescription)")
            }
        }
        return errors
    }

    // MARK: - 局域网

    @discardableResult
    static func setLan(_ v: String) -> Bool {
        let t = normalizeURL(v)
        guard !t.isEmpty else { return false }
        var p = read()
        p.lan = t
        write(p)
        return true
    }

    static var lan: String { read().lan ?? "" }

    static func clearLan() {
        var p = read()
        p.lan = nil
        write(p)
    }

    // MARK: - 公网

    @discardableResult
    static func setWan(_ v: String) -> Bool {
        let raw = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            var p = read()
            p.wan = nil
            write(p)
            return true
        }
        let t = normalizeURL(raw)
        guard !t.isEmpty else { return false }
        var p = read()
        p.wan = t
        write(p)
        return true
    }

    static var wan: String { read().wan ?? "" }

    static func clearWan() {
        var p = read()
        p.wan = nil
        write(p)
    }

    // MARK: - 令牌

    @discardableResult
    static func setToken(_ v: String) -> Bool {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        var p = read()
        p.token = t
        write(p)
        return true
    }

    static var token: String { read().token ?? "" }

    static func clearToken() {
        var p = read()
        p.token = nil
        write(p)
    }

    // MARK: - 派生

    static var candidates: [String] {
        [lan, wan].filter { !$0.isEmpty }
    }

    /// 上次验证可用的地址（通过 App Group 在主 App 与分享扩展之间共享）
    static var lastGoodBase: String {
        if let d = UserDefaults(suiteName: appGroup),
           let s = d.string(forKey: kLastGoodBase), !s.isEmpty {
            return s
        }
        return UserDefaults.standard.string(forKey: kLastGoodBase) ?? ""
    }

    static func setLastGoodBase(_ base: String) {
        guard !base.isEmpty else { return }
        if let d = UserDefaults(suiteName: appGroup) {
            d.set(base, forKey: kLastGoodBase)
            d.synchronize()
        }
        UserDefaults.standard.set(base, forKey: kLastGoodBase)
    }

    /// 按「上次可用 → 局域网 → 公网」排序，避免蜂窝网每次先等局域网超时
    static var orderedCandidates: [String] {
        let all = candidates
        guard all.count > 1 else { return all }
        let last = lastGoodBase
        guard all.contains(last) else { return all }
        return [last] + all.filter { $0 != last }
    }

    static var ready: Bool {
        !candidates.isEmpty && !token.isEmpty
    }

    static var missingHint: String? {
        if candidates.isEmpty && token.isEmpty { return "请填写服务器地址和令牌" }
        if candidates.isEmpty { return "请填写至少一个服务器地址" }
        if token.isEmpty { return "请填写访问令牌" }
        return nil
    }

    // MARK: - 诊断

    /// 给扩展用的诊断信息：每条路径是否可读、大小多少
    static func diagnostics() -> String {
        var lines: [String] = []
        lines.append("App Group: \(appGroupAvailable ? "可用" : "不可用")")
        lines.append("地址数: \(candidates.count)，令牌长度: \(token.count)")

        let std = UserDefaults.standard
        let stdToken = std.string(forKey: kToken) ?? ""
        lines.append("本进程 UserDefaults 令牌长度: \(stdToken.count)")

        for url in candidatePaths {
            let exists = FileManager.default.fileExists(atPath: url.path)
            var size = "-"
            if exists,
               let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let n = attrs[.size] as? NSNumber {
                size = "\(n.intValue) B"
            }
            let readable = (try? Data(contentsOf: url)) != nil
            lines.append("\(exists ? "有" : "无")/\(readable ? "可读" : "不可读") \(size)  \(url.path)")
        }
        return lines.joined(separator: "\n")
    }

    /// 让扩展能够自己写入一份（App Group 读不到时的自救手段）
    @discardableResult
    static func saveManually(lan: String, wan: String, token: String) -> Bool {
        var p = read()
        if !lan.isEmpty { p.lan = normalizeURL(lan) }
        if !wan.isEmpty { p.wan = normalizeURL(wan) }
        if !token.isEmpty { p.token = token.trimmingCharacters(in: .whitespacesAndNewlines) }
        write(p)
        return true
    }

    // MARK: - URL 规范化

    /// 把用户输入整理成可用 URL
    ///
    /// 协议头的处理规则（这也是唯一合理的做法：请求必须有 scheme）：
    ///   用户显式写了 http:// 或 https:// → 尊重用户的选择
    ///   没写，且像局域网地址（IP/localhost/.local）→ 补 http://
    ///   没写，且是公网域名 → 补 https://（公网几乎都是 HTTPS）
    ///
    ///   "192.168.1.10:8737"          → http://192.168.1.10:8737
    ///   "http://192.168.1.10:8737/"  → http://192.168.1.10:8737
    ///   "  HTTPS://a.com/x/  "       → https://a.com/x
    ///   "bridge.example.com"         → https://bridge.example.com
    ///   "a.com"                      → https://a.com
    static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // 去掉粘贴时带进来的引号
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))

        let lower = s.lowercased()

        // 显式协议：原样保留
        if lower.hasPrefix("https://") {
            return finish(s, scheme: "https://")
        }
        if lower.hasPrefix("http://") {
            return finish(s, scheme: "http://")
        }
        // 协议相对写法 //host/path，按 https 处理
        if lower.hasPrefix("//") {
            return finish(String(s.dropFirst(2)), scheme: "https://")
        }

        // 没写协议：按地址形态推断
        let scheme = looksLikeLAN(s) ? "http://" : "https://"
        return finish(s, scheme: scheme)
    }

    /// 规范化尾部：去掉多余斜杠与空白，拼上协议头
    private static func finish(_ host: String, scheme: String) -> String {
        var s = host
        if scheme == "https://", s.lowercased().hasPrefix("https://") {
            s = String(s.dropFirst("https://".count))
        } else if scheme == "http://", s.lowercased().hasPrefix("http://") {
            s = String(s.dropFirst("http://".count))
        }

        while s.hasSuffix("/") { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        while s.contains("//") { s = s.replacingOccurrences(of: "//", with: "/") }

        if s.contains(" ") { return "" }

        return scheme + s
    }

    /// 判断是否像局域网地址：IPv4 字面量、localhost、.local 结尾
    static func looksLikeLAN(_ host: String) -> Bool {
        var h = host.lowercased()
        for prefix in ["http://", "https://", "//"] where h.hasPrefix(prefix) {
            h = String(h.dropFirst(prefix.count))
        }
        // 去掉端口与路径
        if let slash = h.firstIndex(of: "/") { h = String(h[..<slash]) }
        if let colon = h.firstIndex(of: ":") { h = String(h[..<colon]) }
        guard !h.isEmpty else { return false }

        if h == "localhost" { return true }
        if h.hasSuffix(".local") { return true }

        let parts = h.split(separator: ".")
        if parts.count == 4,
           parts.allSatisfy({ Int($0).map { n in n >= 0 && n <= 255 } ?? false }) {
            return true
        }
        return false
    }
}

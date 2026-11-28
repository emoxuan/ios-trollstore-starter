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
        // 兜底：临时目录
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
        // 1) UserDefaults
        if let d = UserDefaults(suiteName: appGroup) {
            let p = Payload(lan: d.string(forKey: kLan),
                            wan: d.string(forKey: kWan),
                            token: d.string(forKey: kToken))
            if !p.isEmpty { return p }
        }
        // 2) 文件
        for url in candidatePaths {
            if let data = try? Data(contentsOf: url),
               let p = try? JSONDecoder().decode(Payload.self, from: data),
               !p.isEmpty {
                return p
            }
        }
        return Payload()
    }

    // MARK: - 写

    private static func write(_ p: Payload) {
        if let d = UserDefaults(suiteName: appGroup) {
            d.set(p.lan, forKey: kLan)
            d.set(p.wan, forKey: kWan)
            d.set(p.token, forKey: kToken)
            d.synchronize()
        }
        guard let data = try? JSONEncoder().encode(p) else { return }
        for url in candidatePaths {
            try? data.write(to: url, options: .atomic)
        }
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

    static var ready: Bool {
        !candidates.isEmpty && !token.isEmpty
    }

    static var missingHint: String? {
        if candidates.isEmpty && token.isEmpty { return "请填写服务器地址和令牌" }
        if candidates.isEmpty { return "请填写至少一个服务器地址" }
        if token.isEmpty { return "请填写访问令牌" }
        return nil
    }

    // MARK: - URL 规范化

    /// 把用户随手输入的内容整理成可用 URL
    ///
    ///   "192.168.1.10:8737"          → http://192.168.1.10:8737
    ///   "http://192.168.1.10:8737/"  → http://192.168.1.10:8737
    ///   "  HTTPS://a.com/x/  "       → https://a.com/x
    ///   "a.com"                      → http://a.com
    static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // 去掉粘贴时带进来的引号
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))

        let lower = s.lowercased()
        var scheme = "http://"
        if lower.hasPrefix("https://") {
            scheme = "https://"
            s = String(s.dropFirst("https://".count))
        } else if lower.hasPrefix("http://") {
            s = String(s.dropFirst("http://".count))
        } else if lower.hasPrefix("//") {
            s = String(s.dropFirst(2))
        }

        while s.hasSuffix("/") { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        while s.contains("//") { s = s.replacingOccurrences(of: "//", with: "/") }

        // 含空格视为无效
        if s.contains(" ") { return "" }

        return scheme + s
    }
}

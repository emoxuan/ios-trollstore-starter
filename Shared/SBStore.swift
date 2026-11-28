import Foundation

/// 配置存取：主 App 与分享扩展通过 App Group 共享
///
/// 设计要点：
///   - 令牌和服务器地址**不打包进 IPA**，由用户在主 App 首次填写
///   - 存在 App Group 的 UserDefaults 里，扩展读同一份
///   - 这样公开仓库的任何产物都不含凭据
enum SBStore {

    static let appGroup = "group.com.example.sharebridge"

    private static let kLan = "sb_lan"
    private static let kWan = "sb_wan"
    private static let kToken = "sb_token"

    /// App Group 是否真的可用
    ///
    /// 这个判断很重要：如果 App Group 失效（entitlements 没生效），
    /// 主 App 和扩展会各自退回标准 UserDefaults，**互相看不到配置**，
    /// 表现为扩展提示"还没配置"。这里显式暴露出来便于排查。
    static var appGroupAvailable: Bool {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
        ) != nil
    }

    /// App Group 不可用时退化为标准 UserDefaults（仅本进程可见）
    private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }

    // MARK: - 局域网地址

    @discardableResult
    static func setLan(_ v: String) -> Bool {
        let t = normalizeURL(v)
        guard !t.isEmpty else { return false }
        defaults.set(t, forKey: kLan)
        defaults.synchronize()
        return true
    }

    static var lan: String {
        (defaults.string(forKey: kLan) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 公网地址

    @discardableResult
    static func setWan(_ v: String) -> Bool {
        let t = normalizeURL(v)
        guard !t.isEmpty else { return false }
        defaults.set(t, forKey: kWan)
        defaults.synchronize()
        return true
    }

    static var wan: String {
        (defaults.string(forKey: kWan) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 令牌

    @discardableResult
    static func setToken(_ v: String) -> Bool {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        defaults.set(t, forKey: kToken)
        defaults.synchronize()
        return true
    }

    static var token: String {
        (defaults.string(forKey: kToken) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clearToken() {
        defaults.removeObject(forKey: kToken)
        defaults.synchronize()
    }

    // MARK: - 派生

    /// 候选地址：局域网优先，公网兜底
    static var candidates: [String] {
        [lan, wan].filter { !$0.isEmpty }
    }

    /// 是否能开始上传
    static var ready: Bool {
        !candidates.isEmpty && !token.isEmpty
    }

    /// 缺什么，返回给 UI 提示
    static var missingHint: String? {
        if candidates.isEmpty && token.isEmpty { return "请填写服务器地址和令牌" }
        if candidates.isEmpty { return "请填写至少一个服务器地址" }
        if token.isEmpty { return "请填写访问令牌" }
        return nil
    }

    // MARK: - 工具

    /// 补全协议头、去掉尾部斜杠
    static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            // 填的是纯 IP 或域名时补 http://，端口由用户自己写
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// 形如 "主机:端口" 的快捷填法：只有主机和端口时按 http 处理
    static func looksLikeLAN(_ url: String) -> Bool {
        let lower = url.lowercased()
        if lower.hasPrefix("https://") { return false }
        // 排除公网域名（含点但不像 IP 的）
        let host = lower
            .replacingOccurrences(of: "http://", with: "")
            .split(separator: ":").first.map(String.init) ?? ""
        let parts = host.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ Int($0).map { n in n >= 0 && n <= 255 } ?? false }) {
            return true
        }
        return lower.contains(".local") || host == "localhost"
    }
}

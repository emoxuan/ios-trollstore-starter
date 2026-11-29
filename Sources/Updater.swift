import Foundation
import UIKit

/// 自我更新：检查 GitHub Releases 的最新版本，并可一键交给 TrollStore 安装
///
/// 不依赖 GitHub API（有匿名限流，随时会 403）：
/// 走 `releases/latest` 的 302 跳转，从 Location 里取 tag 名，稳定且无限制。
final class SBUpdater {

    static let shared = SBUpdater()

    /// 仓库地址，换仓库时改这里
    static let repo = "emoxuan/ios-trollstore-starter"

    private init() {}

    // MARK: - 当前版本

    /// 显示用版本，如 "2.1.4"
    static var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    /// 构建号，如 "1"
    static var currentBuild: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?"
    }

    /// 完整版本串，如 "2.1.4 (1)"
    static var currentVersionFull: String {
        "\(currentVersion) (\(currentBuild))"
    }

    // MARK: - 检查更新

    struct UpdateInfo {
        let latestVersion: String
        let latestTag: String
        let releasePage: URL
        let ipaURL: URL?
        let isNewer: Bool
        let notes: String
    }

    enum CheckError: LocalizedError {
        case network(String)
        case noRelease
        case parseFailed

        var errorDescription: String? {
            switch self {
            case .network(let m): return m
            case .noRelease: return "还没有发布过版本"
            case .parseFailed: return "无法解析版本信息"
            }
        }
    }

    /// 检查最新版本
    func check(completion: @escaping (Result<UpdateInfo, Error>) -> Void) {
        guard let url = URL(string: "https://github.com/\(Self.repo)/releases/latest") else {
            completion(.failure(CheckError.parseFailed))
            return
        }

        // 不跟随跳转，只读 Location
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)

        session.dataTask(with: url) { [weak self] _, resp, err in
            guard let self else { return }

            if let e = err as NSError? {
                completion(.failure(CheckError.network(Self.describe(e))))
                return
            }

            guard let http = resp as? HTTPURLResponse else {
                completion(.failure(CheckError.parseFailed))
                return
            }

            // 302 → Location 里带 tag
            guard let loc = http.value(forHTTPHeaderField: "Location"),
                  let tag = loc.components(separatedBy: "/releases/tag/").last,
                  !tag.isEmpty else {
                // 没有跳转说明还没有 release
                completion(.failure(CheckError.noRelease))
                return
            }

            let cleanedTag = tag.removingPercentEncoding ?? tag
            let latest = Self.parseVersion(from: cleanedTag)
            let newer = Self.isNewer(latest: latest, current: Self.currentVersion)

            let pageURL = URL(string: "https://github.com/\(Self.repo)/releases/tag/\(cleanedTag)")
                ?? URL(string: "https://github.com/\(Self.repo)/releases")!

            // 附件地址遵循固定命名规则
            let ipaURL = URL(string:
                "https://github.com/\(Self.repo)/releases/download/\(cleanedTag)/\(cleanedTag).ipa")

            self.fetchNotes(tag: cleanedTag) { notes in
                completion(.success(UpdateInfo(
                    latestVersion: latest,
                    latestTag: cleanedTag,
                    releasePage: pageURL,
                    ipaURL: ipaURL,
                    isNewer: newer,
                    notes: notes
                )))
            }
        }.resume()
    }

    /// 从 tag 里抠出版本号：ShareBridge-v2.1.4-b1-ad0a687 → 2.1.4
    static func parseVersion(from tag: String) -> String {
        guard let r = tag.range(of: #"v(\d+\.\d+(?:\.\d+)?)"#, options: .regularExpression) else {
            return tag
        }
        return String(tag[r].dropFirst())   // 去掉开头的 v
    }

    /// 语义化比较：a > b 返回 true
    static func isNewer(latest: String, current: String) -> Bool {
        let a = latest.split(separator: ".").compactMap { Int($0) }
        let b = current.split(separator: ".").compactMap { Int($0) }
        guard !a.isEmpty, !b.isEmpty else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// 抓 Release 正文里的「这版改了什么」，用于在 App 内预览更新内容
    private func fetchNotes(tag: String, completion: @escaping (String) -> Void) {
        // 正文在 tag 页面里，expanded_assets 只有附件列表
        guard let page = URL(string: "https://github.com/\(Self.repo)/releases/tag/\(tag)") else {
            completion("")
            return
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        URLSession(configuration: cfg).dataTask(with: page) { data, _, _ in
            guard let data, let html = String(data: data, encoding: .utf8) else {
                completion("")
                return
            }
            completion(Self.extractNotes(html))
        }.resume()
    }

    /// 从 HTML 里粗略提取 release 正文前几行
    static func extractNotes(_ html: String) -> String {
        guard let bodyStart = html.range(of: "markdown-body") else { return "" }
        let tail = html[bodyStart.upperBound...]
        guard let end = tail.range(of: "</div>") else { return "" }
        var raw = String(tail[..<end.lowerBound])

        // 去掉标签
        raw = raw.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        // HTML 实体
        let entities = ["&lt;": "<", "&gt;": ">", "&amp;": "&", "&quot;": "\"", "&#39;": "'", "&nbsp;": " "]
        for (k, v) in entities { raw = raw.replacingOccurrences(of: k, with: v) }
        // 压缩空白
        raw = raw.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        raw = raw.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // 只留前 12 行，够看改了啥
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.prefix(12).joined(separator: "\n")
    }

    static func describe(_ e: NSError) -> String {
        switch e.code {
        case NSURLErrorNotConnectedToInternet: return "无网络"
        case NSURLErrorTimedOut: return "连接超时"
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return "连不上 GitHub"
        default: return e.localizedDescription
        }
    }

    // MARK: - 安装

    /// 用 TrollStore 的 URL Scheme 直接安装
    ///
    /// apple-magnifier://install?url=<IPA_URL>
    /// TrollStore 1.3+ 支持，会自动走它自己的安装流程（可覆盖安装）。
    @discardableResult
    func installWithTrollStore(ipaURL: URL) -> Bool {
        var comps = URLComponents()
        comps.scheme = "apple-magnifier"
        comps.host = "install"
        comps.queryItems = [URLQueryItem(name: "url", value: ipaURL.absoluteString)]
        guard let url = comps.url else { return false }

        guard UIApplication.shared.canOpenURL(url) else { return false }
        UIApplication.shared.open(url)
        return true
    }

    /// 兜底：打开 Release 页面让用户手动下载
    func openReleasePage(_ url: URL) {
        UIApplication.shared.open(url)
    }
}

/// 阻止 URLSession 自动跟随跳转，以便读取 Location
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 返回 nil 表示不跟随
        completionHandler(nil)
    }
}

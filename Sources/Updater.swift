import Foundation
import UIKit

/// 自我更新：检查 GitHub Releases 的最新版本，并可一键交给 TrollStore 安装
///
/// **不用 GitHub REST API**（匿名 60 次/小时/IP，实测会被打满 → 403）。
/// 分两级：
///
///   1. `releases.atom` —— 不限流，第一条就是最新 release 的 tag。
///      缺点是没有附件列表，但我们的 tag 名 == 文件名，可以推导。
///   2. `releases/latest` 的 302 Location —— 兜底。
///      依赖 GitHub 对「latest」的内部判断，tag 不规范时可能跳错页。
///
/// 任一成功即可。实测两者都指向同一个 tag。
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
        checkViaAtom { [weak self] result in
            switch result {
            case .success(let info):
                completion(.success(info))
            case .failure(let atomErr):
                guard let self else { return }
                self.checkViaLatestRedirect { r2 in
                    switch r2 {
                    case .success(let info):
                        completion(.success(info))
                    case .failure:
                        // 两个都失败：报 atom 的原因（更可能说明真实问题）
                        completion(.failure(atomErr))
                    }
                }
            }
        }
    }

    // MARK: - 方式一：atom（不限流）

    private func checkViaAtom(completion: @escaping (Result<UpdateInfo, Error>) -> Void) {
        guard let url = URL(string:
            "https://github.com/\(Self.repo)/releases.atom") else {
            completion(.failure(CheckError.parseFailed))
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("ShareBridge", forHTTPHeaderField: "User-Agent")
        req.setValue("application/atom+xml", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }

            if let e = err as NSError? {
                completion(.failure(CheckError.network(Self.describe(e))))
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let data,
                  let xml = String(data: data, encoding: .utf8),
                  let tag = Self.firstEntryTitle(in: xml) else {
                completion(.failure(CheckError.noRelease))
                return
            }

            self.buildInfo(tag: tag, completion: completion)
        }.resume()
    }

    /// 取 atom 里第一个 <entry> 的 <title>
    ///
    /// 注意：`<feed>` 自己也有一个 `<title>`，必须先定位 `<entry>`
    /// 再往后找 title，否则会拿到 "Release notes from xxx"。
    static func firstEntryTitle(in xml: String) -> String? {
        guard let entryRange = xml.range(of: "<entry>") else { return nil }
        let tail = xml[entryRange.lowerBound...]
        guard let titleRange = tail.range(of: "<title>") else { return nil }
        guard let endRange = tail.range(of: "</title>",
                                        range: titleRange.upperBound..<tail.endIndex) else {
            return nil
        }
        let raw = String(tail[titleRange.upperBound..<endRange.lowerBound])
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: - 方式二：/releases/latest 的 302（兜底）

    private func checkViaLatestRedirect(completion: @escaping (Result<UpdateInfo, Error>) -> Void) {
        guard let url = URL(string:
            "https://github.com/\(Self.repo)/releases/latest") else {
            completion(.failure(CheckError.parseFailed))
            return
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)

        session.dataTask(with: url) { [weak self] _, resp, err in
            guard let self else { return }

            if let e = err as NSError? {
                completion(.failure(CheckError.network(Self.describe(e))))
                return
            }

            guard let http = resp as? HTTPURLResponse,
                  let loc = http.value(forHTTPHeaderField: "Location"),
                  let tag = loc.components(separatedBy: "/releases/tag/").last,
                  !tag.isEmpty else {
                completion(.failure(CheckError.noRelease))
                return
            }

            self.buildInfo(tag: tag.removingPercentEncoding ?? tag,
                           completion: completion)
        }.resume()
    }

    // MARK: - 组装结果

    private func buildInfo(tag cleanedTag: String,
                           completion: @escaping (Result<UpdateInfo, Error>) -> Void) {
        let latest = Self.parseVersion(from: cleanedTag)
        let newer = Self.isNewer(latest: latest, current: Self.currentVersion)

        let pageURL = URL(string:
            "https://github.com/\(Self.repo)/releases/tag/\(cleanedTag)")
            ?? URL(string: "https://github.com/\(Self.repo)/releases")!

        // 附件地址遵循固定命名规则：tag == 文件名（去掉 .ipa）
        let ipaURL = URL(string:
            "https://github.com/\(Self.repo)/releases/download/\(cleanedTag)/\(cleanedTag).ipa")

        fetchNotes(tag: cleanedTag) { notes in
            completion(.success(UpdateInfo(
                latestVersion: latest,
                latestTag: cleanedTag,
                releasePage: pageURL,
                ipaURL: ipaURL,
                isNewer: newer,
                notes: notes
            )))
        }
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
    /// `apple-magnifier://install?url=<IPA_URL>`
    /// TrollStore 1.3+ 会接管系统「放大器」的 scheme，走它自己的安装流程。
    ///
    /// ⚠️ **不可靠，已降级为兜底。** 原因：
    ///
    /// `apple-magnifier` 是**系统放大器 App 自带的 scheme**
    /// （com.apple.Magnifier 的 Info.plist 里注册的）。
    /// TrollStore 靠替换 LaunchServices 的注册来抢这个 scheme，
    /// 但两者都声明了它，谁赢取决于注册顺序：
    ///
    ///   - 设备重启后，若 TrollStore 的注册没重新生效 → 跳进「放大器」
    ///   - 图标缓存重建（Rebuild Icon Cache）后同理
    ///   - 装了多个 TrollStore 版本 / 持久化助手没装好时也会失效
    ///
    /// 实测这台 iPad（iOS 16.4.1 + TrollStore 2.1）就是跳进了放大器。
    /// 社区项目 AppStore++ 也专门加过「检测 apple-magnifier 到底归谁」的逻辑。
    ///
    /// 所以安装流程改成三级：
    ///   1. 把 IPA 存进 Documents，弹系统分享面板 → 用户选 TrollStore
    ///      （TrollStore 注册了 com.apple.itunes.ipa 文档类型，
    ///       分享面板里一定会出现，这条路最稳）
    ///   2. 试 apple-magnifier://install
    ///   3. 打开 Release 页面手动下载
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

    /// 把远端 IPA 下载到本地 Documents，返回文件 URL
    ///
    /// 为什么要下载到本地再分享，而不是直接把远端 URL 丢给分享面板：
    /// 分享面板给的是「文件」，远端 https URL 会被当成链接，
    /// TrollStore 收不到可安装的 IPA。必须是本地的 .ipa 文件。
    func downloadIPA(from remote: URL,
                     attempt: Int = 1,
                     progress: ((Double) -> Void)? = nil,
                     completion: @escaping (Result<URL, Error>) -> Void) {
        // 走 CDN 直链这一步在国内网络下**偶发超时**（实测用户第一次点失败、
        // 第二次成功）。所以失败后自动重试，最多 3 次，间隔递增。
        //
        // 为什么要重试而不是直接放弃：
        //   这个下载是 1.4 MB 的小文件，网络抖动导致的失败占绝大多数，
        //   重试一次就成的概率很高。直接弹「请手动下载」体验太差。
        let maxAttempts = 3

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        // 别用缓存：重试时如果拿到半截缓存会一直失败
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        let dlSession = URLSession(configuration: cfg)
        var obs: NSKeyValueObservation?
        let task = dlSession.downloadTask(with: remote) { tmp, resp, err in
            obs?.invalidate()
            obs = nil
            func retryOrFail(_ reason: Error) {
                if attempt < maxAttempts {
                    let delay = Double(attempt) * 1.5      // 1.5s, 3s
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                        self.downloadIPA(from: remote,
                                         attempt: attempt + 1,
                                         progress: progress,
                                         completion: completion)
                    }
                } else {
                    completion(.failure(reason))
                }
            }

            if let e = err as NSError? {
                retryOrFail(CheckError.network(Self.describe(e)))
                return
            }

            guard let http = resp as? HTTPURLResponse else {
                retryOrFail(CheckError.network("没有收到服务器响应"))
                return
            }

            guard http.statusCode == 200 else {
                // 4xx/5xx 里的 5xx 可以重试，4xx 重试也没用，但为了简单一起重试
                retryOrFail(CheckError.network("下载失败（HTTP \(http.statusCode)）"))
                return
            }

            guard let tmp else {
                retryOrFail(CheckError.network("下载没有产生文件"))
                return
            }

            let name = remote.lastPathComponent.isEmpty
                ? "ShareBridge-update.ipa" : remote.lastPathComponent

            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory,
                                     in: .userDomainMask).first else {
                completion(.failure(CheckError.network("找不到 Documents 目录")))
                return
            }

            let dest = docs.appendingPathComponent(name)
            try? fm.removeItem(at: dest)
            do {
                try fm.moveItem(at: tmp, to: dest)
                completion(.success(dest))
            } catch {
                completion(.failure(error))
            }
        }

        if let progress {
            obs = task.progress.observe(\.fractionCompleted) { p, _ in
                DispatchQueue.main.async { progress(p.fractionCompleted) }
            }
        }

        task.resume()
        dlSession.finishTasksAndInvalidate()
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

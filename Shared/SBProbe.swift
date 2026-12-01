import Foundation
import UniformTypeIdentifiers

/// NSItemProvider / NSExtensionItem 全量抓取。
///
/// 为什么需要这个：分享扩展能拿到什么，完全取决于上游 App 怎么给。
/// 不同来源（文件 App / 相册 / 第三方 App / iCloud）给的
/// registeredTypeIdentifiers 差别很大，而这是**唯一**能决定
/// 该走哪条读取路径的依据。
///
/// 以前只能靠猜，现在把真实数据全打印出来。
enum SBProbe {

    /// 把一个 NSExtensionItem 的完整信息整理成多行文本
    static func describeItem(_ item: NSExtensionItem, index: Int) -> [String] {
        var out: [String] = []
        out.append("── Item #\(index) ──")

        if let attr = item.attributedContentText {
            out.append("  attributedContentText: \(attr.string.prefix(200))")
        } else {
            out.append("  attributedContentText: (nil)")
        }

        if let attr = item.attributedTitle {
            out.append("  attributedTitle: \(attr.string.prefix(200))")
        } else {
            out.append("  attributedTitle: (nil)")
        }

        let userInfoKeys = (item.userInfo ?? [:]).keys.map { "\($0)" }
        out.append("  userInfo keys: \(userInfoKeys.isEmpty ? "(空)" : userInfoKeys.joined(separator: ", "))")

        let count = item.attachments?.count ?? 0
        out.append("  attachments: \(count) 个")
        return out
    }

    /// 把一个 NSItemProvider 的完整信息整理成多行文本
    static func describeProvider(_ p: NSItemProvider, index: Int) -> [String] {
        var out: [String] = []
        out.append("── Provider #\(index) ──")

        let ids = p.registeredTypeIdentifiers
        out.append("  registeredTypeIdentifiers (\(ids.count)):")

        // 每个 identifier 都要展开：UTType 的父类型链决定了它能不能被当成
        // image / movie / fileURL / data 处理
        for id in ids {
            if let t = UTType(id) {
                let supers = t.supertypes
                    .map { $0.identifier }
                    .sorted()
                    .joined(separator: " < ")
                out.append("    • \(id)")
                out.append("        desc=\(t.localizedDescription ?? "-")")
                out.append("        conforms=\(supers.isEmpty ? "-" : supers)")
            } else {
                out.append("    • \(id)  (无法构造 UTType)")
            }
        }

        if let name = p.suggestedName, !name.isEmpty {
            out.append("  suggestedName: \(name)")
        } else {
            out.append("  suggestedName: (nil)")
        }

        // 关键：实际能不能按这几类加载。这是决定分支的依据。
        let probes: [UTType] = [.fileURL, .image, .movie, .pdf, .audio, .data,
                                .item, .content, .text, .plainText, .url,
                                .folder, .zip, .archive]
        var hits: [String] = []
        for t in probes {
            if p.hasItemConformingToTypeIdentifier(t.identifier) {
                hits.append(t.identifier)
            }
        }
        out.append("  hasItemConformingTo (\(hits.count)):")
        for h in hits {
            out.append("    ✓ \(h)")
        }
        if hits.isEmpty {
            out.append("    (一个都不匹配 —— 这就是问题所在)")
        }

        return out
    }

    /// 一次抓完所有 provider
    static func describeAll(_ items: [NSExtensionItem]) -> [String] {
        var out: [String] = []
        out.append("NSExtensionItem 总数: \(items.count)")

        for (i, it) in items.enumerated() {
            out.append(contentsOf: describeItem(it, index: i))
        }

        let providers = items.compactMap { $0.attachments }.flatMap { $0 }
        out.append("")
        out.append("NSItemProvider 总数: \(providers.count)")

        for (i, p) in providers.enumerated() {
            out.append(contentsOf: describeProvider(p, index: i))
        }
        return out
    }

    /// 描述一个 URL 的完整状态：存在吗、多大、是不是 iCloud、可读吗
    static func describeURL(_ url: URL, label: String) -> [String] {
        var out: [String] = []
        out.append("── \(label) ──")
        out.append("  path: \(url.path)")
        out.append("  isFileURL: \(url.isFileURL)")

        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        out.append("  exists: \(exists)\(exists ? (isDir.boolValue ? " (目录)" : " (文件)") : "")")

        if exists {
            if let attrs = try? fm.attributesOfItem(atPath: url.path) {
                if let n = attrs[.size] as? NSNumber {
                    out.append("  size: \(n.int64Value) B")
                }
                if let d = attrs[.modificationDate] as? Date {
                    out.append("  mtime: \(d)")
                }
                if let t = attrs[.type] as? FileAttributeType {
                    out.append("  type: \(t.rawValue)")
                }
            }

            // iCloud 相关属性
            if let v = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
                .isRegularFileKey, .fileSizeKey, .isReadableKey]) {
                out.append("  isUbiquitous: \(v.isUbiquitousItem.map(String.init) ?? "-")")
                if let st = v.ubiquitousItemDownloadingStatus {
                    out.append("  downloadStatus: \(statusName(st))")
                }
                out.append("  isReadable: \(v.isReadable.map(String.init) ?? "-")")
            }

            // 真读一下，看能不能读到数据。
            // 只对小文件做 —— 大文件（几百 MB）全读进内存会把扩展撑爆。
            let scoped = url.startAccessingSecurityScopedResource()
            var probeSize: Int64 = 0
            if let a = try? fm.attributesOfItem(atPath: url.path),
               let n = a[.size] as? NSNumber {
                probeSize = n.int64Value
            }
            let cap: Int64 = 4 * 1024 * 1024   // 4 MB 以上只测能否打开
            var readable = false
            if probeSize <= cap {
                readable = (try? Data(contentsOf: url)) != nil
            } else {
                if let h = try? FileHandle(forReadingFrom: url) {
                    readable = true
                    try? h.close()
                }
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            out.append("  securityScopedGranted: \(scoped)")
            out.append("  canReadData: \(readable)\(probeSize > cap ? " (大文件，仅测可打开)" : "")")

            // 是不是「地址包装」小文件（只对小文件做）
            if probeSize > 0, probeSize <= 8192,
               let d = try? Data(contentsOf: url),
               let inner = SBWrap.decodeFileURL(d) {
                out.append("  ⚠️ 这是一个 URL 包装文件 → \(inner.path)")
            }
        }
        return out
    }

    private static func statusName(_ s: URLUbiquitousItemDownloadingStatus) -> String {
        switch s {
        case .current: return "current(已下载)"
        case .downloaded: return "downloaded"
        case .notDownloaded: return "notDownloaded(占位符)"
        default: return "unknown(\(s.rawValue))"
        }
    }
}

/// 「地址包装」识别：系统对 public.file-url 调 loadFileRepresentation 时，
/// 返回的是这条 URL 自身的序列化（bplist 或纯文本）。
enum SBWrap {

    /// 从一段数据里解出 file:// URL
    static func decodeFileURL(_ data: Data) -> URL? {
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil),
           let u = firstFileURL(in: plist) {
            return u
        }
        if let text = String(data: data, encoding: .utf8) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = URL(string: t), u.isFileURL { return u }
        }
        return nil
    }

    /// loadItem 给回来的对象类型不固定
    static func decodeItem(_ item: Any?) -> URL? {
        if let u = item as? URL { return u.isFileURL ? u : nil }
        if let u = item as? NSURL { return u.isFileURL ? (u as URL) : nil }
        if let s = item as? String, let u = URL(string: s), u.isFileURL { return u }
        guard let d = item as? Data, !d.isEmpty else { return nil }
        return decodeFileURL(d)
    }

    static func firstFileURL(in value: Any) -> URL? {
        if let s = value as? String {
            if let u = URL(string: s), u.isFileURL { return u }
            return nil
        }
        if let arr = value as? [Any] {
            for e in arr {
                if let u = firstFileURL(in: e) { return u }
            }
        }
        if let dict = value as? [String: Any] {
            for v in dict.values {
                if let u = firstFileURL(in: v) { return u }
            }
        }
        if let d = value as? Data { return decodeFileURL(d) }
        return nil
    }

    /// 拆开任意 plist / 文本内容，给日志用
    static func describeContent(_ data: Data) -> String {
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) {
            return "plist: \(plist)"
        }
        if let s = String(data: data, encoding: .utf8) {
            return "text: \(s.prefix(400))"
        }
        return "binary, \(data.count) B, head=\(data.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " "))"
    }
}

import UIKit
import UniformTypeIdentifiers

/// 分享扩展：把文件 POST 到 ShareBridge
///
/// 配置来源：主 App 通过 App Group 写入。
/// 若 App Group 在 TrollStore 环境下读不到（已知问题），
/// 扩展会自动切到「内嵌配置」模式，让用户当场填一次，并存在本进程自己的
/// UserDefaults 里，下次直接可用。
class ShareViewController: UIViewController {

    // UI
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let detailLabel = UILabel()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private let closeButton = UIButton(type: .system)

    // 内嵌配置控件
    private let lanField = UITextField()
    private let wanField = UITextField()
    private let tokenField = UITextField()
    private let saveButton = UIButton(type: .system)
    private var configBox: UIStackView!

    private var uploadTask: URLSessionUploadTask?
    private var pendingFile: URL?
    private var pendingName = ""
    private var pendingSize: Int64 = 0
    private var attemptIndex = 0
    private var candidates: [String] = []

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: nil, delegateQueue: nil)
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()

        if SBStore.ready {
            configBox.isHidden = true
            statusLabel.text = "正在读取文件…"
            readSharedFile()
        } else {
            // 读不到主 App 的配置 → 当场填
            showInlineConfig()
        }
    }

    // MARK: - UI 搭建

    private func setupUI() {
        view.backgroundColor = .systemBackground

        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        iconView.image = UIImage(systemName: "arrow.up.circle.fill")
        iconView.tintColor = .systemBlue
        iconView.contentMode = .scaleAspectFit
        iconView.heightAnchor.constraint(equalToConstant: 60).isActive = true

        titleLabel.text = "传到 ShareBridge"
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textAlignment = .center

        statusLabel.font = .systemFont(ofSize: 16, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        progressBar.progress = 0
        progressBar.isHidden = true

        closeButton.setTitle("关闭", for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .medium)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        configBox = buildConfigBox()

        [iconView, titleLabel, statusLabel, progressBar, configBox, detailLabel, closeButton]
            .forEach { stack.addArrangedSubview($0) }

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -48)
        ])
    }

    private func buildConfigBox() -> UIStackView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 8

        let hint = UILabel()
        hint.text = "先告诉 App 服务器在哪（只需填一次）"
        hint.font = .systemFont(ofSize: 13, weight: .semibold)
        hint.textAlignment = .center
        hint.numberOfLines = 0

        configure(lanField, placeholder: "局域网地址  例如 192.168.1.10:8737")
        configure(wanField, placeholder: "公网地址（可选）")
        configure(tokenField, placeholder: "访问令牌")

        saveButton.setTitle("保存并上传", for: .normal)
        saveButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        saveButton.addTarget(self, action: #selector(saveAndUpload), for: .touchUpInside)

        box.addArrangedSubview(hint)
        box.addArrangedSubview(lanField)
        box.addArrangedSubview(wanField)
        box.addArrangedSubview(tokenField)
        box.addArrangedSubview(saveButton)
        return box
    }

    private func configure(_ field: UITextField, placeholder: String) {
        field.placeholder = placeholder
        field.borderStyle = .roundedRect
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.keyboardType = .URL
        field.font = .systemFont(ofSize: 15)
        field.heightAnchor.constraint(equalToConstant: 38).isActive = true
    }

    // MARK: - 内嵌配置模式

    private func showInlineConfig() {
        statusLabel.text = "还没配置"
        statusLabel.textColor = .systemRed
        configBox.isHidden = false
        detailLabel.text = "读不到主 App 的配置，请在这里直接填。\n"
            + "（TrollStore 环境下 App Group 可能不生效）"
    }

    @objc private func saveAndUpload() {
        view.endEditing(true)
        let lan = lanField.text ?? ""
        let wan = wanField.text ?? ""
        let token = tokenField.text ?? ""

        guard !token.isEmpty, !(lan.isEmpty && wan.isEmpty) else {
            detailLabel.text = "地址和令牌都要填"
            return
        }

        SBStore.saveManually(lan: lan, wan: wan, token: token)
        candidates = SBStore.candidates

        guard SBStore.ready else {
            detailLabel.text = "保存失败，检查地址格式"
            return
        }

        configBox.isHidden = true
        statusLabel.text = "正在读取文件…"
        statusLabel.textColor = .label
        readSharedFile()
    }

    // MARK: - 结果展示

    private func showResult(ok: Bool, title: String, detail: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = title
            self.statusLabel.textColor = ok ? .systemGreen : .systemRed
            self.iconView.image = UIImage(systemName: ok ? "checkmark.seal.fill"
                                                          : "exclamationmark.triangle.fill")
            self.iconView.tintColor = ok ? .systemGreen : .systemOrange
            self.detailLabel.text = detail
            self.progressBar.isHidden = true

            // 失败且是配置问题 → 允许当场重填
            if !ok && !SBStore.ready {
                self.configBox.isHidden = false
            }
        }
    }

    // MARK: - 读取文件

    private func readSharedFile() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            showResult(ok: false, title: "读取失败", detail: "未取到分享内容")
            return
        }
        let providers = items.compactMap { $0.attachments }.flatMap { $0 }
        guard let provider = providers.first else {
            showResult(ok: false, title: "没有附件", detail: "这个分享项里没有文件")
            return
        }

        // 不要用 loadFileRepresentation 处理 public.file-url。
        //
        // 系统对 file-url 语义是「指向文件的引用」，loadFileRepresentation
        // 会把这**条 URL 本身**序列化成一个小文件交过来（内容是 bplist，
        // 一两百字节，里面躺着 file:///private/var/mobile/... 这个字符串），
        // 于是电脑上收到一个名字叫 "file URL" 的垃圾文件。
        //
        // 正确做法：loadItem 拿 URL 对象，再去读它指向的文件。
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            loadByFileURL(provider)
            return
        }

        let order: [UTType] = [.image, .movie, .pdf, .audio, .data]
        guard let type = order.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            showResult(ok: false, title: "不支持的类型", detail: "无法识别这个文件")
            return
        }

        loadFromProvider(provider, type: type)
    }

    /// public.file-url 路线：拿 URL 再读真实文件。
    /// 任何一步失败都退回 2.6.2 的老路（直接传），保证不会更差。
    private func loadByFileURL(_ provider: NSItemProvider) {
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier,
                          options: nil) { [weak self] item, _ in
            guard let self else { return }

            guard let target = Self.decodeFileURLItem(item) else {
                // 解不出 URL → 退回老路
                DispatchQueue.main.async {
                    self.loadFromProvider(provider, type: .data)
                }
                return
            }

            // 从别的 App / iCloud 分享过来的文件在安全作用域里
            let scoped = target.startAccessingSecurityScopedResource()
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("sb-\(UUID().uuidString)-\(self.safeName(target.lastPathComponent))")
            var ok = false
            do {
                if FileManager.default.fileExists(atPath: staged.path) {
                    try FileManager.default.removeItem(at: staged)
                }
                try FileManager.default.copyItem(at: target, to: staged)
                ok = true
            } catch {
                ok = false
            }
            if scoped { target.stopAccessingSecurityScopedResource() }

            if !ok {
                // 读不到真实文件（例如 iCloud 占位符）→ 退回老路，不阻断
                DispatchQueue.main.async {
                    self.loadFromProvider(provider, type: .data)
                }
                return
            }

            DispatchQueue.main.async {
                self.finishStaging(staged, name: self.safeName(target.lastPathComponent))
            }
        }
    }

    /// 2.6.2 的原路径：loadFileRepresentation → 暂存 → 上传
    private func loadFromProvider(_ provider: NSItemProvider, type: UTType) {
        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
            guard let self else { return }
            guard let url else {
                self.showResult(ok: false, title: "读取文件失败",
                                detail: error?.localizedDescription ?? "未拿到文件地址")
                return
            }

            let name = self.safeName(url.lastPathComponent)
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")
            do {
                try FileManager.default.copyItem(at: url, to: staged)
            } catch {
                self.showResult(ok: false, title: "暂存失败", detail: error.localizedDescription)
                return
            }

            // 兜底：provider 只肯给 public.data，内容其实是 URL 包装时，
            // 暂存下来的就是那小文件。这里不阻塞、不联网，只看它指向的
            // 目标是否**已经在本机**，是就换掉。否则照 2.6.2 传。
            if let real = Self.localFileBehindWrapper(at: staged) {
                try? FileManager.default.removeItem(at: staged)
                self.finishStagingCopy(real)
                return
            }

            self.finishStaging(staged, name: name)
        }
    }

    /// 暂存文件是不是「地址包装」，且目标已在本机 → 返回目标；否则 nil。
    /// 只读本地，不触发下载、不 sleep，避免拖垮扩展的时间预算。
    private static func localFileBehindWrapper(at staged: URL) -> URL? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path),
              let n = (attrs[.size] as? NSNumber)?.intValue,
              n > 0, n <= 8192,
              let data = try? Data(contentsOf: staged),
              let target = decodeFileURLItem(data),
              target.path != staged.path else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        return target
    }

    private func finishStagingCopy(_ src: URL) {
        let name = safeName(src.lastPathComponent)
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")
        do {
            try FileManager.default.copyItem(at: src, to: staged)
        } catch {
            return
        }
        finishStaging(staged, name: name)
    }

    /// 校验大小后进入上传。2.6.2 的原逻辑。
    private func finishStaging(_ staged: URL, name: String) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: staged)
            showResult(ok: false, title: "文件为空", detail: name)
            return
        }

        pendingFile = staged
        pendingName = name
        pendingSize = size
        candidates = SBStore.candidates
        attemptIndex = 0
        uploadNext()
    }

    /// loadItem 给回来的东西类型不固定：URL / NSURL / Data(bplist 或纯文本) / String
    private static func decodeFileURLItem(_ item: Any?) -> URL? {
        if let u = item as? URL { return u.isFileURL ? u : nil }
        if let u = item as? NSURL { return u.isFileURL ? (u as URL) : nil }
        if let s = item as? String, let u = URL(string: s), u.isFileURL { return u }
        guard let d = item as? Data, !d.isEmpty else { return nil }

        if let plist = try? PropertyListSerialization.propertyList(
            from: d, options: [], format: nil),
           let u = firstFileURL(in: plist) {
            return u
        }
        if let text = String(data: d, encoding: .utf8) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = URL(string: t), u.isFileURL { return u }
        }
        return nil
    }

    private static func firstFileURL(in value: Any) -> URL? {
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
        if let d = value as? Data {
            return decodeFileURLItem(d)
        }
        return nil
    }

    // MARK: - 上传

    private func uploadNext() {
        guard let file = pendingFile else { return }

        guard attemptIndex < candidates.count else {
            try? FileManager.default.removeItem(at: file)
            showResult(ok: false,
                       title: "都没连上",
                       detail: "局域网和公网都不可用\n检查电脑端是否在运行")
            return
        }

        let base = candidates[attemptIndex]
        let isLan = (base == SBStore.lan)
        attemptIndex += 1

        guard var comps = URLComponents(string: base + "/api/upload") else {
            uploadNext(); return
        }
        comps.queryItems = [URLQueryItem(name: "name", value: pendingName)]
        guard let url = comps.url else { uploadNext(); return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        req.setValue(pendingName, forHTTPHeaderField: "X-Filename")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device")

        DispatchQueue.main.async {
            self.statusLabel.text = isLan ? "通过局域网上传…" : "通过公网上传…"
            self.statusLabel.textColor = .label
            self.progressBar.isHidden = false
            self.progressBar.progress = 0
            self.detailLabel.text = "\(self.pendingName)\n\(self.humanSize(self.pendingSize))"
        }

        uploadTask = session.uploadTask(with: req, fromFile: file) { [weak self] data, resp, err in
            guard let self else { return }

            if let e = err as NSError? {
                if e.domain == NSURLErrorDomain, self.attemptIndex < self.candidates.count {
                    DispatchQueue.main.async {
                        self.detailLabel.text = "\(isLan ? "局域网" : "公网")不通，换地址重试…"
                    }
                    self.uploadNext()
                    return
                }
                try? FileManager.default.removeItem(at: file)
                self.showResult(ok: false, title: "上传失败",
                                detail: e.localizedDescription)
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""

            if code == 401 {
                try? FileManager.default.removeItem(at: file)
                self.showResult(ok: false, title: "令牌无效",
                                detail: "在主 App 里重新填写令牌")
                return
            }

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                try? FileManager.default.removeItem(at: file)
                let saved = obj["saved"] as? String ?? self.pendingName
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? self.pendingSize
                self.showResult(ok: true,
                                title: isLan ? "已通过局域网保存" : "已通过公网保存",
                                detail: "\(saved)\n\(self.humanSize(bytes))\n已存入电脑")
                return
            }

            try? FileManager.default.removeItem(at: file)
            self.showResult(ok: false,
                            title: "服务端拒绝（HTTP \(code)）",
                            detail: body.isEmpty ? "无响应内容" : String(body.prefix(200)))
        }
        uploadTask?.resume()
    }

    // MARK: - 工具

    private func safeName(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { n = "file" }
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|\u{0}")
        n = n.components(separatedBy: bad).joined(separator: "_")
        if n.count > 120 { n = String(n.prefix(120)) }
        return n
    }

    private func humanSize(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }

    @objc private func closeTapped() {
        uploadTask?.cancel()
        if let f = pendingFile { try? FileManager.default.removeItem(at: f) }
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}

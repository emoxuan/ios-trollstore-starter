import UIKit
import UniformTypeIdentifiers

/// 分享扩展：把文件 POST 到 ShareBridge
///
/// 本版重点：**把每一步都记下来**。任何环节出问题，日志里都能直接看到，
/// 不用靠猜。日志同时落盘到 App Group 容器，主 App 打开也能读。
///
/// 抓包覆盖范围：
///   - 生命周期：扩展版本、进程、时间
///   - 配置：App Group 是否可用、地址、令牌长度、每条候选路径的读写结果
///   - Provider：每个 NSExtensionItem / NSItemProvider 的
///     registeredTypeIdentifiers、每个 UTI 的 conforms 链、
///     hasItemConformingTo 的全部命中项、suggestedName
///   - 文件：拿到 URL 后的 exists/size/iCloud 状态/security-scoped 授权/
///     能否读出数据/是不是 URL 包装
///   - 网络：每条请求的完整 URL、方法、头、请求体大小、
///     响应状态码、响应头、响应体前 N 字节、NSError 完整链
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
    private let diagButton = UIButton(type: .system)
    private let versionLabel = UILabel()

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

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()

        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        SBLog.i(SBLog.Cat.life, "===== 分享扩展启动 v\(v) (\(b)) pid=\(getpid()) =====")
        SBLog.i(SBLog.Cat.life, "系统: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        SBLog.i(SBLog.Cat.life, "日志文件: \(SBLog.fileURL.path)")
        SBLog.i(SBLog.Cat.life, "日志当前大小: \(SBLog.fileSizeText)")

        setupUI()
        dumpConfig()

        if SBStore.ready {
            configBox.isHidden = true
            statusLabel.text = "正在读取文件…"
            readSharedFile()
        } else {
            SBLog.w(SBLog.Cat.config, "配置不完整，切到内嵌填写模式")
            showInlineConfig()
        }
    }

    /// 把配置的每一处状态都打出来
    private func dumpConfig() {
        SBLog.i(SBLog.Cat.config, "App Group 可用: \(SBStore.appGroupAvailable)")
        SBLog.i(SBLog.Cat.config, "App Group id: \(SBStore.appGroup)")
        SBLog.i(SBLog.Cat.config, "局域网: '\(SBStore.lan)'")
        SBLog.i(SBLog.Cat.config, "公网: '\(SBStore.wan)'")
        SBLog.i(SBLog.Cat.config, "令牌长度: \(SBStore.token.count)")
        SBLog.i(SBLog.Cat.config, "候选地址: \(SBStore.candidates)")

        for url in SBStore.candidatePaths {
            let fm = FileManager.default
            var dir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &dir)
            var size = "-"
            if exists, let a = try? fm.attributesOfItem(atPath: url.path),
               let n = a[.size] as? NSNumber {
                size = "\(n.intValue) B"
            }
            let readable = (try? Data(contentsOf: url)) != nil
            SBLog.i(SBLog.Cat.config,
                    "候选路径 exists=\(exists) readable=\(readable) size=\(size)  \(url.path)")
        }
    }

    // MARK: - UI 搭建

    private func setupUI() {
        view.backgroundColor = .systemBackground

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        view.addSubview(scroll)

        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        iconView.image = UIImage(systemName: "arrow.up.circle.fill")
        iconView.tintColor = .systemBlue
        iconView.contentMode = .scaleAspectFit
        iconView.heightAnchor.constraint(equalToConstant: 56).isActive = true

        titleLabel.text = "传到 ShareBridge"
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)
        titleLabel.textAlignment = .center

        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        versionLabel.text = "扩展 v\(v)"
        versionLabel.font = .systemFont(ofSize: 11)
        versionLabel.textColor = .tertiaryLabel
        versionLabel.textAlignment = .center

        statusLabel.font = .systemFont(ofSize: 16, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .left
        detailLabel.numberOfLines = 0

        progressBar.progress = 0
        progressBar.isHidden = true

        closeButton.setTitle("关闭", for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .medium)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        diagButton.setTitle("查看抓包日志", for: .normal)
        diagButton.titleLabel?.font = .systemFont(ofSize: 14)
        diagButton.setTitleColor(.systemBlue, for: .normal)
        diagButton.addTarget(self, action: #selector(diagTapped), for: .touchUpInside)

        configBox = buildConfigBox()

        [versionLabel, iconView, titleLabel, statusLabel, progressBar, configBox, detailLabel]
            .forEach { stack.addArrangedSubview($0) }

        // 底部固定栏，任何情况下都能点到
        let bottomBar = UIStackView(arrangedSubviews: [diagButton, closeButton])
        bottomBar.axis = .vertical
        bottomBar.spacing = 6
        bottomBar.alignment = .fill
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),

            bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            bottomBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                                              constant: -10)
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
        detailLabel.text = "读不到主 App 的配置，请在这里直接填。"
    }

    @objc private func saveAndUpload() {
        view.endEditing(true)
        let lan = lanField.text ?? ""
        let wan = wanField.text ?? ""
        let token = tokenField.text ?? ""

        SBLog.i(SBLog.Cat.config, "手动保存: lan='\(lan)' wan='\(wan)' token长度=\(token.count)")

        guard !token.isEmpty, !(lan.isEmpty && wan.isEmpty) else {
            SBLog.w(SBLog.Cat.config, "地址或令牌为空，拒绝保存")
            detailLabel.text = "地址和令牌都要填"
            return
        }

        SBStore.saveManually(lan: lan, wan: wan, token: token)
        candidates = SBStore.candidates
        SBLog.i(SBLog.Cat.config, "保存后 candidates=\(candidates)")

        guard SBStore.ready else {
            SBLog.e(SBLog.Cat.config, "保存后仍 not ready")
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

            if !ok && !SBStore.ready {
                self.configBox.isHidden = false
            }
        }
    }

    // MARK: - 读取文件（全程抓包）

    private func readSharedFile() {
        SBLog.i(SBLog.Cat.file, "── 开始读取分享内容 ──")

        guard let raw = extensionContext?.inputItems else {
            SBLog.e(SBLog.Cat.file, "extensionContext?.inputItems 为 nil")
            showResult(ok: false, title: "读取失败", detail: "未取到分享内容")
            return
        }
        SBLog.i(SBLog.Cat.file, "inputItems 原始类型: \(type(of: raw)) count=\(raw.count)")

        guard let items = raw as? [NSExtensionItem] else {
            SBLog.e(SBLog.Cat.file, "inputItems 不是 [NSExtensionItem]，实际: \(type(of: raw))")
            showResult(ok: false, title: "读取失败", detail: "分享内容类型不符")
            return
        }

        // 全量探测：把每个 item / provider 的原始信息都打出来
        for line in SBProbe.describeAll(items) {
            SBLog.i(SBLog.Cat.provider, line)
        }

        let providers = items.compactMap { $0.attachments }.flatMap { $0 }
        guard let provider = providers.first else {
            SBLog.e(SBLog.Cat.provider, "providers 为空")
            showResult(ok: false, title: "没有附件", detail: "这个分享项里没有文件")
            return
        }

        // 分支一：public.file-url
        let isFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        SBLog.i(SBLog.Cat.provider, "hasItemConformingTo(public.file-url) = \(isFileURL)")

        if isFileURL {
            SBLog.i(SBLog.Cat.file, "分支：file-url → loadItem")
            loadByFileURL(provider)
            return
        }

        // 分支二：其它数据类
        let order: [UTType] = [.image, .movie, .pdf, .audio, .data]
        guard let type = order.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }) else {
            SBLog.e(SBLog.Cat.file, "所有候选 UTType 都不匹配: \(order.map { $0.identifier })")
            showResult(ok: false, title: "不支持的类型", detail: "无法识别这个文件")
            return
        }
        SBLog.i(SBLog.Cat.file, "分支：loadFileRepresentation, type=\(type.identifier)")
        loadFromProvider(provider, type: type)
    }

    /// file-url 路线
    private func loadByFileURL(_ provider: NSItemProvider) {
        SBLog.d(SBLog.Cat.file, "loadItem(public.file-url) 发起")

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) {
            [weak self] item, err in
            guard let self else { return }

            if let err {
                SBLog.error(SBLog.Cat.file, "loadItem 失败", err)
            }
            SBLog.i(SBLog.Cat.file, "loadItem 返回类型: \(item.map { String(describing: type(of: $0)) } ?? "nil")")
            if let d = item as? Data {
                SBLog.i(SBLog.Cat.file, "loadItem Data \(d.count) B → \(SBWrap.describeContent(d))")
            }

            guard let target = SBWrap.decodeItem(item) else {
                SBLog.e(SBLog.Cat.file, "loadItem 解不出 file:// URL，退回 loadFileRepresentation(.data)")
                DispatchQueue.main.async { self.loadFromProvider(provider, type: .data) }
                return
            }

            SBLog.i(SBLog.Cat.file, "解出目标 URL: \(target.path)")
            for line in SBProbe.describeURL(target, label: "目标文件") {
                SBLog.i(SBLog.Cat.file, line)
            }

            // 读真实文件
            let scoped = target.startAccessingSecurityScopedResource()
            defer { if scoped { target.stopAccessingSecurityScopedResource() } }

            let name = self.safeName(target.lastPathComponent)
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")

            var copied = false
            let exists = FileManager.default.fileExists(atPath: target.path)
            SBLog.i(SBLog.Cat.file,
                    "准备复制: exists=\(exists) scoped=\(scoped) → \(staged.lastPathComponent)")

            if exists {
                try? FileManager.default.removeItem(at: staged)
                do {
                    try FileManager.default.copyItem(at: target, to: staged)
                    copied = true
                    SBLog.i(SBLog.Cat.file, "复制成功")
                } catch {
                    SBLog.error(SBLog.Cat.file, "复制失败", error)
                    copied = false
                }
            } else {
                SBLog.e(SBLog.Cat.file, "目标文件不存在，无法复制")
            }

            if !copied {
                SBLog.w(SBLog.Cat.file, "复制未成功 → 退回 loadFileRepresentation(.data)")
                DispatchQueue.main.async { self.loadFromProvider(provider, type: .data) }
                return
            }

            DispatchQueue.main.async { self.beginUpload(staged: staged, name: name) }
        }
    }

    /// loadFileRepresentation 路线
    private func loadFromProvider(_ provider: NSItemProvider, type: UTType) {
        SBLog.d(SBLog.Cat.file, "loadFileRepresentation(\(type.identifier)) 发起")

        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) {
            [weak self] url, err in
            guard let self else { return }

            if let err {
                SBLog.error(SBLog.Cat.file, "loadFileRepresentation 失败", err)
            }
            guard let url else {
                SBLog.e(SBLog.Cat.file, "loadFileRepresentation 未返回 URL")
                self.showResult(ok: false, title: "读取文件失败",
                                detail: err?.localizedDescription ?? "未拿到文件地址")
                return
            }

            SBLog.i(SBLog.Cat.file, "loadFileRepresentation 返回: \(url.lastPathComponent)")
            for line in SBProbe.describeURL(url, label: "系统给的临时文件") {
                SBLog.i(SBLog.Cat.file, line)
            }

            // 兜底：如果系统给的是 URL 包装（小文件里包着 file://），
            // 且目标已在本机，就改读目标。读不到就照原样传。
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let n = (attrs[.size] as? NSNumber)?.intValue, n > 0, n <= 8192,
               let data = try? Data(contentsOf: url),
               let inner = SBWrap.decodeFileURL(data) {

                SBLog.w(SBLog.Cat.file, "⚠️ 系统给的是 URL 包装 → \(inner.path)")

                var dir: ObjCBool = false
                if FileManager.default.fileExists(atPath: inner.path, isDirectory: &dir),
                   !dir.boolValue {
                    SBLog.i(SBLog.Cat.file, "目标已在本机，改读目标")
                    let scoped = inner.startAccessingSecurityScopedResource()
                    let realName = self.safeName(inner.lastPathComponent)
                    let staged = FileManager.default.temporaryDirectory
                        .appendingPathComponent("sb-\(UUID().uuidString)-\(realName)")
                    var ok = false
                    do {
                        try? FileManager.default.removeItem(at: staged)
                        try FileManager.default.copyItem(at: inner, to: staged)
                        ok = true
                    } catch {
                        SBLog.error(SBLog.Cat.file, "复制目标失败", error)
                    }
                    if scoped { inner.stopAccessingSecurityScopedResource() }

                    if ok {
                        DispatchQueue.main.async {
                            self.beginUpload(staged: staged, name: realName)
                        }
                        return
                    }
                } else {
                    SBLog.w(SBLog.Cat.file, "目标不在本机，只能照原样上传（会得到 file URL 垃圾）")
                }
            }

            let name = self.safeName(url.lastPathComponent)
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")
            do {
                try FileManager.default.copyItem(at: url, to: staged)
                SBLog.i(SBLog.Cat.file, "暂存完成: \(staged.lastPathComponent)")
            } catch {
                SBLog.error(SBLog.Cat.file, "暂存失败", error)
                self.showResult(ok: false, title: "暂存失败", detail: error.localizedDescription)
                return
            }

            self.beginUpload(staged: staged, name: name)
        }
    }

    /// 校验大小后进入上传
    private func beginUpload(staged: URL, name: String) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        SBLog.i(SBLog.Cat.file, "待上传: name='\(name)' size=\(size) B")

        guard size > 0 else {
            SBLog.e(SBLog.Cat.file, "文件为空，中止")
            try? FileManager.default.removeItem(at: staged)
            showResult(ok: false, title: "文件为空", detail: name)
            return
        }

        pendingFile = staged
        pendingName = name
        pendingSize = size
        candidates = SBStore.candidates
        attemptIndex = 0
        SBLog.i(SBLog.Cat.http, "候选地址序列: \(candidates)")
        uploadNext()
    }

    // MARK: - 上传（全程抓包）

    private func uploadNext() {
        guard let file = pendingFile else { return }

        guard attemptIndex < candidates.count else {
            SBLog.e(SBLog.Cat.http, "所有候选地址都失败 (尝试了 \(attemptIndex) 个)")
            try? FileManager.default.removeItem(at: file)
            showResult(ok: false, title: "都没连上",
                       detail: "局域网和公网都不可用\n检查电脑端是否在运行")
            return
        }

        let base = candidates[attemptIndex]
        let isLan = (base == SBStore.lan)
        attemptIndex += 1

        SBLog.i(SBLog.Cat.http, "第 \(attemptIndex)/\(candidates.count) 次尝试 base=\(base) isLan=\(isLan)")

        guard var comps = URLComponents(string: base + "/api/upload") else {
            SBLog.e(SBLog.Cat.http, "URLComponents 构造失败: \(base)/api/upload")
            uploadNext(); return
        }
        comps.queryItems = [URLQueryItem(name: "name", value: pendingName)]
        guard let url = comps.url else {
            SBLog.e(SBLog.Cat.http, "comps.url 为 nil")
            uploadNext(); return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")
        req.setValue(pendingName, forHTTPHeaderField: "X-Filename")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device")

        SBLog.i(SBLog.Cat.http, "→ \(req.httpMethod ?? "-") \(url.absoluteString)")
        SBLog.i(SBLog.Cat.http, "   headers: X-Token=\(SBStore.token.prefix(4))...(len=\(SBStore.token.count))"
                              + " X-Filename=\(pendingName)"
                              + " X-Device=iPhone")
        SBLog.i(SBLog.Cat.http, "   body: fromFile \(file.lastPathComponent) (\(pendingSize) B)")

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
                SBLog.e(SBLog.Cat.http, "← 网络错误 domain=\(e.domain) code=\(e.code) \(e.localizedDescription)")
                if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError {
                    SBLog.e(SBLog.Cat.http, "   underlying [\(u.domain) \(u.code)] \(u.localizedDescription)")
                }

                if e.domain == NSURLErrorDomain, self.attemptIndex < self.candidates.count {
                    SBLog.w(SBLog.Cat.http, "换下一个地址重试")
                    DispatchQueue.main.async {
                        self.detailLabel.text = "\(isLan ? "局域网" : "公网")不通，换地址重试…"
                    }
                    self.uploadNext()
                    return
                }
                try? FileManager.default.removeItem(at: file)
                self.showResult(ok: false, title: "上传失败", detail: e.localizedDescription)
                return
            }

            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""

            SBLog.i(SBLog.Cat.http, "← 状态码 \(code)")
            if let h = http {
                for (k, v) in h.allHeaderFields {
                    SBLog.d(SBLog.Cat.http, "   resp header \(k): \(v)")
                }
            }
            SBLog.i(SBLog.Cat.http, "   响应体 \(data?.count ?? 0) B: \(body.prefix(300))")

            if code == 401 {
                SBLog.e(SBLog.Cat.http, "401 令牌无效")
                try? FileManager.default.removeItem(at: file)
                self.showResult(ok: false, title: "令牌无效", detail: "在主 App 里重新填写令牌")
                return
            }

            if code == 200, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                try? FileManager.default.removeItem(at: file)
                let saved = obj["saved"] as? String ?? self.pendingName
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? self.pendingSize
                SBLog.i(SBLog.Cat.http, "上传成功 saved='\(saved)' bytes=\(bytes)")
                self.showResult(ok: true,
                                title: isLan ? "已通过局域网保存" : "已通过公网保存",
                                detail: "\(saved)\n\(self.humanSize(bytes))\n已存入电脑")
                return
            }

            SBLog.e(SBLog.Cat.http, "服务端拒绝 HTTP \(code): \(body.prefix(200))")
            try? FileManager.default.removeItem(at: file)
            self.showResult(ok: false,
                            title: "服务端拒绝（HTTP \(code)）",
                            detail: body.isEmpty ? "无响应内容" : String(body.prefix(200)))
        }
        uploadTask?.resume()
    }

    // MARK: - 抓包日志界面

    @objc private func diagTapped() {
        SBLog.i(SBLog.Cat.ui, "用户打开抓包日志")

        let vc = SBDiagViewController()
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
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
        SBLog.i(SBLog.Cat.life, "用户关闭扩展")
        uploadTask?.cancel()
        if let f = pendingFile { try? FileManager.default.removeItem(at: f) }
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}

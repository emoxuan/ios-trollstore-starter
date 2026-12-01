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
    private let versionLabel = UILabel()

    // 内嵌配置控件
    private let lanField = UITextField()
    private let wanField = UITextField()
    private let tokenField = UITextField()
    private let saveButton = UIButton(type: .system)
    private let diagButton = UIButton(type: .system)
    private let pickButton = UIButton(type: .system)
    private var configBox: UIStackView!

    private var uploadTask: URLSessionUploadTask?
    private var pendingFile: URL?
    private var pendingName = ""
    private var pendingSize: Int64 = 0
    private var attemptIndex = 0
    private var candidates: [String] = []
    /// 失败自动弹诊断只弹一次
    private var autoDiagShown = false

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

        // 分享面板只给半个屏幕，内容必须能滚。原来只用 UIScrollView +
        // 一个宽高自适应 stack，当 detailLabel 文字变长时，
        // 下面的按钮会被推到可视区之外 —— 用户看不到「诊断」和「关闭」。
        // 这里把 scroll 的 contentLayoutGuide 真正接上，并把
        // 诊断/关闭放进底部固定栏，任何情况下都能点到。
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

        // 版本号做成正文里一行常显文字。
        // 之前只在诊断按钮标题里带版本，而按钮被布局问题挡住时
        // 连"我装的是哪一版"都判断不了。
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        versionLabel.text = "ShareBridge 扩展 v\(v)"
        versionLabel.font = .systemFont(ofSize: 11)
        versionLabel.textColor = .tertiaryLabel
        versionLabel.textAlignment = .center

        diagButton.setTitle("诊断信息", for: .normal)
        diagButton.titleLabel?.font = .systemFont(ofSize: 14)
        diagButton.setTitleColor(.secondaryLabel, for: .normal)
        diagButton.addTarget(self, action: #selector(diagTapped), for: .touchUpInside)

        pickButton.setTitle("手动选文件", for: .normal)
        pickButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        pickButton.setTitleColor(.systemBlue, for: .normal)
        pickButton.addTarget(self, action: #selector(pickFileTapped), for: .touchUpInside)
        pickButton.isHidden = true   // 读失败时才显示

        configBox = buildConfigBox()

        [versionLabel, iconView, titleLabel, statusLabel, progressBar, configBox, detailLabel]
            .forEach { stack.addArrangedSubview($0) }

        // 底部固定栏：诊断 + 关闭
        let bottomBar = UIStackView(arrangedSubviews: [diagButton, closeButton])
        bottomBar.axis = .vertical
        bottomBar.spacing = 6
        bottomBar.alignment = .fill
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomBar)

        // 「手动选文件」浮在内容上方，读失败时出现
        pickButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pickButton)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),

            // 关键：把 contentLayoutGuide 接上，滚动区才有真实高度
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor,
                                       constant: 20),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor,
                                           constant: 24),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor,
                                            constant: -24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor,
                                          constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor,
                                         constant: -48),

            bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            bottomBar.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),

            pickButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pickButton.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -10)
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

            // 失败时自动弹一次诊断，用户不用去找按钮。
            // 只弹一次，避免用户点重试时反复打断。
            if !ok && !self.autoDiagShown {
                self.autoDiagShown = true
                self.diagTapped()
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

        note("provider 类型: " + provider.registeredTypeIdentifiers.joined(separator: ", "))
        note("suggestedName: " + (provider.suggestedName ?? "(无)"))

        // 从「文件」App 分享出来的是 public.file-url，必须单独走 loadItem。
        //
        // 这里踩过一个坑：原来对 public.file-url 也调 loadFileRepresentation，
        // 系统会把**这条 URL 本身**序列化成一个临时文件交给你（内容是 bplist，
        // 里面躺着 file:///private/var/mobile/.../xxx.yaml 这个字符串），
        // 于是电脑上收到的是一个 161 字节、名字叫 "file URL" 的垃圾文件。
        // loadFileRepresentation 只适合「数据本身就是文件内容」的类型
        // （图片、影片、PDF、data），不适合 file-url 这种「指向文件的引用」。
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            note("路线: file-url / loadItem")
            loadFileURLItem(provider)
            return
        }

        note("路线: loadFileRepresentation")

        let order: [UTType] = [.image, .movie, .pdf, .audio, .data]
        guard let type = order.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }) else {
            showResult(ok: false, title: "不支持的类型", detail: "无法识别这个文件")
            return
        }
        note("选用类型: " + type.identifier)

        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
            guard let self else { return }
            guard let url else {
                self.showResult(ok: false, title: "读取文件失败",
                                detail: error?.localizedDescription ?? "未拿到文件地址")
                return
            }
            self.note("loadFileRepresentation -> \(url.lastPathComponent)")
            self.stageAndUpload(src: url)
        }
    }

    /// public.file-url 路线：loadItem 拿到 URL 对象，再去读它指向的文件。
    private func loadFileURLItem(_ provider: NSItemProvider) {
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier,
                          options: nil) { [weak self] item, error in
            guard let self else { return }
            guard let url = Self.decodeFileURL(item) else {
                self.showResult(ok: false, title: "读取文件失败",
                                detail: error?.localizedDescription ?? "拿到的不是文件地址")
                return
            }
            self.stageAndUpload(src: url)
        }
    }

    /// 把源文件复制到沙盒临时目录，再交给上传流程。
    private func stageAndUpload(src: URL) {
        // 从别的 App 分享过来的文件在安全作用域里，不申请就读不了
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }

        let name = safeName(src.lastPathComponent)
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")
        do {
            if FileManager.default.fileExists(atPath: staged.path) {
                try FileManager.default.removeItem(at: staged)
            }
            try FileManager.default.copyItem(at: src, to: staged)
        } catch {
            // 复制失败时，如果这个 URL 本身就是「地址包装」，直接给出可读的结论
            if let target = Self.peekURLWrapper(at: src) {
                showResult(ok: false,
                           title: "读不到这个文件",
                           detail: "\(safeName(target.lastPathComponent))\n\n"
                                 + "扩展拿到的是一条地址，不是文件内容：\n"
                                 + "\(target.path)\n\n"
                                 + "如果它在 iCloud Drive 里，请先在「文件」App 里"
                                 + "打开一次让它下载到本机，再重新分享。")
                return
            }
            showResult(ok: false, title: "暂存失败", detail: error.localizedDescription)
            return
        }

        finishStaging(staged: staged, name: name)
    }

    private func finishStaging(staged: URL, name: String) {
        // 安全网：有的 provider 只肯给 public.data，内容其实还是那条 file:// 地址。
        // 暂存下来的东西如果很小、且解码得出一个 file:// URL，就改读真正的文件。
        if let target = Self.peekURLWrapper(at: staged) {
            note("检测到 URL 包装，目标: \(target.lastPathComponent)")

            try? FileManager.default.removeItem(at: staged)

            if let (_, data) = Self.readFileAt(url: target) {
                note("readFileAt 成功，\(data.count) 字节")
                let realName = safeName(target.lastPathComponent)
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sb-\(UUID().uuidString)-\(realName)")
                do {
                    try data.write(to: tmp, options: .atomic)
                } catch {
                    showResult(ok: false, title: "暂存失败", detail: error.localizedDescription)
                    return
                }
                finishStaging(staged: tmp, name: realName)
                return
            }

            note("readFileAt 失败（三种读法都不通）")
            let realName = safeName(target.lastPathComponent)
            // 显示「手动选文件」按钮，用户点一下就能绕过 iCloud 占位符问题
            pickButton.isHidden = false
            showResult(ok: false,
                       title: "读不到这个文件",
                       detail: "\(realName)\n\n"
                             + "扩展拿到的是一条地址，不是文件内容：\n"
                             + "\(target.path)\n\n"
                             + "点上面的「手动选文件」重新选一次即可\n"
                             + "（会触发 iCloud 下载，选中后一定能读到）")
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        guard size > 0 else {
            try? FileManager.default.removeItem(at: staged)
            showResult(ok: false, title: "文件为空", detail: name)
            return
        }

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

    /// loadItem 给回来的东西类型不固定：URL / NSURL / Data(bplist 或纯文本) / String。
    /// 统一解成一个 file:// URL。
    private static func decodeFileURL(_ item: Any?) -> URL? {
        if let u = item as? URL { return u.isFileURL ? u : nil }
        if let u = item as? NSURL { return u.isFileURL ? u as URL : nil }

        if let s = item as? String, let u = URL(string: s), u.isFileURL {
            return u
        }

        guard let data = item as? Data, !data.isEmpty else { return nil }

        // bplist / xml plist：可能顶层就是字符串，也可能是数组或字典包着
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) {
            if let u = firstFileURL(in: plist) { return u }
        }

        // 纯文本
        if let text = String(data: data, encoding: .utf8) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = URL(string: t), u.isFileURL { return u }
        }
        return nil
    }

    /// 在任意 plist 结构里找第一条 file:// 地址。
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
            return decodeFileURL(d)
        }
        return nil
    }

    // MARK: - 诊断

    /// 把这次分享拿到的原始信息整理成一段文字。
    ///
    /// 为什么需要它：provider 报什么 UTI、loadItem 给回什么类型，
    /// 只有在真机上分享真文件才知道。与其反复猜，不如让扩展自己说。
    @objc private func diagTapped() {
        let text = buildDiagnostics()

        // 用 alert 而不是塞进 detailLabel：detailLabel 在滚动区里，
        // 内容一长就被推到看不见的地方，之前就是这个原因让用户找不到输出。
        let alert = UIAlertController(title: "这次分享拿到了什么", message: text,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
        alert.addAction(UIAlertAction(title: "复制", style: .default) { _ in
            UIPasteboard.general.string = text
        })
        present(alert, animated: true)

        print("[ShareBridge 诊断]\n" + text)
    }

    /// 把这次分享的原始信息整理成一段文字。
    private func buildDiagnostics() -> String {
        var lines: [String] = []

        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        lines.append("版本 \(v)")

        if let items = extensionContext?.inputItems as? [NSExtensionItem] {
            lines.append("NSExtensionItem: \(items.count) 个")
            for (i, it) in items.enumerated() {
                let n = it.attachments?.count ?? 0
                lines.append("  #\(i) 附件 \(n) 个")
                if let attr = it.attributedContentText?.string, !attr.isEmpty {
                    lines.append("    文本: \(attr.prefix(60))")
                }
            }
        } else {
            lines.append("inputItems 取不到")
        }

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.compactMap { $0.attachments }.flatMap { $0 }
        lines.append("")
        lines.append("Providers: \(providers.count) 个")

        for (i, p) in providers.enumerated() {
            lines.append("  #\(i) \(p.registeredTypeIdentifiers.joined(separator: ", "))")
            let probes: [UTType] = [.fileURL, .image, .movie, .pdf, .audio, .data,
                                    .item, .content]
            let hits = probes.filter { p.hasItemConformingToTypeIdentifier($0.identifier) }
                             .map { $0.identifier }
            if !hits.isEmpty {
                lines.append("    符合: \(hits.joined(separator: ", "))")
            }
            if let s = p.suggestedName, !s.isEmpty {
                lines.append("    suggestedName: \(s)")
            }
        }

        if let last = lastDiag, !last.isEmpty {
            lines.append("")
            lines.append("读取过程:")
            lines.append(last)
        }

        return lines.joined(separator: "\n")
    }

    /// 记录读取各步骤的结论，诊断时一并显示。
    private var lastDiag: String?
    private func note(_ s: String) {
        if let cur = lastDiag, !cur.isEmpty {
            lastDiag = cur + "\n" + s
        } else {
            lastDiag = s
        }
        print("[ShareBridge] " + s)
    }

    /// 兜底入口：直接在扩展里选一遍文件。
    ///
    /// 为什么需要它：iCloud Drive 里的文件被系统「驱逐」后本地只剩占位符，
    /// 分享进来的 NSItemProvider 只会给出一条 file:// 地址（包装成 bplist），
    /// 扩展隔着沙盒读不到真实内容 —— 实测同一个文件 23:08 失败、23:09 成功，
    /// 就是因为它刚好被下载到本机了。
    ///
    /// UIDocumentPicker 是被授权的外部入口，选中的 URL 一定可读，
    /// 而且会触发 iCloud 按需下载，所以它是最可靠的兜底。
    @objc private func pickFileTapped() {
        // asCopy: true 让系统先把文件拷进扩展沙盒，省掉安全作用域那堆事
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        present(picker, animated: true)
    }

    /// 只解出 URL，不要求文件存在。用于在失败时给出真实文件名和有意义的错误。
    private static func peekURLWrapper(at staged: URL) -> URL? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path),
              let n = (attrs[.size] as? NSNumber)?.intValue,
              n > 0, n <= 8192,
              let data = try? Data(contentsOf: staged) else {
            return nil
        }
        guard let target = decodeFileURL(data), target.path != staged.path else {
            return nil
        }
        return target
    }

    /// 尝试用几种方式读一个纯路径 URL 指向的文件。
    ///
    /// iCloud Drive 里的文件常常只是占位符（本地没实体），
    /// 这时 `Data(contentsOf:)` 会失败。主 App 用 fileImporter 能正常传，
    /// 是因为文件选择器本身会触发按需下载；扩展里必须自己做这一步。
    ///
    /// 顺序：
    ///   1. 直接读（同容器 / 已下载到本机）
    ///   2. 安全作用域（别的 App 分享过来的）
    ///   3. iCloud 按需下载 + 轮询等待
    ///   4. NSFileCoordinator 协调读取
    private static func readFileAt(url: URL) -> (URL, Data)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        func tryRead() -> Data? {
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir),
                  !isDir.boolValue else { return nil }
            return try? Data(contentsOf: url)
        }

        func scoped(_ body: () -> Data?) -> Data? {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            return body()
        }

        if let d = tryRead() { return (url, d) }
        if let d = scoped(tryRead) { return (url, d) }

        // iCloud 按需下载：这正是主 App 走 fileImporter 时系统替它做的事。
        // 不主动触发，占位符永远变不成实体文件。
        if let d = downloadUbiquitousItem(url: url) {
            return (url, d)
        }

        // 最后再试一次协调读取（有些容器要靠它才放行）
        var coordError: NSError?
        var coordData: Data?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { u in
            coordData = try? Data(contentsOf: u)
        }
        if let d = coordData { return (url, d) }

        return nil
    }

    /// 对 iCloud 占位文件触发下载并等待，返回文件内容。
    private static func downloadUbiquitousItem(url: URL) -> Data? {
        let fm = FileManager.default

        // 不是 iCloud 条目就没什么可下载的
        guard let values = try? url.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true else {
            return nil
        }

        // 已在下载也照样调，等于 no-op
        try? fm.startDownloadingUbiquitousItem(at: url)

        // 最多等 30 秒。iCloud 小文件通常 1~3 秒
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let ok = try? url.resourceValues(
                    forKeys: [.ubiquitousItemDownloadingStatusKey]),
               ok.ubiquitousItemDownloadingStatus == .current,
               let data = try? Data(contentsOf: url) {
                return data
            }
            if let data = try? Data(contentsOf: url) {
                return data
            }
            Thread.sleep(forTimeInterval: 0.35)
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

// MARK: - 手动选文件

extension ShareViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        note("手动选择: \(url.lastPathComponent)")
        pickButton.isHidden = true
        statusLabel.text = "正在读取文件…"
        statusLabel.textColor = .label
        // asCopy: true 时系统已经把文件拷进沙盒，直接读即可
        stageAndUpload(src: url)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        note("手动选择被取消")
    }
}

import UIKit
import UniformTypeIdentifiers

/// 分享扩展：把文件 POST 到 ShareBridge
///
/// 服务器地址与令牌**不打包在 IPA 里**，由主 App 首次填写后通过 App Group 共享。
//
/// 上传走服务端的「原始字节通道」：POST /api/upload?name=xxx，裸 body 流式写盘，
/// 用 URLSession.uploadTask(fromFile:) 避免整个文件进内存。
///
/// 地址策略：局域网优先，失败回落公网。
class ShareViewController: UIViewController {

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let detailLabel = UILabel()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private let closeButton = UIButton(type: .system)

    private var uploadTask: URLSessionUploadTask?
    private var pendingFile: URL?
    private var pendingName = ""
    private var pendingSize: Int64 = 0
    private var attemptIndex = 0
    private var candidates: [String] = []

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // 局域网给短超时，尽快回落公网
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: nil, delegateQueue: nil)
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()

        guard SBStore.ready else {
            let groupOK = SBStore.appGroupAvailable ? "App Group 可用" : "App Group 不可用"
            let paths = SBStore.candidatePaths.map { $0.path }.joined(separator: "\n")
            showResult(ok: false,
                       title: "还没配置",
                       detail: "先在主 App 里填服务器地址和令牌\n\n"
                             + "\(groupOK)\n"
                             + "读到的地址数：\(SBStore.candidates.count)\n"
                             + "令牌长度：\(SBStore.token.count)\n\n"
                             + "若主 App 已填仍显示此提示，\n"
                             + "说明两个进程读的不是同一份文件。\n\n"
                             + "查找路径：\n\(paths)")
            return
        }

        statusLabel.text = "正在读取文件…"
        readSharedFile()
    }

    // MARK: - UI

    private func setupUI() {
        view.backgroundColor = .systemBackground

        iconView.image = UIImage(systemName: "arrow.up.circle.fill")
        iconView.tintColor = .systemBlue
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = "传到 ShareBridge"
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 16, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.progress = 0
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        closeButton.setTitle("关闭", for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .medium)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        [iconView, titleLabel, statusLabel, detailLabel, progressBar, closeButton]
            .forEach { view.addSubview($0) }

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 36),
            iconView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),

            titleLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 14),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            titleLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 20),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            progressBar.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 16),
            progressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 48),
            progressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -48),

            detailLabel.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 14),
            detailLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            detailLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            closeButton.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 28),
            closeButton.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
    }

    private func showResult(ok: Bool, title: String, detail: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = title
            self.statusLabel.textColor = ok ? .systemGreen : .systemRed
            self.iconView.image = UIImage(systemName: ok ? "checkmark.seal.fill"
                                                          : "exclamationmark.triangle.fill")
            self.iconView.tintColor = ok ? .systemGreen : .systemOrange
            self.detailLabel.text = detail
            self.progressBar.isHidden = true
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

        // 图片/视频优先，确保拿到真实文件而不是转码数据
        let order: [UTType] = [.image, .movie, .fileURL, .pdf, .audio, .data]
        guard let type = order.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            showResult(ok: false, title: "不支持的类型", detail: "无法识别这个文件")
            return
        }

        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
            guard let self else { return }
            guard let url else {
                self.showResult(ok: false, title: "读取文件失败",
                                detail: error?.localizedDescription ?? "未拿到文件地址")
                return
            }

            // 回调返回后临时文件会被删除，必须立刻复制
            let name = self.safeName(url.lastPathComponent)
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("sb-\(UUID().uuidString)-\(name)")
            do {
                try FileManager.default.copyItem(at: url, to: staged)
            } catch {
                self.showResult(ok: false, title: "暂存失败", detail: error.localizedDescription)
                return
            }

            let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                try? FileManager.default.removeItem(at: staged)
                self.showResult(ok: false, title: "文件为空", detail: name)
                return
            }

            self.pendingFile = staged
            self.pendingName = name
            self.pendingSize = size
            self.candidates = SBStore.candidates
            self.attemptIndex = 0
            self.uploadNext()
        }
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
                // 网络层失败 → 换下一个地址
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

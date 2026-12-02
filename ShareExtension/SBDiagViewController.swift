import UIKit

/// 抓包日志查看器：全量、可搜索、可导出。
///
/// 设计目标：不用再靠用户描述现象来猜问题。
/// 界面上直接看到每一行日志，支持按级别过滤、复制、分享。
final class SBDiagViewController: UIViewController {

    private let textView = UITextView()
    private let toolbar = UISegmentedControl(items: ["全部", "警告+错误", "只看错误", "网络"])
    private var filterIndex = 0
    private var timer: Timer?
    private var lastSnapshot = ""

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "抓包日志"
        view.backgroundColor = .systemBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "分享", style: .plain, target: self, action: #selector(shareTapped))
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "关闭", style: .plain, target: self, action: #selector(closeTapped))

        toolbar.selectedSegmentIndex = 0
        toolbar.addTarget(self, action: #selector(filterChanged), for: .valueChanged)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        textView.isEditable = false
        textView.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        // 关键：宽度跟随框架，不跟内容 —— 否则长 URL 会把宽度撑开
        textView.textContainer.widthTracksTextView = true
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        let bar = UILabel()
        bar.font = .systemFont(ofSize: 10)
        bar.textColor = .tertiaryLabel
        bar.numberOfLines = 2
        bar.lineBreakMode = .byTruncatingMiddle
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.text = "日志 \(SBLog.fileSizeText)\n\(SBLog.fileURL.path)"
        view.addSubview(bar)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),

            textView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            bar.topAnchor.constraint(equalTo: textView.bottomAnchor, constant: 4),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6)
        ])

        reload()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 只在界面可见时轮询，消失就停，不占资源
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.reload()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate()
        timer = nil
    }

    deinit {
        timer?.invalidate()
    }

    private func reload() {
        let text = buildText()
        // 内容没变就不刷新，避免每秒重排整个 UITextView
        guard text != lastSnapshot else { return }
        lastSnapshot = text

        // 记住原来的滚动位置，刷新后还原（否则会跳回顶部）
        let offset = textView.contentOffset
        textView.text = text
        if offset.y > 0, offset.y < textView.contentSize.height {
            textView.contentOffset = offset
        }
    }

    private func buildText() -> String {
        // 用 mergedText：App Group 可用时主 App 和扩展写同一个文件，
        // 合并后能看到两侧的日志。只读内存永远只看得到自己。
        let memLines = SBLog.mergedText(limit: 3000)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        let keep: [String]
        switch filterIndex {
        case 1: keep = memLines.filter { $0.contains(" WRN ") || $0.contains(" ERR ") }
        case 2: keep = memLines.filter { $0.contains(" ERR ") }
        case 3: keep = memLines.filter { $0.contains("[http]") }
        default: keep = memLines
        }

        var out = ""
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        out += "扩展 v\(v)    \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        out += "日志文件 \(SBLog.fileSizeText)   共 \(memLines.count) 行\n"
        if SBLog.isSharedFile {
            out += "共享状态：APP 和 EXT 写同一个文件（App Group 可用）\n"
        } else {
            out += "共享状态：⚠️ App Group 不可用，各进程写各自的文件\n"
        }
        out += "行首 APP/EXT 表示这条日志由谁产生\n"
        out += String(repeating: "─", count: 44) + "\n"

        if keep.isEmpty {
            out += "(当前过滤条件下没有日志)\n\n"
            out += "提示：\n"
            out += "· 刚发起的分享，等一两秒再看\n"
            out += "· 切到「全部」能看到所有内容\n"
            out += "· 想给作者看，点右上角「分享」导出完整日志\n"
        } else {
            out += keep.joined(separator: "\n")
        }
        return out
    }

    @objc private func filterChanged() {
        filterIndex = toolbar.selectedSegmentIndex
        lastSnapshot = ""      // 强制刷新
        reload()
    }

    @objc private func shareTapped() {
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let header = "ShareBridge 分享扩展诊断\n"
            + "扩展版本 \(v)\n"
            + "系统 \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            + "时间 \(Date())\n"

        let text = SBLog.exportText(header: header)

        // 分享字符串时系统只按 UTType 猜名字，存到「文件」里就变成
        // 一个叫「文本」的文件。改成先写成一个名字明确的 .txt 再分享 URL，
        // 文件名就能保留下来。
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "ShareBridge诊断-v\(v)-\(df.string(from: Date())).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            presentShare(items: [url])
        } catch {
            SBLog.error(SBLog.Cat.ui, "诊断文本写临时文件失败，退回纯文本分享", error)
            presentShare(items: [text])
        }
    }

    private func presentShare(items: [Any]) {
        let av = UIActivityViewController(activityItems: items, applicationActivities: nil)
        // iPad 上要指定 popover 锚点，否则崩溃
        if let pop = av.popoverPresentationController {
            pop.barButtonItem = navigationItem.rightBarButtonItem
        }
        present(av, animated: true)
    }

    @objc private func closeTapped() {
        dismiss(animated: true)
    }
}

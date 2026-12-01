import UIKit

/// 抓包日志查看器：全量、可搜索、可导出。
///
/// 设计目标：不用再靠用户描述现象来猜问题。
/// 界面上直接看到每一行日志，支持按级别过滤、复制、分享。
final class SBDiagViewController: UIViewController {

    private let textView = UITextView()
    private let toolbar = UISegmentedControl(items: ["全部", "警告+错误", "只看错误", "网络"])
    private var filterIndex = 0
    private var lines: [SBLog.Line] = []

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
        bar.numberOfLines = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.text = "日志文件 \(SBLog.fileSizeText) · \(SBLog.fileURL.path)"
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

        // 定时刷新，扩展运行中能看到实时日志
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.reload()
        }
        reload()
    }

    private func reload() {
        lines = SBLog.recent(limit: 2000)
        // 也把文件里的历史读进来（重启前的记录）
        var combined = lines
        if let data = try? Data(contentsOf: SBLog.fileURL),
           let s = String(data: data, encoding: .utf8) {
            // 文件是全量，直接解析成行展示文本
            let fileLines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if fileLines.count > combined.count {
                textView.text = filteredText(fromRaw: fileLines)
                return
            }
        }
        textView.text = filteredText(fromRaw: combined.map { $0.formatted })
    }

    private func filteredText(fromRaw raw: [String]) -> String {
        let keep: [String]
        switch filterIndex {
        case 1: keep = raw.filter { $0.contains(" WRN ") || $0.contains(" ERR ") }
        case 2: keep = raw.filter { $0.contains(" ERR ") }
        case 3: keep = raw.filter { $0.contains("[http]") }
        default: keep = raw
        }

        var header = ""
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        header += "扩展 v\(v)  系统 \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        header += "日志文件 \(SBLog.fileSizeText)\n"
        header += String(repeating: "─", count: 40) + "\n"

        if keep.isEmpty {
            return header + "(当前过滤条件下没有日志)\n\n提示：\n"
                + "· 如果是刚发起的分享，等一两秒再看\n"
                + "· 「全部」标签能看到所有内容"
        }
        return header + keep.joined(separator: "\n")
    }

    @objc private func filterChanged() {
        filterIndex = toolbar.selectedSegmentIndex
        reload()
    }

    @objc private func shareTapped() {
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let header = "ShareBridge 分享扩展诊断\n扩展版本 \(v)\n"
            + "系统 \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            + "时间 \(Date())\n"

        let text = SBLog.exportText(header: header)

        let av = UIActivityViewController(activityItems: [text], applicationActivities: nil)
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

import SwiftUI
import UIKit
import QuickLook
import AVKit
import UniformTypeIdentifiers

// MARK: - 模型

struct PickedFile: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let bytes: Int64
}

struct PreviewItem: Identifiable {
    let id = UUID()
    /// 本地文件（图片、文档等已下载的内容）
    let url: URL
    /// 远程直链（视频用，支持 Range 边下边播，不落地）
    var remoteURL: URL? = nil
    let name: String
}

struct PickedImage: Transferable {
    let file: PickedFile
    static let maxImageBytes = 120 * 1024 * 1024

    static var transferRepresentation: some TransferRepresentation {
        // 视频走文件路径，不占内存
        FileRepresentation(importedContentType: .movie) { received in
            let name = received.file.lastPathComponent
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("vid-\(UUID().uuidString)-\(name)")
            try FileManager.default.copyItem(at: received.file, to: staged)
            let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
            return PickedImage(file: PickedFile(name: name, url: staged, bytes: size))
        }
        // 图片读成 Data 再落盘
        DataRepresentation(importedContentType: .image) { data in
            guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            guard data.count <= maxImageBytes else {
                throw NSError(domain: "ShareBridge", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "图片太大，请用「分享」方式传"
                ])
            }
            let ext = Self.detectImageExtension(data)
            let stamp = Int(Date().timeIntervalSince1970)
            let rand = String(UUID().uuidString.prefix(6))
            let name = "IMG-\(stamp)-\(rand).\(ext)"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url)
            return PickedImage(file: PickedFile(name: name, url: url, bytes: Int64(data.count)))
        }
    }

    private static func detectImageExtension(_ data: Data) -> String {
        guard data.count >= 12 else { return "jpg" }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "png" }
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "gif" }
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return "webp" }
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return "heic" }
        return "jpg"
    }
}

// MARK: - 预览

/// 文件预览面板
///
/// 不用 QLPreviewController 直接当 sheet：它在 Form 里弹 sheet 时经常退不出去。
/// 包进 NavigationStack + 明确的关闭按钮，行为可控。
struct FilePreviewSheet: View {
    let item: PreviewItem
    @Environment(\.dismiss) private var dismiss

    private var ext: String {
        (item.name as NSString).pathExtension.lowercased()
    }

    private var isImage: Bool {
        ["jpg", "jpeg", "png", "heic", "gif", "webp"].contains(ext)
    }

    private var isVideo: Bool {
        ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext)
    }

    /// 视频优先用远程直链（边下边播），没有再退回本地文件
    private var videoURL: URL? {
        item.remoteURL ?? (isVideo ? item.url : nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isVideo, let vurl = videoURL {
                    VideoPlayerView(url: vurl, title: item.name)
                } else if isImage, let ui = UIImage(contentsOfFile: item.url.path) {
                    ImagePreview(image: ui)
                } else {
                    EmbeddedQuickLook(url: item.url)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }.bold()
                }
                ToolbarItem(placement: .cancellationAction) {
                    ShareLink(item: item.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

/// 全屏视频页
///
/// 视频单独用 fullScreenCover 呈现：sheet 的卡片式容器会干扰
/// AVPlayerViewController 的视频图层合成，出现过有声无画。
struct VideoPlayerScreen: View {
    let item: PreviewItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let vurl = item.remoteURL {
                    VideoPlayerView(url: vurl, title: item.name)
                } else {
                    VideoPlayerView(url: item.url, title: item.name)
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }.bold()
                }
            }
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
    }
}

/// 视频播放器
///
/// 用 AVPlayerViewController 而不是 QuickLook：
/// QuickLook 预览视频时没有传输控制条，不能拖动进度。
///
/// 直接喂远程 URL，靠服务端的 Range 支持边下边播。
///
/// 两个坑（上一版踩过）：
///   1. 不要用 loadValuesAsynchronously 预探 playable，
///      它对远程 HTTP 经常不回调，表现是永远「准备中」。
///   2. 不要等 status 变 readyToPlay 才挂播放器视图。
///      音频已经出声、画面却不出，就是因为控制器没被及时加进视图层级。
///      现在创建播放器后立刻挂上，缓冲提示做成一层的浮层。
struct VideoPlayerView: View {
    let url: URL
    let title: String

    @State private var player: AVPlayer?
    @State private var buffering = true
    @State private var errorText: String?
    @State private var ticks = 0
    @State private var timer: Timer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let err = errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.orange)
                    Text("无法播放").font(.headline).foregroundStyle(.white)
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            } else if let player {
                // 播放器立刻上屏，不等任何状态
                AVPlayerControllerRepresentable(player: player)

                // 缓冲提示浮在上层，不拦截触摸，控制条照常可用
                if buffering {
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text(ticks > 4 ? "缓冲中…" : "准备中…")
                            .font(.footnote)
                            .foregroundStyle(.white)
                    }
                    .padding(20)
                    .background(.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .allowsHitTesting(false)
                }
            } else {
                ProgressView("准备中…").tint(.white)
            }
        }
        .onAppear(perform: setup)
        .onDisappear(perform: teardown)
    }

    private func setup() {
        guard player == nil else { return }

        // URL 里已经带 token，不需要额外请求头
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        p.allowsExternalPlayback = true
        player = p
        p.play()

        // 轮询状态只用来控制「缓冲提示」的显示与错误提示，
        // 不影响播放器是否挂载
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
            ticks += 1
            switch item.status {
            case .readyToPlay:
                buffering = false
                t.invalidate()
                timer = nil
            case .failed:
                t.invalidate()
                timer = nil
                errorText = item.error?.localizedDescription ?? "解码失败"
            case .unknown:
                if ticks > 40 {          // 20 秒
                    t.invalidate()
                    timer = nil
                    errorText = "连接超时，检查电脑端是否运行、是否同一 Wi-Fi"
                }
            @unknown default:
                break
            }
        }
        // 滚动/手势期间也保持触发
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func teardown() {
        timer?.invalidate()
        timer = nil
        player?.pause()
        player = nil
    }
}

struct AVPlayerControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let c = AVPlayerViewController()
        c.player = player
        c.showsPlaybackControls = true      // ← 这就是进度条、快进、后退
        c.allowsPictureInPicturePlayback = true
        c.entersFullScreenWhenPlaybackBegins = true
        return c
    }
    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

/// 图片预览
///
/// 关键：用 GeometryReader 拿可用尺寸再等比算宽高。
/// 之前用 ScrollView + frame(maxWidth: .infinity)，双向滚动里拿不到确定值，
/// 图片会按原始像素渲染，大图只露左上角。
struct ImagePreview: View {
    let image: UIImage

    @State private var zoom: CGFloat = 1.0
    @State private var lastZoom: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            let base = fitSize(in: geo.size)

            ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: base.width * zoom, height: base.height * zoom)
                    .frame(minWidth: geo.size.width,
                           minHeight: geo.size.height,
                           alignment: .center)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in zoom = clamp(lastZoom * v) }
                            .onEnded { _ in
                                lastZoom = zoom
                                if zoom < 1.01 { resetZoom() }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if zoom > 1 { resetZoom() }
                            else { zoom = 2.5; lastZoom = 2.5 }
                        }
                    }
            }
            .background(Color(.systemBackground))
        }
    }

    private func clamp(_ s: CGFloat) -> CGFloat { min(max(s, 0.5), 8) }

    /// 等比缩放到容器内，小图不放大
    private func fitSize(in container: CGSize) -> CGSize {
        let iw = image.size.width, ih = image.size.height
        guard iw > 0, ih > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let r = min(container.width / iw, container.height / ih, 1.0)
        return CGSize(width: iw * r, height: ih * r)
    }

    private func resetZoom() {
        withAnimation(.easeInOut(duration: 0.15)) {
            zoom = 1
            lastZoom = 1
        }
    }
}

struct EmbeddedQuickLook: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            PreviewURLItem(url: url)
        }
    }
}

final class PreviewURLItem: NSObject, QLPreviewItem {
    let previewItemURL: URL!
    init(url: URL) { self.previewItemURL = url }
}

// MARK: - 诊断

/// 全量抓包日志界面
///
/// 数据源是 Shared/SBLog.swift —— 和分享扩展同一套日志系统，
/// 所以 App 里能看到自己发的请求，也能看到扩展留的记录（同一个 App Group 文件）。
struct DiagnosticsView: View {
    /// 旧接口保留：外部仍可传一段现成文本
    let text: String

    @Environment(\.dismiss) private var dismiss
    @State private var filter = 0
    @State private var snapshot = ""
    @State private var timer: Timer?
    @State private var exportURL: URL?

    private let filters = ["全部", "警告+错误", "只看错误", "网络"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $filter) {
                    ForEach(0..<filters.count, id: \.self) { i in
                        Text(filters[i]).tag(i)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                ScrollView {
                    Text(snapshot)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }

                HStack {
                    Text("日志 \(SBLog.fileSizeText)")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("清空") {
                        SBLog.clear()
                        rebuild()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .navigationTitle("抓包日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // 不能直接 ShareLink(item: exportFile()) —— 那会在每次
                    // body 重算时都写一遍文件（这里每秒刷新一次）。
                    // 改成点击时才生成，再用 sheet 弹出。
                    Button("导出") { exportURL = makeExportFile() }
                }
            }
        }
        .onAppear {
            rebuild()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                rebuild()
            }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
        // 切过滤档要立刻生效，不能等下一个 tick
        .onChange(of: filter) { _ in
            rebuild()
        }
        // 有网址就用系统分享面板；导出完清空，下次点击重新生成
        .sheet(isPresented: Binding(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            if let u = exportURL {
                ShareSheet(url: u)
            }
        }
    }

    private func rebuild() {
        let currentFilter = filter
        let fallbackText = text
        DispatchQueue.global(qos: .utility).async {
            // 用 mergedText 而不是 recent：App Group 可用时，
            // 主 App 和扩展写同一个 sb_diag.log，合并后在这里能同时看到
            // APP 和 EXT 两侧的日志。只读内存的话永远只看得到自己。
            let all = SBLog.mergedText(limit: 3000)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)

            let keep: [String]
            switch currentFilter {
            case 1: keep = all.filter { $0.contains(" WRN ") || $0.contains(" ERR ") }
            case 2: keep = all.filter { $0.contains(" ERR ") }
            case 3: keep = all.filter { $0.contains("[http]") }
            default: keep = all
            }

            let shared = SBLog.isSharedFile
            var out = "ShareBridge \(SBUpdater.currentVersion)   \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            out += "日志文件 \(SBLog.fileSizeText)   共 \(all.count) 行\n"
            if shared {
                out += "共享状态：APP 和 EXT 写同一个文件（App Group 可用）\n"
            } else {
                out += "共享状态：⚠️ App Group 不可用，各进程写各自的文件\n"
            }
            out += "行首 APP/EXT 表示这条日志由谁产生\n"
            out += String(repeating: "─", count: 44) + "\n"

            if keep.isEmpty {
                out += "(当前过滤条件下没有日志)\n\n"
                out += "提示：\n"
                out += "· 所有接口都会记录，包括 ping / upload / chunk /\n"
                out += "  chunk-complete / uploads / delete / file\n"
                out += "· 想给作者看，点右上角「导出」\n"
                // 没有日志时把旧的文本模式内容带上，保证老调用方不空手而归
                if !fallbackText.isEmpty {
                    out += "\n" + String(repeating: "─", count: 44) + "\n"
                    out += fallbackText
                }
            } else {
                out += keep.joined(separator: "\n")
            }

            DispatchQueue.main.async {
                if out != snapshot { snapshot = out }
            }
        }
    }

    /// 导出成有名字的 .txt，避免存到「文件」里变成「文本」
    private func makeExportFile() -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "ShareBridge诊断-v\(SBUpdater.currentVersion)-\(df.string(from: Date())).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)

        let header = "ShareBridge 诊断\n"
            + "版本 \(SBUpdater.currentVersion)\n"
            + "系统 \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            + "时间 \(Date())\n"

        let body = SBLog.exportText(header: header)
        try? body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

/// 用 UIActivityViewController 分享一个文件 URL
///
/// 为什么不用 SwiftUI 的 ShareLink：ShareLink(item:) 在 body 重算时
/// 会对 item 求值，而这个页面每秒刷新一次，会反复写文件。
/// 用按钮 + sheet 只在用户点击时生成一次。
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 选择器

struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        p.allowsMultipleSelection = true
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ c: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}

struct CameraPicker: UIViewControllerRepresentable {
    let onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPick: (UIImage) -> Void
        init(onPick: @escaping (UIImage) -> Void) { self.onPick = onPick }
        func imagePickerController(_ p: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { onPick(img) }
            p.dismiss(animated: true)
        }
        func imagePickerControllerDidCancel(_ p: UIImagePickerController) {
            p.dismiss(animated: true)
        }
    }
}

// MARK: - 格式化

func byteText(_ b: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f.string(fromByteCount: b)
}

func timeText(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f.string(from: d)
}

func iconFor(_ name: String) -> String {
    switch (name as NSString).pathExtension.lowercased() {
    case "jpg", "jpeg", "png", "heic", "gif", "webp": return "photo"
    case "mov", "mp4", "m4v": return "video"
    case "pdf": return "doc.richtext"
    case "zip", "rar", "7z": return "archivebox"
    case "doc", "docx": return "doc.text"
    case "xls", "xlsx": return "tablecells"
    case "ppt", "pptx": return "rectangle.on.rectangle"
    case "mp3", "wav", "m4a": return "music.note"
    case "txt", "md": return "text.alignleft"
    default: return "doc"
    }
}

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
            let stamp = Int(Date().timeIntervalSince1970)
            let rand = String(UUID().uuidString.prefix(6))
            let name = "IMG-\(stamp)-\(rand).jpg"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url)
            return PickedImage(file: PickedFile(name: name, url: url, bytes: Int64(data.count)))
        }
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

/// 视频播放器
///
/// 用 AVPlayerViewController 而不是 QuickLook：
/// QuickLook 预览视频时没有传输控制条，不能拖动进度。
///
/// 直接喂远程 URL，靠服务端的 Range 支持边下边播，
/// 893 MB 的视频也不用等它整个下载完。
struct VideoPlayerView: View {
    let url: URL
    let title: String

    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.orange)
                    Text("无法播放")
                        .font(.headline)
                    Text("可能是格式不支持，或网络中断")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let player {
                AVPlayerControllerRepresentable(player: player)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                ProgressView("准备中…")
            }
        }
        .onAppear(perform: setup)
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func setup() {
        guard player == nil else { return }

        // 令牌放在请求头里，AVPlayer 每次 Range 请求都会带上
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["X-Token": SBStore.token]
        ])

        // 先探一下能不能播，避免黑屏没提示
        asset.loadValuesAsynchronously(forKeys: ["playable", "duration"]) { [weak asset] in
            DispatchQueue.main.async {
                guard let asset else { return }
                var err: NSError?
                let status = asset.statusOfValue(forKey: "playable", error: &err)
                if status == .failed || !asset.isPlayable {
                    failed = true
                    return
                }
                let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                p.allowsExternalPlayback = true
                player = p
                p.play()
            }
        }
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

struct DiagnosticsView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("诊断信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                }
            }
        }
    }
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

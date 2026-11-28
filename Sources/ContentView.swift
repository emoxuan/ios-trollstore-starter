import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

struct ContentView: View {
    // 可编辑输入
    @State private var lanInput = ""
    @State private var wanInput = ""
    @State private var tokenInput = ""

    // 已保存的（驱动 UI 状态）
    @State private var savedLan = ""
    @State private var savedWan = ""
    @State private var savedToken = ""

    // 连接检测
    @State private var lanStatus = "未检测"
    @State private var wanStatus = "未检测"
    @State private var checking = false

    // 待上传
    @State private var pickedFiles: [PickedFile] = []
    @State private var showFilePicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false

    // 上传状态
    @State private var uploading = false
    @State private var progress: Double = 0
    @State private var statusText = ""
    @State private var records: [SBUploader.Record] = []

    // 键盘焦点，用于主动收起
    @FocusState private var focused: Field?

    enum Field: Hashable { case lan, wan, token }

    private var ready: Bool {
        !savedToken.isEmpty && (!savedLan.isEmpty || !savedWan.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                configSection
                if ready {
                    connectionSection
                    pickSection
                    if !pickedFiles.isEmpty { pendingSection }
                    if uploading || !statusText.isEmpty { uploadStatusSection }
                    recordsSection
                }
            }
            .navigationTitle("ShareBridge")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if !pickedFiles.isEmpty && !uploading {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("上传", action: startUpload).bold()
                    }
                }
                // 键盘弹出时给一个明确的收起按钮
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { focused = nil }
                }
            }
            .onAppear(perform: reloadConfig)
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                loadPhotos(items)
            }
            .sheet(isPresented: $showFilePicker) {
                DocumentPicker { urls in
                    for u in urls { addFile(url: u) }
                }
            }
            .sheet(isPresented: $showCamera) {
                CameraPicker { img in saveTempImage(img) }
            }
        }
    }

    // MARK: - 配置区

    private var configSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("局域网地址").font(.caption).foregroundStyle(.secondary)
                TextField("192.168.1.100:8737", text: $lanInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focused, equals: .lan)
                    .submitLabel(.done)
                    .onSubmit { focused = nil }
                if !lanInput.isEmpty, let fixed = previewURL(lanInput) {
                    if fixed != lanInput.trimmingCharacters(in: .whitespaces) {
                        Text("将保存为 \(fixed)")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("公网地址（可选）").font(.caption).foregroundStyle(.secondary)
                TextField("https://你的域名", text: $wanInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focused, equals: .wan)
                    .submitLabel(.done)
                    .onSubmit { focused = nil }
                if !wanInput.isEmpty, let fixed = previewURL(wanInput) {
                    if fixed != wanInput.trimmingCharacters(in: .whitespaces) {
                        Text("将保存为 \(fixed)")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("访问令牌").font(.caption).foregroundStyle(.secondary)
                TextField("在电脑端 ShareBridge 界面复制", text: $tokenInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused, equals: .token)
                    .submitLabel(.done)
                    .onSubmit { focused = nil }
            }

            Button {
                focused = nil
                saveConfig()
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    Text("保存配置")
                }
            }
            .buttonStyle(.borderless)          // Form 里必须显式给样式，否则点击区域异常
            .contentShape(Rectangle())          // 扩大命中区域

            // 提示基于「当前输入」而不是已保存的，避免填了还提示未填
            let hasAddrNow = !lanInput.isEmpty || !wanInput.isEmpty
            let hasTokenNow = !tokenInput.isEmpty
            if !(hasAddrNow && hasTokenNow) {
                Text(hasAddrNow ? "还差令牌" : (hasTokenNow ? "还差服务器地址" : "请填写服务器地址和令牌"))
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if ready {
                Button("重新编辑配置") { startEditing() }
                Button("清除令牌", role: .destructive) {
                    SBStore.clearToken()
                    reloadConfig()
                    tokenInput = ""
                    statusText = "令牌已清除"
                }
            }
        } header: {
            Text("第 1 步：填服务器信息")
        } footer: {
            Text("地址和令牌只存在本机，不打包进安装包。\n协议头可写可不写：局域网地址自动补 http://，公网域名自动补 https://。写了就按你写的来。")
        }
    }

    private var connectionSection: some View {
        Section {
            Button { checkAll() } label: {
                HStack {
                    Image(systemName: checking ? "hourglass" : "wifi")
                    Text(checking ? "检测中…" : "检测连接")
                }
            }
            .disabled(checking)

            LabeledContent("局域网", value: lanStatus)
            if !savedWan.isEmpty { LabeledContent("公网", value: wanStatus) }
        } header: {
            Text("第 2 步：确认能连通")
        } footer: {
            Text("首次点这个按钮时系统会询问本地网络权限，请选「允许」。分享扩展自己没有权限弹窗。")
        }
    }

    // MARK: - 选择

    private var pickSection: some View {
        Section("第 3 步：选择内容") {
            Button { focused = nil; showFilePicker = true } label: {
                Label("从「文件」选择", systemImage: "folder")
            }
            PhotosPicker(selection: $photoItems, maxSelectionCount: 10,
                         matching: .any(of: [.images, .videos])) {
                Label("从「照片」选择", systemImage: "photo.on.rectangle")
            }
            Button { focused = nil; showCamera = true } label: {
                Label("拍照", systemImage: "camera")
            }
            .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
        }
    }

    private var pendingSection: some View {
        Section {
            ForEach(pickedFiles) { f in
                HStack {
                    Image(systemName: iconFor(f.name)).foregroundStyle(.blue).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.name).font(.subheadline).lineLimit(1)
                        Text(byteText(f.bytes)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        pickedFiles.removeAll { $0.id == f.id }
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !uploading {
                Button(role: .destructive) { pickedFiles.removeAll() } label: {
                    Label("清空", systemImage: "trash")
                }
            }
        } header: {
            Text("待上传（\(pickedFiles.count) 个，共 \(byteText(pickedFiles.reduce(0) { $0 + $1.bytes }))）")
        }
    }

    private var uploadStatusSection: some View {
        Section("上传") {
            if uploading {
                ProgressView(value: progress) { Text(statusText).font(.footnote) }
            } else {
                Text(statusText).font(.footnote)
            }
        }
    }

    private var recordsSection: some View {
        Section {
            if records.isEmpty {
                Text("还没有上传记录").foregroundStyle(.secondary).font(.footnote)
            } else {
                ForEach(records) { r in
                    HStack {
                        Image(systemName: r.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(r.success ? .green : .red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).font(.subheadline).lineLimit(1)
                            Text("\(byteText(r.bytes)) · \(r.viaLan ? "局域网" : "公网") · \(timeText(r.date))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button(role: .destructive) {
                    SBUploader.shared.clearRecords()
                    records = []
                } label: {
                    Label("清空记录", systemImage: "trash")
                }
            }
        } header: {
            Text("最近上传")
        }
    }

    // MARK: - 配置

    private func reloadConfig() {
        savedLan = SBStore.lan
        savedWan = SBStore.wan
        savedToken = SBStore.token
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
        records = SBUploader.shared.loadRecords()
    }

    /// 进入编辑态：把已保存的值回填到输入框，方便直接改
    private func startEditing() {
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
        focused = .lan
    }

    private func saveConfig() {
        var ok = true

        // 局域网：填了就覆盖，清空则删除
        if lanInput.isEmpty {
            SBStore.clearLan()
        } else if !SBStore.setLan(lanInput) {
            ok = false
        }

        // 公网：填了就覆盖，清空则删除
        if wanInput.isEmpty {
            SBStore.clearWan()
        } else if !SBStore.setWan(wanInput) {
            ok = false
        }

        // 令牌：填了就覆盖，清空不动（避免误删）
        if !tokenInput.isEmpty, !SBStore.setToken(tokenInput) {
            ok = false
        }

        if ok {
            // 只有成功才回填，失败时保留用户输入，方便修改
            reloadConfig()
            statusText = "配置已保存"
        } else {
            statusText = "保存失败：地址格式不对"
        }
        lanStatus = "未检测"
        wanStatus = "未检测"
    }

    /// 输入框下方的规范化预览
    private func previewURL(_ raw: String) -> String? {
        let t = SBStore.normalizeURL(raw)
        return t.isEmpty ? nil : t
    }

    // MARK: - 检测

    private func checkAll() {
        focused = nil
        checking = true
        lanStatus = savedLan.isEmpty ? "未配置" : "检测中…"
        wanStatus = savedWan.isEmpty ? "未配置" : "检测中…"

        let group = DispatchGroup()

        if !savedLan.isEmpty {
            group.enter()
            SBUploader.shared.ping(savedLan) { r in
                DispatchQueue.main.async {
                    self.lanStatus = r.ok ? "✅ 正常（\(r.host ?? "-")）" : r.message
                }
                group.leave()
            }
        }
        if !savedWan.isEmpty {
            group.enter()
            SBUploader.shared.ping(savedWan) { r in
                DispatchQueue.main.async {
                    self.wanStatus = r.ok ? "✅ 正常（\(r.host ?? "-")）" : r.message
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { checking = false }
    }

    // MARK: - 文件

    private func addFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("pick-\(UUID().uuidString)-\(name)")
        do {
            try FileManager.default.copyItem(at: url, to: staged)
            let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            pickedFiles.append(PickedFile(name: name, url: staged, bytes: size))
        } catch {
            statusText = "读取 \(name) 失败：\(error.localizedDescription)"
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        let snapshot = items
        photoItems = []

        for item in snapshot {
            item.loadTransferable(type: PickedImage.self) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let p):
                        if let p { pickedFiles.append(p.file) }
                        else { statusText = "有一项读取失败（iCloud 可能未下载完成）" }
                    case .failure(let e):
                        statusText = "读取失败：\(e.localizedDescription)"
                    }
                }
            }
        }
    }

    private func saveTempImage(_ image: UIImage) {
        guard let data = image.jpegData(compressionQuality: 0.9) else { return }
        let name = "IMG-\(Int(Date().timeIntervalSince1970)).jpg"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url)
            pickedFiles.append(PickedFile(name: name, url: url, bytes: Int64(data.count)))
        } catch {
            statusText = "保存照片失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 上传

    private func startUpload() {
        guard !uploading, !pickedFiles.isEmpty else { return }
        uploading = true
        progress = 0
        statusText = "准备上传…"

        let list = pickedFiles
        let total = list.reduce(Int64(0)) { $0 + $1.bytes }
        var sentBefore: Int64 = 0

        func next(_ idx: Int) {
            guard idx < list.count else {
                DispatchQueue.main.async {
                    self.uploading = false
                    self.progress = 1
                    self.statusText = "全部完成（\(list.count) 个）"
                    self.pickedFiles.removeAll()
                    self.records = SBUploader.shared.loadRecords()
                }
                return
            }
            let f = list[idx]
            DispatchQueue.main.async {
                self.statusText = "上传中 \(idx + 1)/\(list.count)：\(f.name)"
            }
            SBUploader.shared.upload(fileURL: f.url, filename: f.name, progress: { p in
                let overall = total > 0
                    ? (Double(sentBefore) + p * Double(f.bytes)) / Double(total)
                    : p
                DispatchQueue.main.async { self.progress = overall }
            }, completion: { result in
                switch result {
                case .success(let r):
                    SBUploader.shared.addRecord(.init(name: r.savedName, bytes: r.bytes,
                                                      date: Date(), viaLan: r.viaLan,
                                                      success: true, note: ""))
                case .failure(let e):
                    SBUploader.shared.addRecord(.init(name: f.name, bytes: f.bytes,
                                                      date: Date(), viaLan: false,
                                                      success: false,
                                                      note: e.localizedDescription))
                    DispatchQueue.main.async {
                        self.statusText = "\(f.name) 失败：\(e.localizedDescription)"
                    }
                }
                sentBefore += f.bytes
                try? FileManager.default.removeItem(at: f.url)
                next(idx + 1)
            })
        }
        next(0)
    }
}

// MARK: - 模型

struct PickedFile: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let bytes: Int64
}

struct PickedImage: Transferable {
    let file: PickedFile

    static let maxImageBytes = 120 * 1024 * 1024

    static var transferRepresentation: some TransferRepresentation {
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
        DataRepresentation(importedContentType: .image) { data in
            guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            guard data.count <= maxImageBytes else {
                let sizeText = byteText(Int64(data.count))
                throw NSError(domain: "ShareBridge", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "图片太大（\(sizeText)），请用「分享」方式传"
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
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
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
        func imagePickerControllerDidCancel(_ p: UIImagePickerController) { p.dismiss(animated: true) }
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

struct ContentView_Previews: PreviewProvider {
    static var previews: some View { ContentView() }
}

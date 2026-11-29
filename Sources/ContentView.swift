import SwiftUI
import UIKit
import QuickLook
import PhotosUI
import UniformTypeIdentifiers

struct ContentView: View {
    // 配置输入
    @State private var lanInput = ""
    @State private var wanInput = ""
    @State private var tokenInput = ""

    // 已保存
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

    // 已收文件（服务端）
    @State private var remoteFiles: [SBUploader.RemoteFile] = []
    @State private var loadingRemote = false
    @State private var remoteError = ""
    @State private var previewItem: PreviewItem?
    @State private var pendingDelete: SBUploader.RemoteFile?
    @State private var showDiagnostics = false

    // 更新检查
    @State private var checkingUpdate = false
    @State private var updateInfo: SBUpdater.UpdateInfo?
    @State private var showUpdateAlert = false
    @State private var updateAlertTitle = ""
    @State private var updateAlertMessage = ""

    @FocusState private var focused: Field?
    enum Field: Hashable { case lan, wan, token }

    private var ready: Bool { !savedToken.isEmpty && (!savedLan.isEmpty || !savedWan.isEmpty) }
    private var activeBase: String { savedLan.isEmpty ? savedWan : savedLan }

    var body: some View {
        NavigationStack {
            Form {
                configSection
                if ready {
                    connectionSection
                    pickSection
                    if !pickedFiles.isEmpty { pendingSection }
                    if uploading || !statusText.isEmpty { uploadStatusSection }
                    remoteSection
                }
                aboutSection
            }
            .navigationTitle("ShareBridge")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            focused = nil
                            Task { await refreshRemote() }
                        } label: {
                            Label("刷新已收文件", systemImage: "arrow.clockwise")
                        }
                        Button {
                            checkUpdate()
                        } label: {
                            Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button {
                            showDiagnostics = true
                        } label: {
                            Label("诊断信息", systemImage: "stethoscope")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { focused = nil }
                }
            }
            .onAppear(perform: reloadConfig)
            .task {
                if ready { await refreshRemote() }
            }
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
            .sheet(isPresented: $showDiagnostics) {
                DiagnosticsView(text: SBUploader.shared.diagnosticText())
            }
            .sheet(item: $previewItem) { item in
                FilePreviewSheet(item: item)
            }
            .alert("确认删除？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), presenting: pendingDelete) { item in
                Button("删除", role: .destructive) {
                    confirmDelete(item)
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: { item in
                Text("「\(item.name)」会从电脑上一并删除，无法恢复。")
            }
            .alert(updateAlertTitle, isPresented: $showUpdateAlert) {
                if let info = updateInfo, info.isNewer {
                    Button("用 TrollStore 安装") { installUpdate(info) }
                    Button("打开 Release 页面") {
                        SBUpdater.shared.openReleasePage(info.releasePage)
                    }
                    Button("以后再说", role: .cancel) {}
                } else {
                    Button("好", role: .cancel) {}
                }
            } message: {
                Text(updateAlertMessage)
            }
        }
    }

    // MARK: - 配置

    private var configSection: some View {
        Section {
            labeledField("局域网地址", text: $lanInput,
                         placeholder: "192.168.1.100:8737", field: .lan)

            labeledField("公网地址（可选）", text: $wanInput,
                         placeholder: "https://你的域名", field: .wan)

            labeledField("访问令牌", text: $tokenInput,
                         placeholder: "在电脑端 ShareBridge 界面复制", field: .token)

            Button {
                focused = nil
                saveConfig()
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    Text("保存配置")
                }
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())

            let hasAddr = !lanInput.isEmpty || !wanInput.isEmpty
            let hasToken = !tokenInput.isEmpty
            if !(hasAddr && hasToken) {
                Text(hasAddr ? "还差令牌" : (hasToken ? "还差服务器地址" : "请填写服务器地址和令牌"))
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if ready {
                Button("重新编辑配置") { startEditing() }
                Button("清除令牌", role: .destructive) {
                    SBStore.clearToken()
                    reloadConfig()
                    statusText = "令牌已清除"
                }
            }
        } header: {
            Text("第 1 步：填服务器信息")
        } footer: {
            Text("地址和令牌只存在本机，不打包进安装包。\n协议头可写可不写：局域网地址自动补 http://，公网域名自动补 https://。")
        }
    }

    private func labeledField(_ title: String, text: Binding<String>,
                              placeholder: String, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focused, equals: field)
                .submitLabel(.done)
                .onSubmit { focused = nil }
            let raw = text.wrappedValue
            if !raw.isEmpty, let fixed = normalized(raw),
               fixed != raw.trimmingCharacters(in: .whitespaces) {
                Text("将保存为 \(fixed)")
                    .font(.caption2)
                    .foregroundStyle(.blue)
            }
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

    private var pickSection: some View {
        Section("第 3 步：上传") {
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

            if !pickedFiles.isEmpty && !uploading {
                Button("上传 \(pickedFiles.count) 个文件（\(byteText(pickedFiles.reduce(0) { $0 + $1.bytes }))）") {
                    startUpload()
                }
                .bold()
            }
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
                    if !uploading {
                        Button {
                            pickedFiles.removeAll { $0.id == f.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !uploading {
                Button(role: .destructive) { pickedFiles.removeAll() } label: {
                    Label("清空", systemImage: "trash")
                }
            }
        } header: {
            Text("待上传")
        }
    }

    private var uploadStatusSection: some View {
        Section("上传进度") {
            if uploading {
                ProgressView(value: progress) { Text(statusText).font(.footnote) }
            } else {
                Text(statusText).font(.footnote)
            }
        }
    }

    // MARK: - 已收文件

    private var remoteSection: some View {
        Section {
            if loadingRemote {
                HStack { ProgressView(); Text("读取中…").font(.footnote) }
            } else if !remoteError.isEmpty {
                Text(remoteError).font(.footnote).foregroundStyle(.red)
            } else if remoteFiles.isEmpty {
                Text("电脑上还没有收到的文件").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(remoteFiles) { f in
                    HStack {
                        Image(systemName: iconFor(f.name))
                            .foregroundStyle(f.exists ? .blue : .gray)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).font(.subheadline).lineLimit(1)
                            Text("\(byteText(f.size)) · \(f.time)"
                                 + (f.exists ? "" : " · 已移走"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if f.exists {
                            Button {
                                openRemote(f)
                            } label: {
                                Image(systemName: "eye")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button(role: .destructive) {
                            deleteRemote(f)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            Button {
                Task { await refreshRemote() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .disabled(loadingRemote)
        } header: {
            Text("电脑上的文件（\(remoteFiles.count)）")
        } footer: {
            Text("点眼睛图标在手机上预览或下载；点垃圾桶会连电脑上的文件一起删除。")
        }
    }

    // MARK: - 关于与更新

    private var aboutSection: some View {
        Section {
            LabeledContent("当前版本", value: SBUpdater.currentVersionFull)

            Button {
                checkUpdate()
            } label: {
                HStack {
                    Image(systemName: checkingUpdate
                          ? "hourglass" : "arrow.triangle.2.circlepath")
                    Text(checkingUpdate ? "检查中…" : "检查更新")
                }
            }
            .disabled(checkingUpdate)

            if let info = updateInfo {
                if info.isNewer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("有新版本 \(info.latestVersion)").font(.footnote).bold()
                            .foregroundStyle(.blue)
                        if !info.notes.isEmpty {
                            Text(info.notes)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(6)
                        }
                    }
                    Button("用 TrollStore 安装 \(info.latestVersion)") {
                        installUpdate(info)
                    }
                    .bold()
                } else {
                    Text("已是最新版本").font(.footnote).foregroundStyle(.green)
                }

                Button("打开 Release 页面") {
                    SBUpdater.shared.openReleasePage(info.releasePage)
                }
                .font(.footnote)
            }
        } header: {
            Text("关于")
        } footer: {
            Text("「用 TrollStore 安装」会直接调起 TrollStore 覆盖安装，不需要先删除。")
        }
    }

    private func checkUpdate() {
        guard !checkingUpdate else { return }
        focused = nil
        checkingUpdate = true

        SBUpdater.shared.check { result in
            DispatchQueue.main.async {
                self.checkingUpdate = false
                switch result {
                case .success(let info):
                    self.updateInfo = info
                    if info.isNewer {
                        self.updateAlertTitle = "发现新版本 \(info.latestVersion)"
                        self.updateAlertMessage = info.notes.isEmpty
                            ? "当前 \(SBUpdater.currentVersion)，最新 \(info.latestVersion)。"
                            : String(info.notes.prefix(400))
                    } else {
                        self.updateAlertTitle = "已是最新"
                        self.updateAlertMessage = "当前版本 \(SBUpdater.currentVersionFull)"
                    }
                    self.showUpdateAlert = true
                case .failure(let e):
                    self.updateInfo = nil
                    self.updateAlertTitle = "检查失败"
                    self.updateAlertMessage = e.localizedDescription
                    self.showUpdateAlert = true
                }
            }
        }
    }

    private func installUpdate(_ info: SBUpdater.UpdateInfo) {
        guard let ipa = info.ipaURL else {
            // 拿不到 IPA 地址就退回浏览器
            SBUpdater.shared.openReleasePage(info.releasePage)
            return
        }
        let ok = SBUpdater.shared.installWithTrollStore(ipaURL: ipa)
        if !ok {
            // TrollStore 不在或 scheme 不可用
            statusText = "无法调起 TrollStore，已打开下载页"
            SBUpdater.shared.openReleasePage(info.releasePage)
        }
    }

    @MainActor
    private func refreshRemote() async {
        guard ready else { return }
        loadingRemote = true
        remoteError = ""
        let bases = SBStore.candidates
        var lastError = ""

        for base in bases {
            let result: Result<[SBUploader.RemoteFile], Error> = await withCheckedContinuation { cont in
                SBUploader.shared.listFiles(via: base) { cont.resume(returning: $0) }
            }
            switch result {
            case .success(let list):
                remoteFiles = list
                loadingRemote = false
                return
            case .failure(let e):
                lastError = e.localizedDescription
            }
        }
        remoteError = lastError.isEmpty ? "读取失败" : lastError
        loadingRemote = false
    }

    /// 查看：先把文件下到本地再交给 QuickLook
    ///
    /// 两个关键点：
    ///   1. downloadTask 给的临时文件在回调结束后就没了，必须在回调【内部】
    ///      完成复制；dispatch 到主线程再搬会失败（就是那个
    ///      "CFNetworkDownload_*.tmp couldn't be moved" 错误）。
    ///   2. 文件名里可能有特殊字符，落盘前要清洗。
    private func openRemote(_ f: SBUploader.RemoteFile) {
        guard let base = SBStore.candidates.first,
              let url = SBUploader.shared.fileURL(id: f.id, via: base) else {
            statusText = "无法生成下载链接"
            return
        }

        statusText = "正在下载 \(f.name)…"
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")

        URLSession.shared.downloadTask(with: req) { tmp, resp, err in
            // ⚠️ 必须在这个回调里完成复制，不能 dispatch 到主线程
            if let err {
                DispatchQueue.main.async {
                    self.statusText = "下载失败：\(err.localizedDescription)"
                }
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let tmp else {
                let hint = code == 401 ? "令牌无效" : "HTTP \(code)"
                DispatchQueue.main.async { self.statusText = "下载失败：\(hint)" }
                return
            }

            let cleanName = f.name
                .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\u{0}"))
                .joined(separator: "_")
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("view-\(UUID().uuidString)-\(cleanName)")

            let saved: URL?
            do {
                try FileManager.default.moveItem(at: tmp, to: dest)
                saved = dest
            } catch {
                // move 失败时退一步用 copy（跨卷时会这样）
                if (try? FileManager.default.copyItem(at: tmp, to: dest)) != nil {
                    saved = dest
                } else {
                    DispatchQueue.main.async {
                        self.statusText = "保存失败：\(error.localizedDescription)"
                    }
                    return
                }
            }

            guard let saved else { return }
            DispatchQueue.main.async {
                self.statusText = ""
                self.previewItem = PreviewItem(url: saved, name: f.name)
            }
        }.resume()
    }

    private func deleteRemote(_ f: SBUploader.RemoteFile) {
        // 删除前确认：会连电脑上的文件一起删，不可恢复
        pendingDelete = f
    }

    private func confirmDelete(_ f: SBUploader.RemoteFile) {
        guard let base = SBStore.candidates.first else { return }
        SBUploader.shared.delete(id: f.id, removeFile: true, via: base) { result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    remoteFiles.removeAll { $0.id == f.id }
                    statusText = "已删除 \(f.name)"
                case .failure(let e):
                    statusText = "删除失败：\(e.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 配置读写

    private func normalized(_ raw: String) -> String? {
        let t = SBStore.normalizeURL(raw)
        return t.isEmpty ? nil : t
    }

    private func reloadConfig() {
        savedLan = SBStore.lan
        savedWan = SBStore.wan
        savedToken = SBStore.token
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
    }

    private func startEditing() {
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
        focused = .lan
    }

    private func saveConfig() {
        var ok = true
        if lanInput.isEmpty { SBStore.clearLan() }
        else if !SBStore.setLan(lanInput) { ok = false }

        if wanInput.isEmpty { SBStore.clearWan() }
        else if !SBStore.setWan(wanInput) { ok = false }

        if !tokenInput.isEmpty, !SBStore.setToken(tokenInput) { ok = false }

        if ok {
            reloadConfig()
            statusText = "配置已保存"
            Task { await refreshRemote() }
        } else {
            statusText = "保存失败：地址格式不对"
        }
        lanStatus = "未检测"
        wanStatus = "未检测"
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
                    Task { await self.refreshRemote() }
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
                if case .failure(let e) = result {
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

// MARK: - 预览

struct PreviewItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
}

/// 文件预览面板
///
/// 不用 QLPreviewController 直接当 sheet：
///   1. 它在 Form 里弹 sheet 时经常退不出去（没有自己的关闭按钮）
///   2. 换成原生的 NavigationStack + 明确的关闭按钮，行为可控
///
/// 图片用 SwiftUI 直接显示，其他类型用 QuickLook 但包在 NavigationStack 里。
struct FilePreviewSheet: View {
    let item: PreviewItem
    @Environment(\.dismiss) private var dismiss

    private var isImage: Bool {
        ["jpg", "jpeg", "png", "heic", "gif", "webp"]
            .contains((item.name as NSString).pathExtension.lowercased())
    }

    var body: some View {
        NavigationStack {
            Group {
                if isImage, let ui = UIImage(contentsOfFile: item.url.path) {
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
                    Button("关闭") { dismiss() }
                        .bold()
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

/// 图片预览
///
/// 关键点：用 `GeometryReader` 拿到可用尺寸，再按比例算显示宽高。
///
/// 之前写成 ScrollView + `.frame(maxWidth: .infinity)`，
/// 在双向滚动里 maxWidth 拿不到确定值，图片会按原始像素渲染，
/// 于是大图只显示左上角一块，看起来像"被放大了"。
///
/// 放大后不靠 scaleEffect，而是直接放大 frame ——
/// 这样 ScrollView 才知道内容变大了，可以用手指滚动查看局部。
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
                    .frame(
                        minWidth: geo.size.width,
                        minHeight: geo.size.height,
                        alignment: .center
                    )
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                zoom = clamp(lastZoom * v)
                            }
                            .onEnded { _ in
                                lastZoom = zoom
                                if zoom < 1.01 { resetZoom() }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if zoom > 1 {
                                resetZoom()
                            } else {
                                zoom = 2.5
                                lastZoom = 2.5
                            }
                        }
                    }
            }
            .background(Color(.systemBackground))
        }
    }

    private func clamp(_ s: CGFloat) -> CGFloat {
        min(max(s, 0.5), 8)
    }

    /// 等比缩放到容器内，且不超过原始像素尺寸（避免小图被拉伸）
    private func fitSize(in container: CGSize) -> CGSize {
        let iw = image.size.width
        let ih = image.size.height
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

/// 把 QLPreviewController 包一层，确保它有自己的关闭能力（外层 NavigationStack 提供）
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

// MARK: - 诊断信息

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

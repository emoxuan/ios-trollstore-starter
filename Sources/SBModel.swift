import Foundation
import SwiftUI
import UIKit
import PhotosUI

/// App 的共享状态与业务逻辑
///
/// 拆成两个 Tab 后，配置页和上传页要共享「地址/令牌/已收文件」这些数据，
/// 所以集中放在这里，两个页面各自只负责渲染。
@MainActor
final class SBModel: ObservableObject {

    // MARK: - Tab

    /// 0 = 上传，1 = 配置
    @Published var selectedTab: Int = 0

    // MARK: - 配置输入（正在编辑的值）

    @Published var lanInput = ""
    @Published var wanInput = ""
    @Published var tokenInput = ""

    // MARK: - 已保存的配置（驱动界面状态）

    @Published var savedLan = ""
    @Published var savedWan = ""
    @Published var savedToken = ""

    // MARK: - 连接检测
    //
    // 检测结果会存到 UserDefaults，重启 App 后还能看到上一次的结果，
    // 不然每次打开都是「未检测」，用户得重新点一遍才知道通不通。

    @Published var lanStatus = "未检测"
    @Published var wanStatus = "未检测"
    @Published var checking = false

    /// 上次检测时间，用于提示「这不是实时结果」
    @Published var lastCheckTime: Date?

    // MARK: - 待上传

    @Published var pickedFiles: [PickedFile] = []
    @Published var uploading = false
    @Published var progress: Double = 0
    @Published var statusText = ""

    // MARK: - 已收文件

    @Published var remoteFiles: [SBUploader.RemoteFile] = []
    @Published var loadingRemote = false
    @Published var remoteError = ""

    // MARK: - 预览与删除

    @Published var previewItem: PreviewItem?
    @Published var pendingDelete: SBUploader.RemoteFile?

    // MARK: - 批量选择

    /// 是否处于批量选择模式
    @Published var selecting = false
    /// 已勾选的条目 id
    @Published var selectedIDs = Set<String>()
    /// 批量删除确认
    @Published var showBatchDeleteConfirm = false
    /// 批量删除进行中
    @Published var batchDeleting = false
    /// 批量删除进度文案
    @Published var batchProgressText = ""

    // MARK: - 更新

    @Published var checkingUpdate = false
    @Published var updateInfo: SBUpdater.UpdateInfo?
    @Published var showUpdateAlert = false
    @Published var updateAlertTitle = ""
    @Published var updateAlertMessage = ""

    /// 下载新版 IPA 的进度（0...1），-1 表示没在下载
    @Published var updateDownloadProgress: Double = -1

    /// 下载好的本地 IPA（自动安装跳错时用分享面板兜底）
    @Published var updateIPAFile: URL?

    /// 是否弹分享面板
    @Published var showShareSheet = false

    // MARK: - 诊断

    @Published var showDiagnostics = false

    var ready: Bool {
        !savedToken.isEmpty && (!savedLan.isEmpty || !savedWan.isEmpty)
    }

    /// 当前用在请求里的基础地址
    var activeBase: String { savedLan.isEmpty ? savedWan : savedLan }

    init() {
        reloadConfig()
        restoreCheckStatus()
        reloadHistory()
    }

    // MARK: - 检测结果持久化

    private static let kLanStatus = "sb_lan_status"
    private static let kWanStatus = "sb_wan_status"
    private static let kCheckTime = "sb_check_time"

    /// 把上次的检测结果读回来，避免每次启动都是「未检测」
    private func restoreCheckStatus() {
        let std = UserDefaults.standard
        if let t = std.object(forKey: Self.kCheckTime) as? Date {
            lastCheckTime = t
            lanStatus = std.string(forKey: Self.kLanStatus) ?? "未检测"
            wanStatus = std.string(forKey: Self.kWanStatus) ?? "未检测"
        }
    }

    private func persistCheckStatus() {
        let std = UserDefaults.standard
        std.set(lanStatus, forKey: Self.kLanStatus)
        std.set(wanStatus, forKey: Self.kWanStatus)
        std.set(lastCheckTime ?? Date(), forKey: Self.kCheckTime)
    }

    private func clearPersistedCheckStatus() {
        let std = UserDefaults.standard
        std.removeObject(forKey: Self.kLanStatus)
        std.removeObject(forKey: Self.kWanStatus)
        std.removeObject(forKey: Self.kCheckTime)
    }

    // MARK: - 配置读写

    func reloadConfig() {
        savedLan = SBStore.lan
        savedWan = SBStore.wan
        savedToken = SBStore.token
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
    }

    /// 点「重新编辑」：把已保存的值回填到输入框
    func startEditing() {
        lanInput = savedLan
        wanInput = savedWan
        tokenInput = savedToken
    }

    func saveConfig() {
        var ok = true

        if lanInput.isEmpty { SBStore.clearLan() }
        else if !SBStore.setLan(lanInput) { ok = false }

        if wanInput.isEmpty { SBStore.clearWan() }
        else if !SBStore.setWan(wanInput) { ok = false }

        if !tokenInput.isEmpty, !SBStore.setToken(tokenInput) { ok = false }

        if ok {
            reloadConfig()
            statusText = "配置已保存"
            // 地址可能变了，旧的检测结果不再可信，一并清掉（含持久化的）
            lanStatus = "未检测"
            wanStatus = "未检测"
            lastCheckTime = nil
            clearPersistedCheckStatus()
            Task { await refreshRemote() }
        } else {
            statusText = "保存失败：地址格式不对"
        }
    }

    func clearToken() {
        SBStore.clearToken()
        reloadConfig()
        statusText = "令牌已清除"
        lanStatus = "未检测"
        wanStatus = "未检测"
        lastCheckTime = nil
        clearPersistedCheckStatus()
    }

    /// 输入框下方的「将保存为 …」预览
    func normalizedHint(_ raw: String) -> String? {
        let t = SBStore.normalizeURL(raw)
        guard !t.isEmpty else { return nil }
        guard t != raw.trimmingCharacters(in: .whitespaces) else { return nil }
        return t
    }

    // MARK: - 连接检测

    func checkAll() {
        guard !checking else { return }
        checking = true
        lanStatus = savedLan.isEmpty ? "未配置" : "检测中…"
        wanStatus = savedWan.isEmpty ? "未配置" : "检测中…"

        let group = DispatchGroup()

        if !savedLan.isEmpty {
            group.enter()
            SBUploader.shared.ping(savedLan) { [weak self] r in
                DispatchQueue.main.async {
                    self?.lanStatus = r.ok ? "✅ 正常（\(r.host ?? "-")）" : r.message
                }
                group.leave()
            }
        }
        if !savedWan.isEmpty {
            group.enter()
            SBUploader.shared.ping(savedWan) { [weak self] r in
                DispatchQueue.main.async {
                    self?.wanStatus = r.ok ? "✅ 正常（\(r.host ?? "-")）" : r.message
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.checking = false
            self.lastCheckTime = Date()
            self.persistCheckStatus()
        }
    }

    // MARK: - 选文件

    func addFile(url: URL) {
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

    func loadPhotos(_ items: [PhotosPickerItem]) {
        for item in items {
            item.loadTransferable(type: PickedImage.self) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success(let p):
                        if let p { self.pickedFiles.append(p.file) }
                        else { self.statusText = "有一项读取失败（iCloud 可能未下载完成）" }
                    case .failure(let e):
                        self.statusText = "读取失败：\(e.localizedDescription)"
                    }
                }
            }
        }
    }

    func saveTempImage(_ image: UIImage) {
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

    func removePicked(_ f: PickedFile) {
        pickedFiles.removeAll { $0.id == f.id }
        try? FileManager.default.removeItem(at: f.url)
    }

    func clearPicked() {
        for f in pickedFiles { try? FileManager.default.removeItem(at: f.url) }
        pickedFiles.removeAll()
    }

    // MARK: - 上传

    private var uploadCancelled = false

    func startUpload() {
        guard !uploading, !pickedFiles.isEmpty else { return }
        uploadCancelled = false
        uploading = true
        progress = 0
        statusText = "准备上传…"

        let list = pickedFiles
        let total = list.reduce(Int64(0)) { $0 + $1.bytes }
        var sentBefore: Int64 = 0

        func next(_ idx: Int) {
            if self.uploadCancelled {
                DispatchQueue.main.async {
                    self.uploading = false
                    self.progress = 0
                    self.statusText = "已取消"
                }
                return
            }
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
            let isLan = (SBUploader.shared.orderedCandidates().first == SBStore.lan) && !SBStore.lan.isEmpty
            let big = f.bytes > SBUploader.chunkThreshold

            DispatchQueue.main.async {
                self.statusText = big
                    ? "分块上传 \(idx + 1)/\(list.count)：\(f.name)"
                    : "上传中 \(idx + 1)/\(list.count)：\(f.name)"
            }

            let onProgress: (Double) -> Void = { [weak self] p in
                guard let self, !self.uploadCancelled else { return }
                let overall = total > 0
                    ? (Double(sentBefore) + p * Double(f.bytes)) / Double(total)
                    : p
                DispatchQueue.main.async { self.progress = overall }
            }

            let onDone: (Result<SBUploader.UploadResult, Error>) -> Void = { [weak self] result in
                guard let self else { return }
                if self.uploadCancelled {
                    DispatchQueue.main.async {
                        self.uploading = false
                        self.progress = 0
                        self.statusText = "已取消"
                    }
                    return
                }
                // 记一笔本地上传历史，成功失败都留痕
                switch result {
                case .success(let r):
                    SBUploader.shared.addRecord(SBUploader.Record(
                        name: r.savedName,
                        bytes: r.bytes,
                        date: Date(),
                        viaLan: r.viaLan,
                        success: true,
                        note: big ? "分块" : "直传"
                    ))
                    try? FileManager.default.removeItem(at: f.url)
                    DispatchQueue.main.async {
                        self.pickedFiles.removeAll { $0.id == f.id }
                    }
                case .failure(let e):
                    SBUploader.shared.addRecord(SBUploader.Record(
                        name: f.name,
                        bytes: f.bytes,
                        date: Date(),
                        viaLan: isLan,
                        success: false,
                        note: e.localizedDescription
                    ))
                    DispatchQueue.main.async {
                        self.statusText = "\(f.name) 失败：\(e.localizedDescription)"
                    }
                    try? FileManager.default.removeItem(at: f.url)
                }
                DispatchQueue.main.async { self.reloadHistory() }

                sentBefore += f.bytes
                next(idx + 1)
            }

            // 大文件走分块（支持断点续传），小文件走一次性裸字节
            if big {
                SBUploader.shared.uploadChunked(
                    fileURL: f.url,
                    filename: f.name,
                    size: f.bytes,
                    isLan: isLan,
                    progress: onProgress,
                    completion: onDone
                )
            } else {
                SBUploader.shared.upload(
                    fileURL: f.url,
                    filename: f.name,
                    progress: onProgress,
                    completion: onDone
                )
            }
        }
        next(0)
    }

    /// 取消上传
    func cancelUpload() {
        uploadCancelled = true
        SBUploader.shared.cancelUpload()
        uploading = false
        progress = 0
        statusText = "已取消"
    }

    // MARK: - 传输历史

    @Published var history: [SBUploader.Record] = []

    func reloadHistory() {
        history = SBUploader.shared.loadRecords()
    }

    func clearHistory() {
        SBUploader.shared.clearRecords()
        history = []
    }

    var historySuccessCount: Int {
        history.filter { $0.success }.count
    }

    var historyTotalBytes: Int64 {
        history.filter { $0.success }.reduce(0) { $0 + $1.bytes }
    }

    // MARK: - 已收文件

    private static let kRemoteCache = "sb_remote_cache"
    private static let kRemoteCacheTime = "sb_remote_cache_time"

    /// 上次拉到的列表，冷启动时先显示这个再刷新
    @Published var remoteCacheTime: Date?

    private func saveRemoteCache(_ list: [SBUploader.RemoteFile]) {
        guard let d = try? JSONEncoder().encode(list) else { return }
        let std = UserDefaults.standard
        std.set(d, forKey: Self.kRemoteCache)
        std.set(Date(), forKey: Self.kRemoteCacheTime)
        remoteCacheTime = Date()
    }

    private func loadRemoteCache() {
        let std = UserDefaults.standard
        guard let d = std.data(forKey: Self.kRemoteCache),
              let list = try? JSONDecoder().decode([SBUploader.RemoteFile].self, from: d)
        else { return }
        // 缓存里的存在性标记可能过时，先都置为 unknown 视作 true，
        // 拉到新数据后会被覆盖
        remoteFiles = list
        remoteCacheTime = std.object(forKey: Self.kRemoteCacheTime) as? Date
    }

    func refreshRemote() async {
        guard ready else { return }

        // 第一次进来且没有数据时，先用缓存撑一下，避免闪空白
        if remoteFiles.isEmpty { loadRemoteCache() }

        loadingRemote = true
        remoteError = ""

        var lastError = ""
        // 用「上次可用优先」的顺序：手机走蜂窝网时不必每次都先等局域网超时
        for base in SBUploader.shared.orderedCandidates() {
            let result: Result<[SBUploader.RemoteFile], Error> = await withCheckedContinuation { cont in
                SBUploader.shared.listFiles(via: base) { cont.resume(returning: $0) }
            }
            switch result {
            case .success(let list):
                SBUploader.shared.rememberGood(base)
                remoteFiles = list
                saveRemoteCache(list)
                loadingRemote = false
                return
            case .failure(let e):
                lastError = e.localizedDescription
            }
        }
        remoteError = lastError.isEmpty ? "读取失败" : lastError
        loadingRemote = false
    }

    /// 查看文件
    ///
    /// 视频不下载，直接把带令牌的直链交给播放器边下边播——
    /// 服务端支持 Range（实测 206 + Accept-Ranges），
    /// 893 MB 的视频也能拖进度条，不用先等整个文件下完。
    /// 其他类型仍先下载到本地再打开。
    func openRemote(_ f: SBUploader.RemoteFile) {
        // 先用可用地址，不要硬用局域网。
        // 手机走蜂窝网时局域网不通，之前会直接「无法生成下载链接」。
        SBUploader.shared.resolveBase { [weak self] resolved in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let base = resolved,
                      let url = SBUploader.shared.fileURL(id: f.id, via: base) else {
                    self.statusText = "无法连接服务器"
                    return
                }
                self.beginOpen(f, url: url)
            }
        }
    }

    private func beginOpen(_ f: SBUploader.RemoteFile, url: URL) {
        let ext = (f.name as NSString).pathExtension.lowercased()
        let isVideo = ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext)

        if isVideo {
            // 直链里已经带 token，播放器不需要额外下载
            statusText = ""
            previewItem = PreviewItem(url: url, remoteURL: url, name: f.name)
            return
        }

        statusText = "正在下载 \(f.name)…"
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue(SBStore.token, forHTTPHeaderField: "X-Token")

        URLSession.shared.downloadTask(with: req) { [weak self] tmp, resp, err in
            // downloadTask 的临时文件在回调结束后就被系统清理，
            // 必须在回调内部完成复制
            if let err {
                DispatchQueue.main.async {
                    self?.statusText = "下载失败：\(err.localizedDescription)"
                }
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let tmp else {
                let hint = code == 401 ? "令牌无效" : "HTTP \(code)"
                DispatchQueue.main.async { self?.statusText = "下载失败：\(hint)" }
                return
            }

            let cleanName = f.name
                .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\u{0}"))
                .joined(separator: "_")
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("view-\(UUID().uuidString)-\(cleanName)")

            do {
                try FileManager.default.moveItem(at: tmp, to: dest)
            } catch {
                guard (try? FileManager.default.copyItem(at: tmp, to: dest)) != nil else {
                    DispatchQueue.main.async {
                        self?.statusText = "保存失败：\(error.localizedDescription)"
                    }
                    return
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.statusText = ""
                self.previewItem = PreviewItem(url: dest, name: f.name)
            }
        }.resume()
    }

    func askDelete(_ f: SBUploader.RemoteFile) {
        pendingDelete = f
    }

    func confirmDelete(_ f: SBUploader.RemoteFile) {
        // 先在可用地址里挑一个，而不是硬用局域网
        SBUploader.shared.resolveBase { [weak self] base in
            guard let self else { return }
            guard let base else {
                DispatchQueue.main.async { self.statusText = "删除失败：没有可用的服务器地址" }
                return
            }
            SBUploader.shared.delete(id: f.id, removeFile: true, via: base) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success:
                        self.remoteFiles.removeAll { $0.id == f.id }
                        self.selectedIDs.remove(f.id)
                        self.statusText = "已删除 \(f.name)"
                    case .failure(let e):
                        self.statusText = "删除失败：\(e.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - 批量选择与删除

    var selectedFiles: [SBUploader.RemoteFile] {
        remoteFiles.filter { selectedIDs.contains($0.id) }
    }

    var selectedBytes: Int64 {
        selectedFiles.reduce(0) { $0 + $1.size }
    }

    /// 进/出批量选择模式
    func toggleSelecting() {
        selecting.toggle()
        if !selecting { selectedIDs.removeAll() }
    }

    func toggleSelect(_ f: SBUploader.RemoteFile) {
        if selectedIDs.contains(f.id) {
            selectedIDs.remove(f.id)
        } else {
            selectedIDs.insert(f.id)
        }
    }

    func selectAll(_ files: [SBUploader.RemoteFile]) {
        // 全选只勾「磁盘上还在」的，已移走的删了也没意义
        let ids = files.filter { $0.exists }.map { $0.id }
        if selectedIDs.count == ids.count {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(ids)
        }
    }

    /// 是否已经全选（用于切换「全选 / 取消全选」文案）
    var allSelectableSelected: Bool {
        let ids = remoteFiles.filter { $0.exists }.map { $0.id }
        return !ids.isEmpty && selectedIDs.count == ids.count
    }

    /// 批量删除
    ///
    /// 服务端只有单个删除接口，这里串行发起，避免同时开太多连接把
    /// ThreadingHTTPServer 拖垮；每个结果独立统计，失败的不影响其余的。
    func performBatchDelete() {
        guard !batchDeleting else { return }
        let targets = selectedFiles
        guard !targets.isEmpty else { return }

        // 批量删除也要先选出可用地址，否则手机用蜂窝网时整批全失败
        SBUploader.shared.resolveBase { [weak self] resolved in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let base = resolved else {
                    self.batchDeleting = false
                    self.statusText = "删除失败：没有可用的服务器地址"
                    return
                }
                self.runBatchDelete(targets: targets, base: base)
            }
        }
    }

    private func runBatchDelete(targets: [SBUploader.RemoteFile], base: String) {
        batchDeleting = true
        var okCount = 0
        var failNames: [String] = []
        var index = 0

        func next() {
            guard index < targets.count else {
                DispatchQueue.main.async {
                    self.batchDeleting = false
                    self.batchProgressText = ""
                    self.selectedIDs.removeAll()
                    self.selecting = false
                    if failNames.isEmpty {
                        self.statusText = "已删除 \(okCount) 个文件"
                    } else {
                        self.statusText = "删除 \(okCount) 个成功，\(failNames.count) 个失败："
                            + failNames.prefix(3).joined(separator: "、")
                    }
                }
                return
            }

            let f = targets[index]
            index += 1
            DispatchQueue.main.async {
                self.batchProgressText = "正在删除 \(index)/\(targets.count)：\(f.name)"
            }

            SBUploader.shared.delete(id: f.id, removeFile: true, via: base) { result in
                switch result {
                case .success:
                    okCount += 1
                    DispatchQueue.main.async {
                        self.remoteFiles.removeAll { $0.id == f.id }
                    }
                case .failure:
                    failNames.append(f.name)
                }
                next()
            }
        }

        next()
    }

    // MARK: - 更新

    /// 检查 + 有新版直接装，一个按钮完成
    ///
    /// 之前拆成两个按钮（先查、再点安装），多一次点击没意义。
    /// 现在查完有新版就直接调起 TrollStore；已是最新就给个提示。
    func checkAndInstall() {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        updateInfo = nil
        updateDownloadProgress = -1

        SBUpdater.shared.check { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }

                switch result {
                case .success(let info):
                    self.updateInfo = info
                    if info.isNewer {
                        self.downloadAndPrepare(info)
                    } else {
                        self.checkingUpdate = false
                        self.statusText = "已是最新版本 \(SBUpdater.currentVersion)"
                    }
                case .failure(let e):
                    self.checkingUpdate = false
                    self.updateAlertTitle = "检查更新失败"
                    self.updateAlertMessage = e.localizedDescription
                    self.showUpdateAlert = true
                }
            }
        }
    }

    // MARK: - 更新：下载 → 自动安装（失败可手动分享）

    /// 下载新版 IPA，然后**优先走 apple-magnifier 自动安装**
    ///
    /// `apple-magnifier://install` 能一键跳 TrollStore，体验最好。
    /// 但它依赖 TrollStore 抢到系统放大器的 scheme 注册 ——
    /// 设备重启 / 图标缓存重建后注册可能失效，就跳进放大器了。
    /// （官方 README：图标缓存重载后所有 TrollStore App 会退回 User 状态，
    ///   唯一解法是装 Persistence Helper。）
    ///
    /// 所以流程是：
    ///   1. 下载到 Documents
    ///   2. 试 apple-magnifier 自动安装（用户想要的一键体验）
    ///   3. 同时把本地文件留着，界面上给一个「打不开？改用分享面板」按钮
    ///      —— 跳错了随时能补救，不用重新下载
    private func downloadAndPrepare(_ info: SBUpdater.UpdateInfo) {
        guard let ipa = info.ipaURL else {
            checkingUpdate = false
            updateAlertTitle = "没有下载地址"
            updateAlertMessage = "这个版本没有 .ipa 附件，无法自动安装。\n\n请到 Release 页面手动下载。"
            showUpdateAlert = true
            return
        }

        updateDownloadProgress = 0
        statusText = "正在下载 \(info.latestVersion)…"

        SBUpdater.shared.downloadIPA(from: ipa) { [weak self] p in
            guard let self else { return }
            self.updateDownloadProgress = p
        } completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingUpdate = false
                self.updateDownloadProgress = -1

                switch result {
                case .success(let file):
                    // 先把本地文件存好，分享面板兜底要用
                    self.updateIPAFile = file

                    // 再试自动安装
                    if SBUpdater.shared.installWithTrollStore(ipaURL: ipa) {
                        self.statusText = "已调起 TrollStore，若无反应请用分享面板"
                    } else {
                        // canOpenURL 返回 false：本机没有 App 能处理这个 scheme
                        self.statusText = "无法自动安装，请用分享面板"
                        self.updateAlertTitle = "无法自动安装"
                        self.updateAlertMessage = "本机没有 App 响应 apple-magnifier 链接。\n\n已下载好 IPA，请用「分享面板安装」按钮，选 TrollStore。"
                        self.showUpdateAlert = true
                        self.showShareSheet = true
                    }

                case .failure(let e):
                    // 不要自动打开网页 —— 实测用户第一次下载失败只是因为
                    // 网络抖动，重试一次就成了。直接跳网页反而打断流程。
                    // 现在失败只给提示，界面上「重试下载」按钮可再点。
                    self.updateAlertTitle = "下载失败"
                    self.updateAlertMessage = e.localizedDescription
                        + "\n\n已自动重试 3 次仍失败。可以再点一次「检查更新并安装」重试，"
                        + "或去 Release 页面手动下载。"
                    self.showUpdateAlert = true
                }
            }
        }
    }

    /// 用系统分享面板安装（用户点「改用分享面板」时调用）
    ///
    /// 这条路**不经过 URL scheme**，走的是 TrollStore 注册的
    /// `com.apple.itunes.ipa` 文档类型，注册状态再乱也能用。
    func installViaShareSheet() {
        guard updateIPAFile != nil else {
            statusText = "还没有下载好的安装包，请先点「检查更新并安装」"
            return
        }
        showShareSheet = true
    }

    // MARK: - 自测：验证「下载 + 自动跳转」这条链路

    /// 强制走一遍更新流程，用于验证自动跳转是否正常
    ///
    /// 为什么需要这个：已经是新版时，正常「检查更新」只会提示「已是最新」，
    /// 根本不会触发下载和跳转 —— 想验证 `apple-magnifier` 到底跳谁都没机会。
    ///
    /// 这个入口**不管版本是否最新**，直接下载当前 release 的 IPA 并尝试
    /// 自动跳转 TrollStore。等于把更新流程当测试用例跑一遍。
    ///
    /// 结果会写进 statusText，界面上直接能看到走到哪一步：
    ///   「自测：下载中…」→「自测：已调起 TrollStore」/「自测：跳转失败」
    func runUpdateSelfTest() {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        updateInfo = nil
        updateDownloadProgress = -1
        statusText = "自测：正在查询最新 release…"

        SBUpdater.shared.check { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }

                switch result {
                case .failure(let e):
                    self.checkingUpdate = false
                    self.updateAlertTitle = "自测失败：查询阶段"
                    self.updateAlertMessage = e.localizedDescription
                    self.showUpdateAlert = true

                case .success(let info):
                    self.updateInfo = info
                    guard let ipa = info.ipaURL else {
                        self.checkingUpdate = false
                        self.updateAlertTitle = "自测失败：没有 IPA 地址"
                        self.updateAlertMessage = "最新 release 里找不到 .ipa 附件。"
                        self.showUpdateAlert = true
                        return
                    }

                    self.statusText = "自测：正在下载 \(info.latestVersion)…"
                    self.updateDownloadProgress = 0

                    SBUpdater.shared.downloadIPA(from: ipa) { [weak self] p in
                        guard let self else { return }
                        self.updateDownloadProgress = p
                    } completion: { [weak self] r in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.checkingUpdate = false
                            self.updateDownloadProgress = -1

                            switch r {
                            case .success(let file):
                                self.updateIPAFile = file
                                let ok = SBUpdater.shared.installWithTrollStore(ipaURL: ipa)
                                self.statusText = ok
                                    ? "自测：已调起 apple-magnifier 链接"
                                    : "自测：本机没有 App 响应 apple-magnifier"
                                self.updateAlertTitle = ok
                                    ? "自测：已发出跳转请求"
                                    : "自测：跳转请求发不出去"
                                self.updateAlertMessage = ok
                                    ? """
                                      已调用 apple-magnifier://install。

                                      · 跳到 TrollStore → scheme 归属正常，自动更新可用
                                      · 跳到「放大器」→ scheme 被系统抢走了，需要用分享面板
                                      · 没任何反应 → TrollStore 的 URL Scheme 开关没开

                                      IPA 已下载到 App 的 Documents，也可以用下方按钮走分享面板。
                                      """
                                    : """
                                      系统认为没有 App 能处理 apple-magnifier 链接。
                                      通常是 TrollStore 的 URL Scheme 开关没开，
                                      或者 TrollStore 的注册彻底失效了。
                                      """
                                self.showUpdateAlert = true

                            case .failure(let e):
                                self.updateAlertTitle = "自测失败：下载阶段"
                                self.updateAlertMessage = e.localizedDescription
                                self.showUpdateAlert = true
                            }
                        }
                    }
                }
            }
        }
    }

    /// 打开 GitHub 仓库的 Releases 页面
    func openRepository() {
        if let url = URL(string: "https://github.com/\(SBUpdater.repo)/releases") {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - 诊断

    func diagnosticText() -> String {
        SBUploader.shared.diagnosticText()
    }
}

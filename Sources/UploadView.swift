import SwiftUI
import UIKit
import PhotosUI

/// 上传页
///
/// 只负责"把文件传上去"和"看电脑上已收到的文件"。
/// 服务器配置在另一个 Tab，这里只显示当前有没有配好。
struct UploadView: View {
    @EnvironmentObject var m: SBModel

    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFilePicker = false
    @State private var showCamera = false
    @State private var hasLoadedOnce = false
    @State private var showClearHistory = false

    var body: some View {
        NavigationStack {
            Form {
                if !m.ready {
                    notReadySection
                } else {
                    pickSection
                    if !m.pickedFiles.isEmpty { pendingSection }
                    if m.uploading || !m.statusText.isEmpty { uploadStatusSection }
                    remoteSection
                    historySection
                }
            }
            .navigationTitle("上传")
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                m.loadPhotos(items)
                photoItems = []
            }
            // 进页面就自动拉一次列表
            .task {
                guard !hasLoadedOnce, m.ready else { return }
                hasLoadedOnce = true
                await m.refreshRemote()
            }
            .sheet(isPresented: $showFilePicker) {
                DocumentPicker { urls in
                    for u in urls { m.addFile(url: u) }
                }
            }
            .sheet(isPresented: $showCamera) {
                CameraPicker { img in m.saveTempImage(img) }
            }
            .safeAreaInset(edge: .bottom) {
                if m.selecting {
                    batchBar
                }
            }
            .alert("确认批量删除？", isPresented: $m.showBatchDeleteConfirm) {
                Button("删除 \(m.selectedIDs.count) 个", role: .destructive) {
                    m.performBatchDelete()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这些文件会从电脑上一并删除，共 \(byteText(m.selectedBytes))，无法恢复。")
            }
            .alert("清空传输历史？", isPresented: $showClearHistory) {
                Button("清空", role: .destructive) { m.clearHistory() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只清空本机记录，电脑上的文件不受影响。")
            }
        }
    }

    // MARK: - 批量操作条

    private var batchBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button {
                    m.selectAll(m.remoteFiles)
                } label: {
                    Text(m.allSelectableSelected ? "取消全选" : "全选")
                }
                .buttonStyle(.borderless)

                Spacer()

                Text("已选 \(m.selectedIDs.count) 个 · \(byteText(m.selectedBytes))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Spacer()

                Button(role: .destructive) {
                    m.showBatchDeleteConfirm = true
                } label: {
                    Text(m.batchDeleting ? "删除中…" : "删除")
                        .bold()
                }
                .buttonStyle(.borderless)
                .disabled(m.selectedIDs.isEmpty || m.batchDeleting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    // MARK: - 未配置

    private var notReadySection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "gearshape.badge.arrow.trianglehead.2.clockwise.rotate.90")
                    .font(.system(size: 44))
                    .foregroundStyle(.orange)
                Text("还没配置服务器")
                    .font(.headline)
                Text("先去「配置」页填局域网地址和令牌")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)

            Button {
                m.selectedTab = 1
            } label: {
                HStack {
                    Spacer()
                    Text("去配置").bold()
                    Spacer()
                }
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: - 选择

    private var pickSection: some View {
        Section {
            Button { showFilePicker = true } label: {
                Label("从「文件」选择", systemImage: "folder")
            }
            PhotosPicker(selection: $photoItems, maxSelectionCount: 10,
                         matching: .any(of: [.images, .videos])) {
                Label("从「照片」选择", systemImage: "photo.on.rectangle")
            }
            Button { showCamera = true } label: {
                Label("拍照", systemImage: "camera")
            }
            .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))

            if !m.pickedFiles.isEmpty && !m.uploading {
                Button {
                    m.startUpload()
                } label: {
                    HStack {
                        Spacer()
                        Text("上传 \(m.pickedFiles.count) 个（\(byteText(m.pickedFiles.reduce(0) { $0 + $1.bytes }))）")
                            .bold()
                        Spacer()
                    }
                }
                .buttonStyle(.borderless)
            }
        } header: {
            Text("选择要传的内容")
        }
    }

    private var pendingSection: some View {
        Section {
            ForEach(m.pickedFiles) { f in
                HStack {
                    Image(systemName: iconFor(f.name))
                        .foregroundStyle(.blue)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.name).font(.subheadline).lineLimit(1)
                        Text(byteText(f.bytes)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !m.uploading {
                        Button {
                            m.removePicked(f)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !m.uploading {
                Button(role: .destructive) {
                    m.clearPicked()
                } label: {
                    Label("清空", systemImage: "trash")
                }
            }
        } header: {
            Text("待上传")
        }
    }

    private var uploadStatusSection: some View {
        Section("进度") {
            if m.uploading {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: m.progress) {
                        Text(m.statusText).font(.footnote)
                    }
                    Button(role: .destructive) {
                        m.cancelUpload()
                    } label: {
                        Label("取消上传", systemImage: "xmark.circle")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                }
            } else if !m.batchProgressText.isEmpty {
                Text(m.batchProgressText).font(.footnote)
            } else {
                Text(m.statusText).font(.footnote)
            }
        }
    }

    // MARK: - 已收文件

    private var remoteSection: some View {
        Section {
            // 选择和刷新放在这一节的顶部，紧挨着文件列表
            if !m.remoteFiles.isEmpty {
                HStack(spacing: 16) {
                    if !m.loadingRemote {
                        Button {
                            Task { await m.refreshRemote() }
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                                .font(.footnote)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("读取中…").font(.footnote).foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        m.toggleSelecting()
                    } label: {
                        Label(m.selecting ? "完成" : "选择",
                              systemImage: m.selecting ? "checkmark.circle" : "checklist")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    if m.selecting {
                        Button {
                            m.selectAll(m.remoteFiles)
                        } label: {
                            Text(m.allSelectableSelected ? "取消全选" : "全选")
                                .font(.footnote)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 2)
            }

            if m.loadingRemote && m.remoteFiles.isEmpty {
                HStack { ProgressView(); Text("读取中…").font(.footnote) }
            } else if !m.remoteError.isEmpty {
                Text(m.remoteError).font(.footnote).foregroundStyle(.red)
            } else if m.remoteFiles.isEmpty {
                Text("电脑上还没有收到的文件").font(.footnote).foregroundStyle(.secondary)
            } else if m.selecting {
                // 批量模式：整行可点，右侧显示勾选状态
                ForEach(m.remoteFiles) { f in
                    Button {
                        if f.exists { m.toggleSelect(f) }
                    } label: {
                        HStack {
                            Image(systemName: m.selectedIDs.contains(f.id)
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(m.selectedIDs.contains(f.id)
                                                 ? Color.blue
                                                 : (f.exists ? Color.secondary : Color.gray))
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.name).font(.subheadline).lineLimit(1)
                                Text("\(byteText(f.size)) · \(f.time)"
                                     + (f.exists ? "" : " · 已移走"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(f.exists ? Color.primary : Color.secondary)
                }
            } else {
                ForEach(m.remoteFiles) { f in
                    HStack {
                        Image(systemName: iconFor(f.name))
                            .foregroundStyle(f.exists ? Color.blue : Color.gray)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).font(.subheadline).lineLimit(1)
                            Text("\(byteText(f.size)) · \(f.time)"
                                 + (f.exists ? "" : " · 已移走"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if f.exists {
                            Button { m.openRemote(f) } label: {
                                Image(systemName: "eye")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button(role: .destructive) { m.askDelete(f) } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text("电脑上的文件（\(m.remoteFiles.count)）")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.selecting
                     ? "勾选要删除的文件，底部操作条可批量删除。"
                     : "点眼睛预览或下载；点垃圾桶会连电脑上的文件一起删除。")
                if let t = m.remoteCacheTime {
                    Text("上次刷新：\(timeText(t))")
                }
            }
        }
    }

    // MARK: - 传输历史

    private var historySection: some View {
        Section {
            if m.history.isEmpty {
                Text("还没有传过东西").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(m.history.prefix(20)) { r in
                    HStack(spacing: 10) {
                        Image(systemName: r.success
                              ? "arrow.up.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(r.success ? Color.green : Color.red)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).font(.subheadline).lineLimit(1)
                            Text("\(byteText(r.bytes)) · \(timeText(r.date))"
                                 + " · \(r.viaLan ? "局域网" : "公网")"
                                 + (r.note.isEmpty ? "" : " · \(r.note)"))
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                }
                if m.history.count > 20 {
                    Text("只显示最近 20 条，共 \(m.history.count) 条")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    showClearHistory = true
                } label: {
                    Label("清空历史", systemImage: "trash")
                }
            }
        } header: {
            Text("传输历史（成功 \(m.historySuccessCount) · \(byteText(m.historyTotalBytes))）")
        } footer: {
            Text("记录只存在本机，卸载 App 会一起清掉。")
        }
    }
}

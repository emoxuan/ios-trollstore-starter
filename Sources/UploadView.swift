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
                }
            }
            .navigationTitle("上传")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await m.refreshRemote() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(m.loadingRemote || !m.ready)
                }
            }
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                m.loadPhotos(items)
                photoItems = []
            }
            // 进页面就自动拉一次列表
            //
            // 拆 Tab 时漏了这个，导致每次启动都要手动点刷新才看得到文件。
            // 只在第一次出现时拉，切 Tab 回来不重复请求。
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
                ProgressView(value: m.progress) {
                    Text(m.statusText).font(.footnote)
                }
            } else {
                Text(m.statusText).font(.footnote)
            }
        }
    }

    // MARK: - 已收文件

    private var remoteSection: some View {
        Section {
            if m.loadingRemote {
                HStack { ProgressView(); Text("读取中…").font(.footnote) }
            } else if !m.remoteError.isEmpty {
                Text(m.remoteError).font(.footnote).foregroundStyle(.red)
            } else if m.remoteFiles.isEmpty {
                Text("电脑上还没有收到的文件").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(m.remoteFiles) { f in
                    HStack {
                        Image(systemName: iconFor(f.name))
                            .foregroundStyle(f.exists ? .blue : .gray)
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
                Text("点眼睛预览或下载；点垃圾桶会连电脑上的文件一起删除。")
                if let t = m.remoteCacheTime {
                    Text("上次刷新：\(timeText(t))")
                }
            }
        }
    }
}

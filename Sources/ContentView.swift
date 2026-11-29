import SwiftUI
import PhotosUI

/// App 入口：底部两个 Tab
///
/// 上传  ←→  配置
/// 后续要加功能（例如"浏览"、"设置"）直接往 TabView 里加即可。
struct ContentView: View {
    @StateObject private var model = SBModel()

    var body: some View {
        TabView(selection: $model.selectedTab) {
            UploadView()
                .tabItem {
                    Label("上传", systemImage: "arrow.up.circle")
                }
                .tag(0)

            SettingsView()
                .tabItem {
                    Label("配置", systemImage: "gearshape")
                }
                .tag(1)
        }
        .environmentObject(model)
        .sheet(isPresented: $model.showDiagnostics) {
            DiagnosticsView(text: model.diagnosticText())
        }
        // 视频用 fullScreenCover：sheet 的卡片式呈现会让
        // AVPlayerViewController 的视频图层合成异常，表现为有声无画。
        .fullScreenCover(item: Binding(
            get: { model.previewItem?.remoteURL != nil ? model.previewItem : nil },
            set: { if $0 == nil { model.previewItem = nil } }
        )) { item in
            VideoPlayerScreen(item: item)
        }
        .sheet(item: Binding(
            get: { model.previewItem?.remoteURL == nil ? model.previewItem : nil },
            set: { if $0 == nil { model.previewItem = nil } }
        )) { item in
            FilePreviewSheet(item: item)
        }
        .alert("确认删除？", isPresented: Binding(
            get: { model.pendingDelete != nil },
            set: { if !$0 { model.pendingDelete = nil } }
        ), presenting: model.pendingDelete) { item in
            Button("删除", role: .destructive) {
                model.confirmDelete(item)
                model.pendingDelete = nil
            }
            Button("取消", role: .cancel) { model.pendingDelete = nil }
        } message: { item in
            Text("「\(item.name)」会从电脑上一并删除，无法恢复。")
        }
        .alert(model.updateAlertTitle, isPresented: $model.showUpdateAlert) {
            // 现在这个弹窗只用于「检查更新失败」，成功时会直接跳 TrollStore
            Button("好", role: .cancel) {}
        } message: {
            Text(model.updateAlertMessage)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}

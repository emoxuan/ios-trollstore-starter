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
            set: { newItem in
                if newItem == nil {
                    if let prev = model.previewItem, prev.remoteURL == nil,
                       prev.url.lastPathComponent.hasPrefix("view-") {
                        try? FileManager.default.removeItem(at: prev.url)
                    }
                    model.previewItem = nil
                }
            }
        )) { item in
            FilePreviewSheet(item: item)
        }
        // 合并成一个 alert
        //
        // **不要在同一视图上并排挂两个 .alert。**
        // SwiftUI 只保证一个生效，后挂的会顶掉先挂的 ——
        // 原来这里同时有「确认删除」和「检查更新结果」两个 alert，
        // 结果是更新失败时弹出的其实是删除确认（或者什么都不弹）。
        //
        // 这两个动作永远不会同时发生（要删文件时不会同时弹更新结果），
        // 所以合并安全：用 pendingDelete 是否存在决定显示哪一套按钮。
        .alert(alertTitle, isPresented: alertPresented) {
            if let pending = model.pendingDelete {
                Button("删除", role: .destructive) {
                    model.confirmDelete(pending)
                    model.pendingDelete = nil
                }
                Button("取消", role: .cancel) { model.pendingDelete = nil }
            } else {
                Button("好", role: .cancel) { model.showUpdateAlert = false }
            }
        } message: {
            Text(alertMessage)
        }
    }

    // MARK: - 统一 alert 的数据源

    /// 当前该显示哪个 alert 的标题
    private var alertTitle: String {
        if model.pendingDelete != nil { return "确认删除？" }
        return model.updateAlertTitle
    }

    private var alertMessage: String {
        if let pending = model.pendingDelete {
            return "「\(pending.name)」会从电脑上一并删除，无法恢复。"
        }
        return model.updateAlertMessage
    }

    /// 合并后的显示开关：任一来源有内容就弹
    private var alertPresented: Binding<Bool> {
        Binding(
            get: { model.pendingDelete != nil || model.showUpdateAlert },
            set: { on in
                if !on {
                    model.pendingDelete = nil
                    model.showUpdateAlert = false
                }
            }
        )
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}

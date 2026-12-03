import SwiftUI
import UIKit

/// 配置页
///
/// 服务器信息、连接检测、版本与更新都在这里。
/// 设置一次即可，日常使用只需「上传」页。
struct SettingsView: View {
    @EnvironmentObject var m: SBModel

    @FocusState private var focused: Field?
    enum Field: Hashable { case lan, wan, token }

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                if m.ready { connectionSection }
                aboutSection
            }
            .navigationTitle("配置")
            .scrollDismissesKeyboard(.interactively)
            // 下载完新版 IPA 后弹系统分享面板，用户选 TrollStore 安装
            //
            // 为什么不用 apple-magnifier:// 直接装：
            // 那个 scheme 是系统「放大器」的，TrollStore 只是抢注册。
            // 设备重启 / 重建图标缓存后注册可能失效，就跳进放大器了。
            // 分享面板走 CFBundleDocumentTypes，不依赖 scheme 归属，稳得多。
            .sheet(isPresented: $m.showShareSheet) {
                if let file = m.updateIPAFile {
                    ShareSheet(url: file)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { focused = nil }
                }
                // 右上角圆形小菜单：比裸三横线更贴合 iOS 风格，
                // 也方便后续往里面加条目
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            m.showDiagnostics = true
                        } label: {
                            Label("抓包日志", systemImage: "waveform.path.ecg")
                        }
                        Button {
                            UIPasteboard.general.string = m.diagnosticText()
                        } label: {
                            Label("复制诊断摘要", systemImage: "doc.on.doc")
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color(.secondarySystemFill))
                                .frame(width: 30, height: 30)
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 服务器

    private var serverSection: some View {
        Section {
            field("局域网地址", text: $m.lanInput,
                  placeholder: "192.168.1.100:8737", which: .lan)

            field("公网地址（可选）", text: $m.wanInput,
                  placeholder: "https://你的域名", which: .wan)

            field("访问令牌", text: $m.tokenInput,
                  placeholder: "在电脑端 ShareBridge 界面复制", which: .token)

            Button {
                focused = nil
                m.saveConfig()
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    Text("保存配置")
                }
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())

            let hasAddr = !m.lanInput.isEmpty || !m.wanInput.isEmpty
            let hasToken = !m.tokenInput.isEmpty
            if !(hasAddr && hasToken) {
                Text(hasAddr ? "还差令牌" : (hasToken ? "还差服务器地址" : "请填写服务器地址和令牌"))
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if m.ready {
                Button("重新编辑配置") {
                    m.startEditing()
                    focused = .lan
                }
                Button("清除令牌", role: .destructive) {
                    m.clearToken()
                }
            }
        } header: {
            Text("服务器")
        } footer: {
            Text("地址和令牌只存在本机，不打包进安装包。\n协议头可写可不写：局域网自动补 http://，公网域名自动补 https://。")
        }
    }

    private func field(_ title: String, text: Binding<String>,
                       placeholder: String, which: Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focused, equals: which)
                .submitLabel(.done)
                .onSubmit { focused = nil }

            if let hint = m.normalizedHint(text.wrappedValue) {
                Text("将保存为 \(hint)")
                    .font(.caption2)
                    .foregroundStyle(.blue)
            }
        }
    }

    // MARK: - 连接检测

    private var connectionSection: some View {
        Section {
            Button { m.checkAll() } label: {
                HStack {
                    Image(systemName: m.checking ? "hourglass" : "wifi")
                    Text(m.checking ? "检测中…" : "检测连接")
                }
            }
            .disabled(m.checking)

            LabeledContent("局域网", value: m.lanStatus)
            if !m.savedWan.isEmpty {
                LabeledContent("公网", value: m.wanStatus)
            }

            if let t = m.lastCheckTime {
                Text("上次检测：\(timeText(t))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("连接检测")
        } footer: {
            Text("首次点这个按钮时系统会询问本地网络权限，请选「允许」。分享扩展自己没有权限弹窗。\n检测结果会记下来，重启 App 后仍可看到，但仅供参考——网络状态随时会变。")
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        Section {
            LabeledContent("当前版本", value: SBUpdater.currentVersion)

            // 一个按钮搞定：检查 → 有新版直接装
            //
            // 之前拆成「检查更新」和「用 TrollStore 安装」两个按钮，
            // 第一步只是查版本，用户还得再点一次，多此一举。
            Button {
                m.checkAndInstall()
            } label: {
                HStack {
                    Image(systemName: m.checkingUpdate
                          ? "hourglass" : "arrow.down.circle")
                    Text(m.checkingUpdate ? "检查中…" : "检查更新并安装")
                }
            }
            .disabled(m.checkingUpdate)

            // 自测：强制走一遍更新流程，不管当前是不是最新版
            //
            // 已经是新版时，「检查更新并安装」只会提示「已是最新」，
            // 走不到下载和跳转 —— 想验证 apple-magnifier 到底跳谁都难。
            // 这个按钮无视版本，直接下载当前 release 的 IPA 并尝试跳转。
            Button {
                m.runUpdateSelfTest()
            } label: {
                HStack {
                    Image(systemName: "testtube.2")
                    Text("自测更新流程（含跳转）")
                }
            }
            .disabled(m.checkingUpdate)
            .foregroundStyle(.blue)

            // 下载进度
            if m.updateDownloadProgress >= 0 {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: m.updateDownloadProgress)
                    Text("下载中 \(Int(m.updateDownloadProgress * 100))%")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            // 自动安装失败 / 跳错 App 时的兜底入口
            //
            // apple-magnifier 是系统放大器的 scheme，TrollStore 只是抢注册，
            // 重启或重建图标缓存后可能失效。这个按钮走分享面板，
            // 不依赖 scheme，随时能补救。
            if m.updateIPAFile != nil, !m.checkingUpdate {
                Button {
                    m.installViaShareSheet()
                } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.up")
                        Text("改用分享面板安装")
                    }
                }
                .foregroundStyle(.blue)
            }

            // 查完的结果就地显示，不再弹窗
            if let info = m.updateInfo {
                if info.isNewer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("有新版本 \(info.latestVersion)")
                            .font(.footnote).bold().foregroundStyle(.blue)
                        if !info.notes.isEmpty {
                            Text(info.notes)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(6)
                        }
                    }
                } else {
                    Text("已是最新版本")
                        .font(.footnote).foregroundStyle(.green)
                }
            }

            // 想自己看 Release 页、下载旧版时用
            Button {
                m.openRepository()
            } label: {
                HStack {
                    Image("GitHubMark")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                    Text("在 GitHub 上查看")
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

        } header: {
            Text("关于")
        } footer: {
            Text("「检查更新并安装」会下载 IPA 并自动调起 TrollStore 覆盖安装。\n\n若跳进了「放大器」或没反应，说明 TrollStore 的 URL Scheme 注册失效了（重启设备 / 重建图标缓存后常见）—— 点「改用分享面板安装」，选 TrollStore 即可，不用重新下载。\n\n彻底解决：TrollStore 设置里点 Install Persistence Helper，装到「提示」这类系统 App 上，重启后能一键恢复注册。")
        }
    }
}

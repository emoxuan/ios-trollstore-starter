# ShareBridge iOS 端

把文件从 iPhone 传到运行 ShareBridge 的 Windows 电脑。

**设计原则：安装包里不含任何凭据。** 服务器地址和令牌由你在 App 里首次填写，只存在本机。

---

## 一、这个 App 做什么

| 入口 | 说明 |
| --- | --- |
| **分享扩展** | 在「照片」「文件」等任意 App 里点分享 → 选「传到ShareBridge」 |
| **主 App 内选择** | 从「文件」多选、从「照片」多选、拍照 |

上传成功后文件落在电脑的 `D:\Downloads`（由电脑端配置决定）。

**地址策略**：先试局域网（快），失败自动回落公网（慢但可用）。

---

## 二、首次使用（三步）

### 第 1 步：填服务器信息

打开 App，在「第 1 步」区域填三样：

| 字段 | 填什么 | 从哪来 |
| --- | --- | --- |
| 局域网地址 | 电脑 IP + 端口 | 电脑端 ShareBridge 界面「同一网络」那行 |
| 公网地址（可选） | 你的隧道域名 | 电脑端配置里的 domain |
| 访问令牌 | 一串随机字符 | 电脑端界面点「复制令牌」 |

局域网地址**不用写 `http://`**，填 `192.168.x.x:8737` 这种形式即可，保存时会自动补全。

填完点 **保存配置**。

### 第 2 步：检测连接

点 **检测连接**。

**首次会弹出系统权限窗**：

> “ShareBridge”想查找并连接本地网络中的设备

**必须点「允许」。**

> **为什么必须在这里点**：分享扩展自己没有权限弹窗能力（iOS 限制），它只能继承主 App 的授权状态。跳过这一步，扩展里连局域网会静默失败。

看到两个绿勾就可以用了：

```
局域网  ✅ 正常（你的电脑名）
公网    ✅ 正常（你的电脑名）
```

### 第 3 步：选内容上传

**方式 A：主 App 内**
点「从文件选择」/「从照片选择」/「拍照」→ 选中后点右上角 **上传**。

**方式 B：任意 App 分享**
照片 App → 选图 → 分享 → 左右滑动找 **传到ShareBridge** → 点它。

---

## 三、安全设计

| 项 | 做法 |
| --- | --- |
| 令牌存放 | App Group 的 UserDefaults，仅本机可见 |
| 令牌是否进安装包 | **否**。构建时不注入任何凭据 |
| 仓库里的凭据 | **无**。源码不含地址、域名、令牌 |
| 传输加密 | 局域网走明文 HTTP（同网段内网）；公网走 Cloudflare TLS |

**因此**：这个仓库是公开的，但下载安装包的人拿到的是一个空壳 App，必须自己有令牌才能用。

清除令牌：App 里点「清除令牌」。

---

## 四、构建

推送即触发（需要改到 `Sources/`、`ShareExtension/`、`Shared/` 或 `project.yml`）。

**不需要配置任何 Secrets。**

构建流程含三道检查，任一失败会报错退出：

| 步骤 | 检查 |
| --- | --- |
| 生成 Xcode 工程 | 确认 `Info.plist` 里**不含** `SBToken` 字段 |
| 检查扩展是否嵌入 | `ShareBridge.app/PlugIns/*.appex` 必须存在 |
| 打包成 IPA | IPA 里必须含 `.appex` |

### 产物命名

```
ShareBridge-v2.0.0-b1-<短提交号>.ipa
```

Artifact 名与 IPA 文件名一致。改版本号：编辑 `project.yml` 的 `MARKETING_VERSION`。

---

## 五、服务端对接

原始字节通道（流式写盘，不占服务端内存）：

```http
POST /api/upload?name=<文件名>
X-Token: <令牌>
X-Filename: <文件名>
X-Device: iPhone
Content-Type: application/octet-stream
Content-Length: <字节数>

<裸二进制>
```

成功：

```json
{"ok": true, "saved": "IMG_7134.PNG", "bytes": 2048000, "id": "..."}
```

`401` = 令牌错误。

---

## 六、已知限制

| 限制 | 说明 |
| --- | --- |
| 公网上行 ~20 KB/s | 运营商限制，大文件回局域网传 |
| 单请求 >100 MB 返回 413 | Cloudflare 免费版限制 |
| 单请求 >100 秒返回 524 | 分块要压到 1 MB |
| 扩展一次只传第一个附件 | 多项分享时其余忽略 |
| 无法真机调试 | GitHub Actions 无 USB 直通 |
| 重装后要重填令牌 | 这是不打包凭据的代价 |

---

## 七、改配置

| 想改什么 | 改哪里 |
| --- | --- |
| 版本号（影响 IPA 文件名） | `project.yml` → `MARKETING_VERSION` |
| 包名 | `project.yml` → `PRODUCT_BUNDLE_IDENTIFIER` |
| 部署目标 | `project.yml` → `deploymentTarget` |
| 支持的分享类型 | `project.yml` → `NSExtensionActivationRule` |
| 上传逻辑 | `Sources/Uploader.swift`、`ShareExtension/ShareViewController.swift` |
| 配置存取 | `Shared/SBStore.swift` |
| 主界面 | `Sources/ContentView.swift` |

---

## 八、本地开发（有 Mac 时）

```bash
brew install xcodegen
xcodegen generate
open ShareBridge.xcodeproj
```

改 `Sources/`、`Shared/`、`ShareExtension/` 后重新 `xcodegen generate` 即可，不用手改工程文件。

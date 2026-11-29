# 全品类回收统计 · iOS 远程壳 v3.1

原生 SwiftUI + WKWebView，直接加载 `https://736918.top`。**包内不含任何网页文件**，业务全在服务器上，
所以网页改版只需上传文件、重开 App 即生效，不用重新编译 IPA。用 TrollStore（巨魔）安装未签名包。

---

## 这次补了什么（对照之前列出的缺点）

| 缺点 | 修法 | 落在哪 |
|---|---|---|
| 断网冷启动白屏、无重试、还弹「请确认 index.html 已打进 APP」 | 沙盒快照离线页：能翻单、查价、看结算、显示「待同步 N 单」；带「重新加载」按钮 | `OfflineFallback.swift` |
| 失败只允许回退一次，只能杀进程重开 | 网络断→通自动恢复、回前台补一次、按钮手动重试，三入口带 2 秒节流 | `WebViewContainer.swift` |
| 「重新进入要重新登账号」 | `st_token` / `st_tokens` / `st_keys` 抄进 App 沙盒（UserDefaults + Keychain 双写），冷启动在网页业务脚本之前注入回去 | `CredentialVault.swift` |
| 首屏超时 20 秒，弱网黑洞干等 | 降到 8 秒，超时直接落离线页；等待期间有原生转圈 | `WebViewContainer.swift` |
| 冷启动白闪约 0.5 秒 | `UILaunchScreen` 由空字典改为纯色 `LaunchBg`（浅/深两档） | `Info.plist` + `Assets.xcassets/LaunchBg.colorset` |
| ATS 全开（`NSAllowsArbitraryLoads: true`） | 关掉全局放开，只给备用裸 IP 留一条明确的 http 例外 | `Info.plist` |
| 原生扫码 / Face ID / 屏幕常亮编译进去了却点不到 | 长按**桌面图标**的快捷操作「原生工具」「扫码录入」，不占 App 界面（悬浮按钮按要求已移除） | `ShortcutBridge.swift` + `Info.plist` |
| 图标拿 1024 源图直接列进 `CFBundleIconFiles`，桌面发虚 | 只列 `Icon-60@2x / 60@3x / 76@2x`；同时删掉 `CFBundleIcons~ipad` 里的源图声明 | `build.yml` |
| 包里 15 个 git 垃圾文件（占 11%） | 根因是 `project.yml` 的 `sources: - path: .` 递归扫整个仓库 → 改成逐个显式列出 7 个 `.swift`；打包时再兜底清一遍 | `project.yml` + `build.yml` |
| runner 用 `macos-latest`，SDK 随 Xcode 漂移 | 固定 `macos-15` | `build.yml` |
| Bundle ID 写成 `...meizhuang`（不带 2），会覆盖旧版 | 与线上在用的包统一为 `com.zhengyongfu.meizhuang2` | `project.yml` |
| 远程壳把 428KB 的旧 `index.html` 也打进包 | 从 `resources` 移除（代码里已无引用），文件保留作存档但不进 IPA | `project.yml` |
| 备案链接是 `target="_blank"`，裸 WKWebView 点了没反应 | 实现 `createWebViewWithConfiguration`，外链交给系统浏览器打开，App 留在原页 | `WebViewContainer.swift` |
| 导出 CSV / 下载备份用 `blob:` + `a.download`，点了没反应 | 拦 `URL.createObjectURL` 与 `HTMLAnchorElement.prototype.click`，把 blob 转给原生写临时文件并弹系统分享面板（存文件 / 发微信） | `DownloadBridge.swift` |
| 网页里主动登出后，沙盒旧票没同步清掉 | 注入 localStorage 变更钩子，登录 / 换号 / 退出实时同步，不用等下次 `didFinish` | `CredentialVault.swift` |

**没改、也不该改的**：网页端一行没动，服务器 / nginx / 数据库一个字节没动。版本仍是网页端的 v265。

---

## 文件清单（全部在仓库根目录，扁平结构）

| 文件 | 作用 |
|---|---|
| `MeizhuangApp.swift` | App 入口，挂 `MZAppDelegate` |
| `WebViewContainer.swift` | WebView 壳：加载、失败兜底、快照抄写、JS 弹窗、原生相册选图、加载指示 |
| `OfflineFallback.swift` | 沙盒快照读写 + 自包含离线页 HTML/JS + 网络恢复监听 |
| `CredentialVault.swift` | 登录票沙盒双写、冷启动恢复、登录/登出实时同步 |
| `DownloadBridge.swift` | `target=_blank` 之外的 blob 下载桥接 + 系统分享面板（可选模块） |
| `ShortcutBridge.swift` | 长按桌面图标的快捷操作（可选模块） |
| `EnhancedWrapper.swift` | Face ID 锁 / 原生扫码 / 屏幕常亮 |
| `NativeBridge.swift` | 扫码结果回传网页 |
| `Info.plist` | 启动屏、ATS、权限、快捷操作 |
| `Assets.xcassets/` | `AppIcon`（占位，CI 生成全套）+ `LaunchBg`（启动屏纯色，本地可用） |
| `AppIcon.png` | 1024 源图 |
| `project.yml` | XcodeGen 工程配置 |
| `build.yml` | GitHub Actions 编译脚本，放到 `.github/workflows/build.yml` |
| `index.html` | **旧 Capacitor 存档，不进包**，可留可删 |

---

## 怎么出包

### 方式 A：GitHub Actions（推荐）
1. 把本目录所有文件传到仓库根目录；`build.yml` 的内容放到 `.github/workflows/build.yml`（隐藏目录要手动新建文件）。
2. push 到 main/master，或在 Actions 里手动 `Run workflow`。
3. 等绿勾，下载 artifact `meizhuang-ios` → `Meizhuang.ipa`。
4. 传到手机，用 TrollStore 安装。

CI 会自动：生成全套图标尺寸 + `LaunchBg` → `xcodegen generate` → `xcodebuild`（不签名）→ `ldid -S` 假签 → 改写图标声明 → 清理杂项 → 打 IPA。

### 方式 B：本地 Xcode
1. `brew install xcodegen ldid`
2. 在目录里执行 `xcodegen generate --spec project.yml`
3. 打开 `Meizhuang.xcodeproj`，选 **Any iOS Device (arm64)**，`CODE_SIGNING_ALLOWED=NO`，Build。
4. 本地编译不会跑 CI 的图标生成步骤，图标可能空白 —— **正式出包请用方式 A**。

---

## 装到真机后，请按这个清单验一遍

1. **联网冷启动**：不白闪，直接进网页 v265；能正常登录、列表有数据。
2. **首次联网后杀进程 → 开飞行模式 → 重开**：应看到黄色「当前离线」条 + 运单/回收价两个页签，能翻单、能搜索、能点开看物品和最近 5 段轨迹，**不是白屏，也没有开发者文案**。
3. **离线页点「重新加载」**：飞行模式下仍失败但会重新落回离线页（不会卡死）；关掉飞行模式后点一下，应自动回到线上最新版。
4. **联网自动恢复**：飞行模式重开后直接关飞行模式，1～2 秒内应自动跳回网页。
5. **免密保持**：联网登录一次 → 杀进程 → 重开，应**不再弹登录框**（这条专门验 `CredentialVault`）。
6. **主动登出**：网页里退出登录后杀进程重开，应仍停在登录框（沙盒旧票被清掉，不会又自动登回去）。
7. **长按桌面图标**：能看到「原生工具」「扫码录入」两项；点工具能弹出 Face ID / 常亮 / 扫码三个选项。
8. **图标**：桌面图标清晰、不发虚、不空白。
9. **弱网**：信号很差时不再干等 20 秒，8 秒左右落离线页，等待期间有转圈。
10. **导出 CSV**：点「导出 CSV」应弹出**系统分享面板**（存到文件 / 发微信 / 隔空投送），不再毫无反应；导出的文件用表格软件打开，行数与网页一致、中文不乱码（带 BOM）。
11. **下载备份**：设置里下载备份同上，能弹出分享面板、文件名正确。
12. **备案链接**：登录页底部 / 账号菜单里的 ICP 备案号点一下，应跳系统浏览器打开备案网站，App 仍停在原页面。
13. **看包内容**（可选）：把 IPA 当 zip 解开，`Payload/Meizhuang.app` 里不应再有 `*.sample`、`config.worktree`、`*-修正版.txt`、`*.html`。

---

## 边界与已知限制（诚实说明）

- **离线页只读**：能翻单、查价、看结算和轨迹，但**不能录单/改单**。写入仍依赖网页自己的离线队列；离线页刻意不碰 `st_offline_q`，避免重复提交。
- **不能指望 Service Worker**：WKWebView 主文档一失败就进失败回调，SW 缓存连被查询的机会都没有；包也没配 `WKAppBoundDomains`。所以离线数据来自 **App 沙盒快照**，不是 `sw.js`。
- **沙盒快照靠「联网成功」更新**：第一次使用必须先联网打开一次（并等 4 秒让两次延迟抓取跑完），否则断网时只能看到空态提示。
- **快照上限跟随网页端 v265**：最多 600 单、每单只留最近 5 段轨迹。
- **凭证是明文存储**：票据在网页 localStorage 本来就是明文，沙盒里也没加密——目标是「别丢」，不是「防取证」。Keychain 在 TrollStore 伪签名下可能返回 `-34018`，所以 UserDefaults 是主存储，Keychain 失败一律静默忽略，**不影响启动**。
- **ATS 例外**：备用裸 IP `http://8.134.91.157` 的例外是为将来留的；这个 Swift 壳目前不注入 `app-config.js`（不像旧 Capacitor 包），实际不会产生 http 请求。若以后要启用 http 备用线路，先验证 ATS 是否放行。
- **下载走系统分享面板，不是「静默存到下载目录」**：iOS 没有公开下载文件夹，点导出会弹 `UIActivityViewController`，由你自己选存到文件 / 发微信。备份文件可能几 MB，base64 通过 JS 桥传输会慢一点，但可用。
- **下载桥接 hook 了两个原生方法**：`URL.createObjectURL` 和 `HTMLAnchorElement.prototype.click` 都只是「额外记录 + 条件短路」，其它用途（图片预览、普通链接点击）原样转发，行为不变；若真机上发现异常，按下面「可选模块」整段删掉即可退化为网页原行为。
- **「改坏全员立刻坏」没变**：这是远程壳的固有特性，没有灰度。服务器端仍按老规矩：部署前先比对线上 `__BUILD`、备份、再动手。
- **本机是 Windows，没有 Swift 编译器**：以上代码只做了静态自检（raw string 闭合、插值转义、括号配平、plist/JSON/YAML 解析、CI shell 语法），**尚未用 Xcode 编译、也未在真机验证**。编译若报错，先看报错落在哪个文件，把报错原文发我。

---

## 可选模块：两处增强可整段摘掉

**A. 长按桌面图标**（`ShortcutBridge.swift`）
1. 删 `ShortcutBridge.swift`，并在 `project.yml` 的 `sources` 里删掉对应一行；
2. `MeizhuangApp.swift` 里删掉 `@UIApplicationDelegateAdaptor(MZAppDelegate.self) private var appDelegate` 一行；
3. `EnhancedWrapper.swift` 里删掉 `.onAppear` 中的 `MZShortcut.drain()` 那行、`.onReceive(...)` 整段、`handleShortcut()` 函数、`import Combine`；
4. `Info.plist` 里删掉 `UIApplicationShortcutItems` 整段。

**B. blob 下载桥接**（`DownloadBridge.swift`）
1. 删 `DownloadBridge.swift`，并在 `project.yml` 的 `sources` 里删掉对应一行；
2. `WebViewContainer.swift` 里删掉 `DownloadBridge.script()` 那个 `addUserScript`、`uc.add(..., name: "mzDownload")` 一行、`case "mzDownload":` 整个分支。
3. `target="_blank"` 的处理（`createWebViewWithConfiguration`）建议**保留**，它只有 5 行、零副作用，且备案链接必须能点开。

---

## 回滚

旧包（v3.0）没动过，Bundle ID 同样是 `com.zhengyongfu.meizhuang2`，直接覆盖安装即可回退；
但**沙盒里已写入的凭证/快照会保留**，回滚后旧包不会去读它们，无副作用。
网页端与服务器全程未改，无需回滚。

import SwiftUI
import WebKit
import UIKit

// 网页套壳：优先直接加载线上站点，与 Safari 书签版完全同源、同页面、同显示逻辑。
// 上一版用 loadHTMLString 内置整页 + 导航拦截，导致真机首屏白屏，已废弃。
//
// v3.1 离线兜底（详见 OfflineFallback.swift）：
//   · 联网加载成功 -> 把网页的本地快照抄一份到 App 沙盒
//   · 主文档加载失败 -> 用沙盒数据生成离线页（断网也能翻单 / 查价 / 看结算），不再白屏
//   · 网络恢复 / 回前台 / 点「重新加载」 -> 自动回到线上最新版
//   · 只改容器，网页端一行都不用动；业务功能仍全在网页里，改前端重开即新版
// 原生增强（Face ID / 扫码 / 常亮）在 EnhancedWrapper，与本容器互不干扰。
struct WebViewContainer: UIViewRepresentable {
    static let homeURL = URL(string: "https://736918.top/")!

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        // 凭证恢复必须最早执行：网页业务脚本一上来就读 st_token，注入晚了登录框已经弹出来了。
        // 只在网页侧为空时写回，不会拿沙盒里的旧票盖掉刚登录的新票。见 CredentialVault.swift。
        config.userContentController.addUserScript(
            WKUserScript(source: CredentialVault.restoreScript(),
                         injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // 登录 / 换号 / 退出时实时同步沙盒，不用等下次 didFinish。
        // 注意用 atDocumentEnd：若和上面的恢复脚本同为 atDocumentStart，
        // 恢复脚本自己那次 setItem 也会被拦到，反过来触发一次多余的 capture。
        config.userContentController.addUserScript(
            WKUserScript(source: CredentialVault.changeHookScript(),
                         injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )

        // 导出 CSV / 下载备份的 blob: 下载在裸 WKWebView 里点了没反应，见 DownloadBridge.swift
        config.userContentController.addUserScript(
            WKUserScript(source: DownloadBridge.script(),
                         injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        // 拦截网页里 input[type=file] 的点击，改走原生相册（绕开新版 SDK 对选图代理的 iOS 18.4 限制）
        let hook = """
        (function(){
          if (window.__mzHookInstalled) return;
          window.__mzHookInstalled = true;
          document.addEventListener('click', function(e){
            var t = e.target;
            if (t && t.tagName === 'INPUT' && t.type === 'file') {
              e.preventDefault();
              e.stopPropagation();
              window.__mzPickInput = t;
              try { window.webkit.messageHandlers.mzPickImage.postMessage({}); } catch(err) {}
            }
          }, true);
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: hook, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let uc = config.userContentController
        uc.add(context.coordinator, name: "mzPickImage")
        uc.add(context.coordinator, name: "mzRetry")   // 离线页「重新加载」
        uc.add(context.coordinator, name: "mzCopy")    // 离线页点单号复制
        uc.add(context.coordinator, name: "mzCredChanged")  // 登录/登出实时同步
        uc.add(context.coordinator, name: "mzDownload")     // CSV / 备份下载

        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.scrollView.bounces = true
        web.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
        context.coordinator.webView = web
        NativeBridge.shared.webView = web

        // 首屏等待期间给个转圈：启动屏消失后、页面首帧渲染前不再是一片空白。
        // 8 秒超时落离线页时也会停掉，不会出现「转圈 + 离线页」并存。
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.tag = 991
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        web.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: web.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: web.centerYAnchor)
        ])
        spinner.startAnimating()

        // 断网 -> 通：自动回到线上最新版（只在状态翻转时触发，启动时不会误重载）
        let coordinator = context.coordinator
        MZNetworkMonitor.shared.onRecovered = { [weak coordinator] in
            guard let c = coordinator, c.isOffline else { return }
            c.reloadHome()
        }
        MZNetworkMonitor.shared.start()

        // 回前台也试一次：NWPathMonitor 在「WiFi 连着但没外网」时不会翻转
        coordinator.observeForeground()

        // 8 秒还没有响应就交给系统报错 -> 落离线页；原来是 20 秒，弱网黑洞盯空白太久
        web.load(URLRequest(url: WebViewContainer.homeURL,
                            cachePolicy: .useProtocolCachePolicy,
                            timeoutInterval: 8))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
                             WKScriptMessageHandler,
                             UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        weak var webView: WKWebView?

        var isOffline = false                 // 当前展示的是离线页
        private var loadingOffline = false    // loadHTMLString 自己也会触发 didFinish
        private var lastRetry: TimeInterval = 0
        private var fgToken: NSObjectProtocol?

        deinit {
            if let t = fgToken { NotificationCenter.default.removeObserver(t) }
        }

        func observeForeground() {
            fgToken = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                    guard let self = self, self.isOffline else { return }
                    self.reloadHome()
                }
        }

        private func setLoading(_ on: Bool) {
            guard let sp = webView?.viewWithTag(991) as? UIActivityIndicatorView else { return }
            if on { sp.startAnimating() } else { sp.stopAnimating() }
        }

        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation navigation: WKNavigation!) {
            setLoading(true)
        }

        // MARK: 加载成功：抄一份快照到 App 沙盒

        private func scheduleCapture() {
            guard let web = webView else { return }
            // SPA 的列表数据是异步写入 localStorage 的，didFinish 那一刻可能还没写，
            // 所以补两次延迟抓取；只有 rows 非空才会覆盖旧快照（见 OfflineSnapshot.capture）。
            // 同一批里把登录票也抄进 App 沙盒（含延迟两次，用来判定「主动登出」）。
            OfflineSnapshot.capture(from: web)
            CredentialVault.capture(from: web)
            for delay in [1.5, 4.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak web] in
                    guard let w = web else { return }
                    OfflineSnapshot.capture(from: w)
                    CredentialVault.capture(from: w)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            setLoading(false)
            if loadingOffline {          // 离线页自己加载完成，不当成联网成功
                loadingOffline = false
                return
            }
            isOffline = false
            scheduleCapture()
        }

        // MARK: 加载失败：落离线页（不再白屏）

        private func shouldFallback(_ error: Error) -> Bool {
            let e = error as NSError
            if e.code == -999 { return false }   // NSURLErrorCancelled，用户主动取消/跳转
            return true
        }

        private func showOffline() {
            guard let web = webView, !isOffline else { return }
            setLoading(false)
            isOffline = true
            loadingOffline = true
            let snap = OfflineSnapshot.read()
            let html = OfflineSnapshot.html(snapshot: snap,
                                            homeURL: WebViewContainer.homeURL.absoluteString)
            // baseURL 设为线上域名：相对资源解析与 URL 显示都正确；
            // 数据不依赖它读 localStorage，而是由 Swift 直接内联注入，见 OfflineFallback.swift
            web.loadHTMLString(html, baseURL: WebViewContainer.homeURL)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            guard shouldFallback(error) else { return }
            showOffline()
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            guard shouldFallback(error), !isOffline else { return }
            showOffline()
        }

        // 重新回到线上：用 revalidate 保证拿到服务器最新版（呼应「改完重开即新版」）
        func reloadHome() {
            guard let web = webView else { return }
            let now = Date().timeIntervalSince1970
            guard now - lastRetry > 2.0 else { return }   // 三个恢复入口可能同时来，节流
            lastRetry = now
            isOffline = false
            loadingOffline = false
            setLoading(true)
            web.load(URLRequest(url: WebViewContainer.homeURL,
                                cachePolicy: .reloadRevalidatingCacheData,
                                timeoutInterval: 8))
        }

        // MARK: target="_blank" 外链（登录页/账号菜单里的备案号）

        // 不实现这个方法时，WKWebView 会直接丢弃新窗口导航 -> 点备案号毫无反应。
        // 交给系统浏览器打开，App 留在原页面；只放行 http/https，避免被自定义 scheme 劫持。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil,
               let url = navigationAction.request.url,
               (url.scheme ?? "").hasPrefix("http") {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            return nil
        }

        // MARK: JS 弹窗

        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            guard let vc = self.topVC(from: webView) else { completionHandler(); return }
            let ac = UIAlertController(title: "提示", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
            vc.present(ac, animated: true)
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            guard let vc = self.topVC(from: webView) else { completionHandler(false); return }
            let ac = UIAlertController(title: "确认", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            vc.present(ac, animated: true)
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            guard let vc = self.topVC(from: webView) else { completionHandler(nil); return }
            let ac = UIAlertController(title: "输入", message: prompt, preferredStyle: .alert)
            ac.addTextField { tf in tf.text = defaultText }
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(ac.textFields?.first?.text)
            })
            vc.present(ac, animated: true)
        }

        // MARK: JS -> 原生消息

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            switch message.name {
            case "mzRetry":
                reloadHome()

            case "mzCopy":
                if let s = message.body as? String, !s.isEmpty {
                    UIPasteboard.general.string = s
                }

            case "mzCredChanged":
                let sig = (message.body as? String) ?? "set"
                CredentialVault.handleChange(sig, from: self.webView)

            case "mzDownload":
                guard let d = message.body as? [String: Any],
                      let b64 = d["b64"] as? String,
                      let web = self.webView else { return }
                let name = (d["name"] as? String) ?? "export.csv"
                DownloadBridge.present(base64: b64, name: name,
                                       from: web, top: self.topVC(from: web))

            case "mzPickImage":
                guard let web = self.webView, let vc = self.topVC(from: web) else { return }
                let picker = UIImagePickerController()
                picker.sourceType = .photoLibrary
                picker.mediaTypes = ["public.image"]
                picker.delegate = self
                vc.present(picker, animated: true)

            default:
                break
            }
        }

        // MARK: 相册选图

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            let img = (info[.editedImage] as? UIImage) ?? (info[.originalImage] as? UIImage)
            picker.dismiss(animated: true)
            guard let img = img,
                  let data = img.jpegData(compressionQuality: 0.9),
                  let web = self.webView else { return }
            let b64 = data.base64EncodedString()
            let js = """
            (function(){
              var input = window.__mzPickInput;
              window.__mzPickInput = null;
              if (!input) return;
              try {
                var bin = atob('\(b64)');
                var arr = new Uint8Array(bin.length);
                for (var i=0;i<bin.length;i++) arr[i]=bin.charCodeAt(i);
                var file = new File([arr], 'mz-photo.jpg', {type:'image/jpeg'});
                if (typeof DataTransfer !== 'undefined') {
                  var dt = new DataTransfer();
                  dt.items.add(file);
                  input.files = dt.files;
                }
                input.dispatchEvent(new Event('change', {bubbles:true}));
              } catch(e) { console.error('mz pick', e); }
            })();
            """
            web.evaluateJavaScript(js, completionHandler: nil)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }

        private func topVC(from view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let r = responder {
                if let vc = r as? UIViewController { return vc }
                responder = r.next
            }
            return view.window?.rootViewController
        }
    }
}

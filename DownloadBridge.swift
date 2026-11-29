import Foundation
import UIKit
import WebKit

// ============================================================================
// 补齐裸 WKWebView 的两块「点了没反应」
//
// 1) 网页里的备案链接是 <a target="_blank">，没有 createWebViewWithConfiguration
//    实现时，WKWebView 默认直接丢弃这次导航 -> 点备案号毫无反应（合规链接点不开）。
//    处理：交给系统浏览器打开，App 不受影响。见 WebViewContainer 的 WKUIDelegate。
//
// 2) 导出 CSV / 下载备份用的是：
//       var a=document.createElement('a');
//       a.href=URL.createObjectURL(new Blob(...)); a.download='xxx.csv'; a.click();
//       URL.revokeObjectURL(a.href);
//    WKWebView 不处理 blob: 的 download -> 点了没反应。
//    难点：exportCsv 里那个 a **没有 append 到 DOM**，所以 document 上的 click
//    监听收不到；而且 a.click() 是同步的，紧接着就 revokeObjectURL，靠 URL 再取会失败。
//    处理：在 atDocumentStart 包一层 URL.createObjectURL 把 blob 记进 map，
//    再拦 HTMLAnchorElement.prototype.click，命中 a[download]+blob 时读成 base64
//    交给原生写临时文件 + 弹系统分享面板（存到文件 / 发微信 / 隔空投送…）。
//    不改网页端一行代码，其它 createObjectURL 用途（图片预览）原样转发。
//
// 可选模块：若编译或真机上有异常，删掉本文件 + WebViewContainer 里
// mzDownload 相关的三处（userScript / uc.add / case）即可，不影响其它功能。
// ============================================================================

enum DownloadBridge {

    static func script() -> String {
        return #"""
        (function(){
          try {
            if (window.__mzDlInstalled) return;
            window.__mzDlInstalled = true;
            window.__mzBlobs = {};
            var oc = URL.createObjectURL, or = URL.revokeObjectURL;
            URL.createObjectURL = function(obj){
              var u = oc.apply(this, arguments);
              try { if (obj && obj instanceof Blob) window.__mzBlobs[u] = obj; } catch(e){}
              return u;
            };
            URL.revokeObjectURL = function(u){
              try { setTimeout(function(){ delete window.__mzBlobs[u]; }, 5000); } catch(e){}
              return or.apply(this, arguments);
            };
            function send(a, href){
              var blob = window.__mzBlobs[href];
              if (!blob) return false;
              var name = a.getAttribute('download') || 'export.csv';
              var fr = new FileReader();
              fr.onload = function(){
                var s = String(fr.result || ''), i = s.indexOf(',');
                try {
                  window.webkit.messageHandlers.mzDownload.postMessage({
                    name: name, b64: i >= 0 ? s.slice(i+1) : ''
                  });
                } catch(e){}
              };
              fr.readAsDataURL(blob);
              return true;
            }
            var ac = HTMLAnchorElement.prototype.click;
            HTMLAnchorElement.prototype.click = function(){
              try {
                var href = this.getAttribute('href') || '';
                if (this.hasAttribute('download') && href.indexOf('blob:') === 0
                    && send(this, href)) return;
              } catch(e){}
              return ac.apply(this, arguments);
            };
            document.addEventListener('click', function(e){
              try {
                var a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
                if (!a) return;
                var href = a.getAttribute('href') || '';
                if (href.indexOf('blob:') === 0 && send(a, href)) {
                  e.preventDefault();
                  e.stopPropagation();
                }
              } catch(err){}
            }, true);
          } catch(e) {}
        })();
        """#
    }

    /// 原生侧：写临时文件并弹系统分享面板
    static func present(base64: String, name: String,
                        from web: WKWebView, top: UIViewController?) {
        guard let data = Data(base64Encoded: base64), !data.isEmpty else { return }
        let safe = name.replacingOccurrences(of: "/", with: "_")
                       .replacingOccurrences(of: "..", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safe)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
        let ac = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        ac.popoverPresentationController?.sourceView = web
        ac.popoverPresentationController?.sourceRect =
            CGRect(x: web.bounds.midX, y: web.bounds.midY, width: 1, height: 1)
        top?.present(ac, animated: true)
    }
}

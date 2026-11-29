import Foundation
import Security
import WebKit

// ============================================================================
// 凭证保险箱：把 WKWebView 网站存储里的登录票，抄一份到 App 自己的沙盒
//
// 症状：「重新进入 App 要重新登账号」。查过服务器会话根本没失效（当天 52 次
// /api/me 全部 200），是 WKWebView 的**网站存储**被系统清掉了，而网页端
// 「本地没票就直接弹登录框」，压根不再问服务器一次。
//
// 为什么 App 沙盒能救：iOS 清理网站数据 / 重装 / 主屏幕图标等场景只动
// WKWebView 的 storage，不会动 App 自己的 UserDefaults 和 Keychain。
// 于是冷启动时把票写回去，网页照常带着旧会话去请求 /api/me，直接免密进。
//
// 三个键（与网页 v265 一致）：
//   st_token  当前会话票
//   st_tokens 多账号会话票表（JSON 字符串）
//   st_keys   设备免密密钥表（JSON 字符串，丢了也要重新登）
//
// 时机很关键：
//   · 恢复脚本必须是 atDocumentStart —— 网页业务脚本一上来就读 st_token，
//     注入晚了就已经弹出登录框了。
//   · 只在网页侧「为空」时才写回，绝不拿旧票盖掉用户刚登录的新票。
//   · 每次联网加载完成后以网页当前值为准重抄（登录 / 换号自动同步）。
//   · 连续三次读到「全空」才清沙盒：页面还在加载时可能暂时读不到，
//     但用户主动登出会被正确清掉，不会下次启动又注入旧票。
//
// 安全边界（诚实说明）：票据本来在 localStorage 就是明文，这里不做额外加密，
// 目标是「别丢」而不是「防取证」。Keychain 在 TrollStore 伪签名下可能返回
// -34018，所以 UserDefaults 是主存储，Keychain 只作为尽力而为的第二份，
// 任何失败一律静默忽略，绝不影响启动。
// ============================================================================

enum CredentialVault {

    static let keys = ["st_token", "st_tokens", "st_keys"]

    private static let ud = UserDefaults.standard
    private static let prefix = "mz_cred_"
    private static let service = "com.zhengyongfu.meizhuang2.credentials"

    // 只在本进程内计数；所有读写都在主线程，不需要额外加锁
    private static var emptyStreak = 0

    // MARK: - 冷启动：生成恢复脚本（atDocumentStart 注入）

    static func restoreScript() -> String {
        var lines: [String] = []
        for k in keys {
            guard let v = read(k), !v.isEmpty else { continue }
            let kLit = OfflineSnapshot.jsString(k)
            let vLit = OfflineSnapshot.jsString(v)
            lines.append("try{if(!localStorage.getItem(" + kLit + "))"
                         + "localStorage.setItem(" + kLit + "," + vLit + ");}catch(e){}")
        }
        guard !lines.isEmpty else { return "(function(){})();" }
        // opaque origin 下 localStorage 会抛 SecurityError，逐行 try 已经兜住
        return "(function(){\n" + lines.joined(separator: "\n") + "\n})();"
    }

    // MARK: - 网页内登录 / 登出的实时同步

    /// 网页端登录、换号、退出都是在页面里直接改 localStorage，**不会触发 didFinish**，
    /// 光靠加载完成时抄一次会漏掉这些变化；尤其是「主动登出后重开又被旧票自动登回去」。
    /// 这里在 atDocumentStart 拦一层 Storage 方法，只监听三个凭证键，原方法原样转发，
    /// 不改动网页端任何一行代码。装不上（极老系统）时静默退化，仍靠 didFinish 的三次抄写兜底。
    static func changeHookScript() -> String {
        return #"""
        (function(){
          try {
            var ks = {'st_token':1,'st_tokens':1,'st_keys':1};
            var si = Storage.prototype.setItem,
                ri = Storage.prototype.removeItem,
                cl = Storage.prototype.clear;
            function tell(s){ try { window.webkit.messageHandlers.mzCredChanged.postMessage(s); } catch(e){} }
            Storage.prototype.setItem = function(k,v){
              var r = si.apply(this, arguments);
              if (ks[k]) tell('set:'+k);
              return r;
            };
            Storage.prototype.removeItem = function(k){
              var r = ri.apply(this, arguments);
              if (ks[k]) tell('del:'+k);
              return r;
            };
            Storage.prototype.clear = function(){
              var r = cl.apply(this, arguments);
              tell('clear');
              return r;
            };
          } catch(e) {}
        })();
        """#
    }

    /// 由 mzCredChanged 消息回调：删除/清空立刻抹掉沙盒，写入则重抄一次
    static func handleChange(_ signal: String, from web: WKWebView?) {
        if signal == "clear" || signal.hasPrefix("del:") {
            clearAll()
            emptyStreak = 0
        } else if let w = web {
            capture(from: w)
        }
    }

    // MARK: - 联网加载成功：以网页当前值为准抄写

    static func capture(from web: WKWebView) {
        let js = #"""
        (function(){
          function g(k){ try { return localStorage.getItem(k) || ''; } catch(e){ return ''; } }
          return JSON.stringify({
            st_token:  g('st_token'),
            st_tokens: g('st_tokens'),
            st_keys:   g('st_keys')
          });
        })()
        """#
        web.evaluateJavaScript(js) { result, _ in
            guard let s = result as? String,
                  let d = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            else { return }
            let vals = keys.map { obj[$0] as? String ?? "" }
            DispatchQueue.main.async {
                if vals.contains(where: { !$0.isEmpty }) {
                    emptyStreak = 0
                    for (i, k) in keys.enumerated() {
                        if vals[i].isEmpty { remove(k) }   // 单键被清（退出某账号）也同步
                        else { save(k, vals[i]) }
                    }
                } else {
                    emptyStreak += 1
                    if emptyStreak >= 3 { clearAll() }    // 三次都空 = 主动登出，别再注入旧票
                }
            }
        }
    }

    // MARK: - UserDefaults（主存储）

    private static func save(_ k: String, _ v: String) {
        ud.set(v, forKey: prefix + k)
        keychainWrite(k, v)
    }

    private static func read(_ k: String) -> String? {
        if let v = ud.string(forKey: prefix + k), !v.isEmpty { return v }
        return keychainRead(k)
    }

    private static func remove(_ k: String) {
        ud.removeObject(forKey: prefix + k)
        keychainDelete(k)
    }

    private static func clearAll() {
        for k in keys { remove(k) }
    }

    // MARK: - Keychain（尽力而为的第二份）

    private static func baseQuery(_ k: String) -> [String: Any] {
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: k]
    }

    private static func keychainWrite(_ k: String, _ v: String) {
        guard let data = v.data(using: .utf8) else { return }
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var add = baseQuery(k)
        for (key, val) in attrs { add[key] = val }
        if SecItemAdd(add as CFDictionary, nil) == errSecDuplicateItem {
            SecItemUpdate(baseQuery(k) as CFDictionary, attrs as CFDictionary)
        }
    }

    private static func keychainRead(_ k: String) -> String? {
        var q = baseQuery(k)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private static func keychainDelete(_ k: String) {
        SecItemDelete(baseQuery(k) as CFDictionary)
    }
}

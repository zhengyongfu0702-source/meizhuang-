import Foundation
import UIKit

// ============================================================================
// 原生工具的入口：长按桌面图标的「快捷操作」
//
// 背景：EnhancedWrapper 里扫码 / Face ID 锁 / 屏幕常亮的代码都编译进包了，
// 但 showTools 一直是 false（悬浮按钮按用户要求移除了），所以界面上点不到。
// 这里不往 App 界面里加任何可见控件，改用系统级的 Home Screen Quick Action：
// 长按图标 -> 「原生工具」/「扫码录入」，零界面占用，也不改网页端一行代码。
//
// 可选增强：如果编译环境对 UIApplicationDelegateAdaptor 有兼容问题，
// 可以整段删除本文件、MeizhuangApp.swift 里的 @UIApplicationDelegateAdaptor 一行、
// 以及 Info.plist 的 UIApplicationShortcutItems —— 离线兜底与凭证恢复完全不受影响。
//
// 说明：只实现 didFinishLaunchingWithOptions 与 performActionFor 两个标准回调，
// 不碰 configurationForConnecting / SceneDelegate，避免与 SwiftUI 的场景生命周期冲突。
// ============================================================================

extension Notification.Name {
    static let mzShortcut = Notification.Name("mzShortcut")
}

enum MZShortcut {
    static let tools = "com.zhengyongfu.meizhuang2.tools"
    static let scan  = "com.zhengyongfu.meizhuang2.scan"

    /// 冷启动时视图还没出现、通知没人接，这里暂存一次，由 EnhancedWrapper.onAppear 取走
    static func drain() -> String? {
        let t = MZAppDelegate.pendingType
        MZAppDelegate.pendingType = nil
        return t
    }
}

final class MZAppDelegate: NSObject, UIApplicationDelegate {
    static var pendingType: String?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions
                     launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if let item = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem {
            MZAppDelegate.pendingType = item.type
        }
        return true
    }

    func application(_ application: UIApplication,
                     performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        MZAppDelegate.pendingType = nil
        NotificationCenter.default.post(name: .mzShortcut, object: shortcutItem.type)
        completionHandler(true)
    }
}

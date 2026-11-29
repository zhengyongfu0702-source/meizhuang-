import SwiftUI

@main
struct MeizhuangApp: App {
    // 长按桌面图标的快捷操作（原生工具入口），详见 ShortcutBridge.swift
    @UIApplicationDelegateAdaptor(MZAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            EnhancedWrapper()
        }
    }
}

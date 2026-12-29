import AppKit
import SwiftUI

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var windowShown = false
    private var headless = false
    private var idleTimer: Timer?
    private var lastOpenEvent: Date = .distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        // 启动后留一点时间给「带文件打开」事件：如果很快收到文件，
        // 说明是 open -a / 快速操作 / 自动化在调用，走后台模式，不弹窗、不抢焦点。
        // 用户直接双击应用图标时不会收到文件事件，0.35 秒后再显示窗口。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            if !self.headless && !self.windowShown {
                self.showWindow()
            }
        }
    }

    /// 从 Finder 右键快速操作、拖到 Dock 图标、`open -a` 进来的文件都走这里。
    func application(_ application: NSApplication, open urls: [URL]) {
        lastOpenEvent = Date()
        if !windowShown && window == nil {
            // 带文件启动：后台处理，不显示窗口、不抢焦点。
            enterHeadlessMode()
        }
        ConversionCenter.shared.enqueue(urls: urls)
        if headless { scheduleIdleTermination() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // open -a 打开文件时有时会附带一个 reopen 事件；紧接着文件事件到来的不算用户点图标。
        if headless && (ConversionCenter.shared.isBusy
            || Date().timeIntervalSince(lastOpenEvent) < 2.0) {
            return false
        }
        if headless {
            // 用户主动打开应用：切回界面模式
            headless = false
            idleTimer?.invalidate()
            idleTimer = nil
        }
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // MARK: 后台模式

    private func enterHeadlessMode() {
        guard !headless else { return }
        headless = true
        NSApp.setActivationPolicy(.prohibited)
    }

    /// 后台模式（被 `open -a` / 自动化调用）转换完成后自动退出，不留窗口、不占 Dock。
    private func scheduleIdleTermination() {
        guard headless else { return }
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.headless && !ConversionCenter.shared.isBusy {
                self.idleTimer?.invalidate()
                self.idleTimer = nil
                NSApp.terminate(nil)
            }
        }
        idleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: 菜单

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "秒转 PDF")
        appMenu.addItem(withTitle: "关于 秒转 PDF",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开文件…", action: #selector(openDocument), keyEquivalent: "o")
        openItem.target = self
        appMenu.addItem(openItem)

        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 秒转 PDF",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 秒转 PDF",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openDocument() {
        let panel = NSOpenPanel()
        panel.title = "选择要转成 PDF 的文件"
        panel.prompt = "转换"
        panel.message = "支持 Word、PowerPoint、Excel、常见图片格式"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            ConversionCenter.shared.enqueue(urls: panel.urls)
        }
    }

    // MARK: 窗口

    private func showWindow() {
        guard !headless else { return }
        windowShown = true
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if window == nil { createWindow() }
        NSApp.unhide(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func createWindow() {
        let content = ContentView().environmentObject(ConversionCenter.shared)
        let hosting = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 448),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "秒转 PDF"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
    }
}

// MARK: - 入口

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
// 先以「禁止激活」身份启动：带文件调用时不会弹 Dock、不会被系统激活、不会抢焦点；
// 用户主动双击应用图标时，0.35 秒后再切回普通窗口应用并显示界面。
application.setActivationPolicy(.prohibited)
application.run()

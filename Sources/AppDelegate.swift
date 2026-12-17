import AppKit
import CoreAudio
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private let controller = AudioController()
    private let watcher = LogWatcher()
    private let menu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例：如果已有同 bundle id 的实例在跑，本实例退出
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        if !others.isEmpty {
            NSApp.terminate(nil)
            return
        }

        AppLog.shared.log("==== QQMusicRateSync 启动 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") pid=\(me) ====")

        setupStatusItem()
        menu.delegate = self
        statusItem.menu = menu

        controller.onChange = { [weak self] in self?.refresh() }
        watcher.onEvent = { [weak self] ev in self?.controller.handle(ev) }
        watcher.onAliveChanged = { [weak self] alive in self?.controller.setStreamAlive(alive) }

        watcher.start()
        controller.start()
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppLog.shared.log("==== 退出：恢复设备并停止监听 ====")
        controller.shutdown()
        watcher.stop()
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "QQMusicRateSync")
            b.image?.isTemplate = true
            b.imagePosition = .imageLeading
            b.title = ""
            b.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        }
    }

    private func refresh() {
        let s = controller.snapshot()
        if let b = statusItem.button {
            if s.playing, let f = s.source {
                // 播放时直接用采样率文字，省宽度，避免菜单栏拥挤时被系统折叠
                b.image = nil
                b.title = LogParser.rateLabel(f.rate)
            } else {
                b.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "QQMusicRateSync")
                b.image?.isTemplate = true
                b.title = ""
            }
            var tip = "QQ 音乐采样率同步"
            if s.playing, let f = s.source {
                tip += " · 源 \(LogParser.rateLabelHz(f.rate)) \(LogParser.bitsLabel(f.bits))"
            } else {
                tip += " · 未在播放"
            }
            tip += " · \(s.deviceName) @ \(LogParser.rateLabel(s.deviceRate))"
            b.toolTip = tip
        }
        if menu.delegate != nil { menu.update() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = controller.snapshot()

        // 状态区
        if s.playing {
            if let f = s.source {
                addInfo(menu, "● 正在播放 · 源 \(LogParser.rateLabel(f.rate)) · \(LogParser.bitsLabel(f.bits)) · \(f.channels)ch")
            } else {
                addInfo(menu, "● 正在播放（尚未读到格式）")
            }
        } else {
            if let f = s.source {
                addInfo(menu, "○ 未在播放（上次源 \(LogParser.rateLabel(f.rate)) · \(LogParser.bitsLabel(f.bits))）")
            } else {
                addInfo(menu, "○ QQ 音乐未在播放")
            }
        }

        if s.deviceID != 0 {
            var line = "输出设备：\(s.deviceName) · \(LogParser.rateLabel(s.deviceRate))"
            if let a = s.appliedRate, s.playing, abs(a - s.deviceRate) < 0.5 {
                line += "（已对齐）"
            }
            addInfo(menu, line)
        }
        if !s.hint.isEmpty { addInfo(menu, "⚠︎ \(s.hint)") }
        if !s.lastChangeNote.isEmpty { addInfo(menu, "上次切换：\(s.lastChangeNote)") }
        if !s.streamAlive { addInfo(menu, "⚠︎ 日志流不可用，正在用轮询兜底…") }
        if !s.enabled { addInfo(menu, "自动切换已关闭（仅显示检测结果）") }

        menu.addItem(.separator())

        let auto = NSMenuItem(title: "自动切换采样率", action: #selector(toggleAuto(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = s.enabled ? .on : .off
        menu.addItem(auto)

        let restore = NSMenuItem(title: "QQ 停止播放后恢复原采样率", action: #selector(toggleRestore(_:)), keyEquivalent: "")
        restore.target = self
        restore.state = s.restoreOnStop ? .on : .off
        menu.addItem(restore)

        menu.addItem(.separator())

        let openLog = NSMenuItem(title: "打开日志文件", action: #selector(openLog(_:)), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)

        let quit = NSMenuItem(title: "退出 QQMusicRateSync", action: #selector(quit(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func addInfo(_ menu: NSMenu, _ text: String) {
        let it = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        it.isEnabled = false
        menu.addItem(it)
    }

    // MARK: - 动作

    @objc private func toggleAuto(_ sender: NSMenuItem) {
        controller.setEnabled(!controller.snapshot().enabled)
        refresh()
    }

    @objc private func toggleRestore(_ sender: NSMenuItem) {
        controller.setRestoreOnStop(!controller.snapshot().restoreOnStop)
        refresh()
    }

    @objc private func openLog(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(AppLog.shared.fileURL)
    }

    @objc private func quit(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }
}

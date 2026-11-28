import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import OSLog
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let workspace = NSWorkspace.shared
    private let voice = VoiceInputMonitor()
    private let voicePreferences = VoiceSourcePreferences(defaults: .standard)
    private let hotKey = GlobalHotKey()
    private let clearShortcutKey = "clearInputShortcutEnabled"
    private lazy var panel: ReturnPanel = {
        let panel = ReturnPanel(target: self, action: #selector(sendReturn))
        panel.configureClearActions(target: self, clear: #selector(clearFromPanel), cancel: #selector(cancelClear))
        return panel
    }()
    private var statusItem: NSStatusItem?
    private var sourceMenu: NSMenu?
    private var showItem: NSMenuItem?
    private var clearItem: NSMenuItem?
    private var clearShortcutItem: NSMenuItem?
    private var permissionItem: NSMenuItem?
    private let permissionLog = Logger(subsystem: "local.floatingreturn", category: "Permission")
    private var lastPermissionCheck: Bool?
    private var outsideClickMonitor: Any?
    private var panelTarget: pid_t?
    private var pendingClear: FocusedInput?
    private var pendingTerminal: OrcaCodexTerminal?
    private var clearOperation: Task<Void, Never>?
    private var earliestClearClick: ContinuousClock.Instant?
    private var clearConfirmationTimeout: Task<Void, Never>?
    private var voiceTarget: pid_t?
    private var voicePopup: Task<Void, Never>?
    private var reopening = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        registerHotKeys()

        voice.onChange = { [weak self] state in self?.voiceChanged(to: state) }
        watchSelectedSource()

        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.notificationCenter.addObserver(self, selector: #selector(contextChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(contextChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        contextChanged()
        voice.stop()
        hotKey.unregister()
        workspace.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    private func installMenu() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let icon = NSImage(systemSymbolName: "return", accessibilityDescription: "浮动回车") {
            statusItem.button?.image = icon
        } else {
            statusItem.button?.title = "↩"
        }
        statusItem.button?.toolTip = "浮动回车"

        let menu = NSMenu()
        menu.delegate = self
        let showItem = makeItem("显示回车键", action: #selector(showFromMenu))
        menu.addItem(showItem)
        self.showItem = showItem
        let clearItem = makeItem("清空当前输入框…", action: #selector(clearFromMenu))
        menu.addItem(clearItem)
        self.clearItem = clearItem
        let clearShortcutItem = makeItem("启用清空快捷键（⌃⇧⌫）", action: #selector(toggleClearShortcut))
        menu.addItem(clearShortcutItem)
        self.clearShortcutItem = clearShortcutItem
        let voiceItem = NSMenuItem(title: "语音来源", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu(title: "语音来源")
        sourceMenu.delegate = self
        voiceItem.submenu = sourceMenu
        menu.addItem(voiceItem)
        self.sourceMenu = sourceMenu
        updateSourceMenu(sourceMenu)
        menu.addItem(.separator())
        let permissionItem = makeItem("回车权限…", action: #selector(configurePermission))
        menu.addItem(permissionItem)
        self.permissionItem = permissionItem
        menu.addItem(makeItem("退出浮动回车", action: #selector(quit)))
        statusItem.menu = menu
        self.statusItem = statusItem
    }

    private func makeItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func registerHotKeys() {
        let hasHotKey = hotKey.register { [weak self] in self?.togglePanel() }
        showItem?.title = hasHotKey ? "显示回车键（F8）" : "显示回车键"
        setClearShortcut(UserDefaults.standard.bool(forKey: clearShortcutKey))
    }

    @discardableResult
    private func setClearShortcut(_ enabled: Bool) -> Bool {
        let registered: Bool
        if enabled {
            registered = hotKey.register(.clearInput) { [weak self] in self?.requestClear(.shortcut) }
        } else {
            hotKey.unregister(.clearInput)
            registered = false
        }
        if UserDefaults.standard.bool(forKey: clearShortcutKey) != registered {
            UserDefaults.standard.set(registered, forKey: clearShortcutKey)
        }
        clearShortcutItem?.state = registered ? .on : .off
        clearItem?.title = registered ? "清空当前输入框…（⌃⇧⌫）" : "清空当前输入框…"
        return registered
    }

    @objc private func toggleClearShortcut() {
        let enable = clearShortcutItem?.state != .on
        let registered = setClearShortcut(enable)
        if enable && !registered {
            showMessage("无法启用清空快捷键", "系统未能注册 ⌃⇧⌫。仍可从菜单或浮窗清空输入框。")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        contextChanged()
        if menu === sourceMenu {
            updateSourceMenu(menu)
        } else {
            permissionItem?.isHidden = canPostReturn() && AXIsProcessTrusted()
        }
    }

    private func updateSourceMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let selected = voicePreferences.mode
        var choices: [(VoiceSourcePreferences.Mode, String)] = [(.doubao, VoiceSource.doubao.name)]
        if let custom = voicePreferences.customSource { choices.append((.custom, "\(custom.name)（自定）")) }
        choices.append((.manual, "仅手动"))
        for (mode, name) in choices {
            let item = makeItem(name, action: #selector(selectSource(_:)))
            item.state = mode == selected ? .on : .off
            item.representedObject = mode.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(makeItem("选择语音应用…", action: #selector(chooseVoiceApplication)))
        if voice.hasLearningSession {
            menu.addItem(makeItem("查看识别结果…", action: #selector(chooseLearnedSource)))
            menu.addItem(makeItem("取消识别", action: #selector(cancelLearning)))
        } else {
            menu.addItem(makeItem("识别其他语音工具…", action: #selector(beginLearning)))
        }
    }

    @objc private func selectSource(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let mode = VoiceSourcePreferences.Mode(rawValue: value) else { return }
        voicePreferences.mode = mode
        watchSelectedSource()
    }

    private func watchSelectedSource() {
        contextChanged()
        voice.watch(voicePreferences.selectedSource)
    }

    @objc private func chooseVoiceApplication() {
        let picker = NSOpenPanel()
        picker.title = "选择语音应用"
        picker.prompt = "使用此应用"
        picker.message = "选择平时用于语音输入的应用。若录音由应用外的进程负责，可用「识别其他语音工具…」示范一次。"
        picker.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        picker.allowedContentTypes = [.applicationBundle]
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.treatsFilePackagesAsDirectories = false
        picker.allowsMultipleSelection = false

        NSApp.activate()
        let response = picker.runModal()
        NSApp.deactivate()
        guard response == .OK, let url = picker.url else { return }
        guard let source = VoiceSource.application(at: url) else {
            showMessage("无法识别此应用", "这份应用没有可用的应用标识。可以从「语音来源」中选「识别其他语音工具…」，通过一次录音选择进程。")
            return
        }
        useCustomSource(source)
    }

    private func useCustomSource(_ source: VoiceSource) {
        do {
            try voicePreferences.select(source)
            watchSelectedSource()
        } catch {
            showMessage("无法保存语音来源", "请重新选择一次语音来源。")
        }
    }

    @objc private func beginLearning() {
        guard AppPrompts.confirmVoiceLearning() == .alertFirstButtonReturn else { return }

        if !voice.beginLearning() {
            showMessage("无法读取录音状态", "可以稍后再试，或选择「仅手动」后用 F8 或菜单栏显示回车键。")
        }
    }

    @objc private func chooseLearnedSource() {
        let candidates = voice.endLearning()
        guard !candidates.isEmpty else {
            showMessage("没有找到语音来源", "请在开始识别后录一句，并在查看结果前结束录音。持续占用麦克风的工具可以使用「仅手动」。")
            return
        }

        guard let index = AppPrompts.chooseVoiceSource(names: candidates.map(\.name)) else { return }
        useCustomSource(candidates[index])
    }

    @objc private func cancelLearning() {
        watchSelectedSource()
    }

    private func showMessage(_ title: String, _ message: String) {
        AppPrompts.notice(title, message)
    }

    private var frontmostTarget: pid_t? {
        guard let app = workspace.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != VoiceSource.doubaoBundleID else { return nil }
        return app.processIdentifier
    }

    private func voiceChanged(to state: VoiceInputMonitor.State) {
        switch state {
        case .recording:
            contextChanged()
            voiceTarget = frontmostTarget
        case .idle:
            guard let target = voiceTarget else { return }
            voiceTarget = nil
            voicePopup = Task { [weak self] in
                // Give the input method time to finalize text after releasing its audio stream.
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, let self else { return }
                self.voicePopup = nil
                self.showPanel(for: target)
            }
        case .unavailable:
            voiceTarget = nil
            voicePopup?.cancel()
            voicePopup = nil
        }
    }

    @objc private func contextChanged() {
        voiceTarget = nil
        voicePopup?.cancel()
        voicePopup = nil
        dismissPanel()
    }

    private func togglePanel() {
        if panel.isVisible {
            dismissPanel()
        } else {
            showFromMenu()
        }
    }

    @objc private func showFromMenu() {
        guard let target = frontmostTarget else { return }
        contextChanged()
        showPanel(for: target)
    }

    private func showPanel(for target: pid_t?) {
        guard frontmostTarget == target else { return }
        dismissPanel()
        panel.showNearPointer()
        guard panel.isVisible else { return }
        panelTarget = target
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.dismissPanel() }
        }
    }

    private func dismissPanel() {
        cancelClear()
        guard panel.isVisible || outsideClickMonitor != nil else { return }
        panelTarget = nil
        panel.orderOut(nil)
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private enum ClearTrigger { case panel, menu, shortcut }

    @objc private func clearFromPanel() {
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown,
           event.clickCount > 1 { return }
        requestClear(.panel)
    }

    @objc private func clearFromMenu() { requestClear(.menu) }

    @objc private func cancelClear() {
        clearOperation?.cancel()
        clearOperation = nil
        pendingClear?.stopObserving()
        pendingClear = nil
        pendingTerminal = nil
        earliestClearClick = nil
        clearConfirmationTimeout?.cancel()
        clearConfirmationTimeout = nil
    }

    private func requestClear(_ trigger: ClearTrigger) {
        guard clearOperation == nil else { return }
        if trigger == .panel, let earliestClearClick, ContinuousClock.now < earliestClearClick { return }
        let target = frontmostTarget
        do {
            if let pending = pendingClear {
                guard trigger != .menu, panel.isVisible, let target, panelTarget == target,
                      let app = workspace.frontmostApplication, app.processIdentifier == target else { throw ClearInputError.changed }
                if let terminal = pendingTerminal {
                    confirmTerminalClear(terminal, input: pending, pid: target, bundleID: app.bundleIdentifier)
                    return
                }
                cancelClear()
                try pending.clear(pid: target, bundleID: app.bundleIdentifier)
                dismissPanel()
                return
            }
            if trigger == .panel {
                guard panel.isVisible, panelTarget == target else { throw ClearInputError.changed }
            } else if !panel.isVisible || panelTarget != target {
                contextChanged()
                showPanel(for: target)
            }
            guard panel.isVisible, let target else { throw ClearInputError.noFocus }
            guard let app = workspace.frontmostApplication, app.processIdentifier == target else { throw ClearInputError.changed }
            let input = try FocusedInput.capture(pid: target, bundleID: app.bundleIdentifier)
            let executable = try input.orcaTerminalExecutable()
            try input.observeFocusChanges { [weak self] in self?.clearUnavailable(.changed) }
            pendingClear = input
            if let executable {
                let bundleID = app.bundleIdentifier
                clearOperation = Task { [weak self] in
                    do {
                        let terminal = try await OrcaCodexTerminal.focused(executable: executable)
                        try Task.checkCancellation()
                        try input.revalidate(pid: target, bundleID: bundleID)
                        guard try input.orcaTerminalExecutable() == executable else { throw ClearInputError.changed }
                        guard let self, self.panel.isVisible, self.panelTarget == target else { return }
                        self.clearOperation = nil
                        self.pendingTerminal = terminal
                        self.showClearConfirmation(trigger)
                    } catch {
                        if !Task.isCancelled { self?.clearUnavailable(error as? ClearInputError ?? .unavailable) }
                    }
                }
            } else {
                showClearConfirmation(trigger)
            }
        } catch {
            clearUnavailable(error as? ClearInputError ?? .unavailable)
        }
    }

    private func showClearConfirmation(_ trigger: ClearTrigger) {
        if trigger == .panel {
            earliestClearClick = ContinuousClock.now.advanced(by: .seconds(NSEvent.doubleClickInterval))
        }
        let prompt = pendingTerminal == nil ? "清空当前输入框？" : "清空 Codex 草稿？"
        panel.showClearConfirmation(prompt: prompt)
        clearConfirmationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.dismissPanel()
        }
    }

    private func confirmTerminalClear(_ terminal: OrcaCodexTerminal, input: FocusedInput, pid: pid_t, bundleID: String?) {
        clearOperation = Task { [weak self] in
            do {
                try input.revalidate(pid: pid, bundleID: bundleID)
                let latest = try await OrcaCodexTerminal.focused(executable: terminal.executable)
                try Task.checkCancellation()
                guard latest == terminal else { throw ClearInputError.changed }
                try input.revalidate(pid: pid, bundleID: bundleID)
                guard try input.orcaTerminalExecutable() == terminal.executable else { throw ClearInputError.changed }
                guard let self, self.panel.isVisible, self.panelTarget == pid else { return }
                self.clearConfirmationTimeout?.cancel()
                try await terminal.clear()
                if !Task.isCancelled { self.dismissPanel() }
            } catch {
                if !Task.isCancelled { self?.clearUnavailable(error as? ClearInputError ?? .unavailable) }
            }
        }
    }

    private func clearUnavailable(_ error: ClearInputError) {
        cancelClear()
        if panel.isVisible { panel.showClearUnavailable(error.message) }
    }

    @objc private func sendReturn() {
        guard let target = panelTarget, frontmostTarget == target else {
            dismissPanel()
            return
        }
        guard canPostReturn() else {
            panel.showPermissionNeeded()
            return
        }
        dismissPanel()

        let key = CGKeyCode(kVK_Return)
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        down.flags = []
        up.flags = []
        down.postToPid(target)
        up.postToPid(target)
    }

    private func canPostReturn() -> Bool {
        let allowed = CGPreflightPostEventAccess()
        if allowed != lastPermissionCheck {
            lastPermissionCheck = allowed
            permissionLog.info("PostEvent preflight allowed: \(allowed, privacy: .public)")
        }
        return allowed
    }

    @objc private func configurePermission() {
        let accessibilityTrusted = AXIsProcessTrusted()
        guard !(canPostReturn() && accessibilityTrusted) else { return }
        let response = AppPrompts.returnPermission(accessibilityTrusted: accessibilityTrusted)
        if accessibilityTrusted {
            if response == .alertFirstButtonReturn { reopen() }
            return
        }

        if response == .alertSecondButtonReturn {
            reopen()
            return
        }
        guard response == .alertFirstButtonReturn else { return }
        // The SDK imports kAXTrustedCheckOptionPrompt as a mutable global in Swift 6.
        let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        guard !(trusted && canPostReturn()) else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            workspace.open(url)
        }
    }

    private func reopen() {
        guard !reopening else { return }
        reopening = true
        contextChanged()
        voice.stop()
        hotKey.unregister()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        Task {
            do {
                let instance = try await workspace.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                if instance.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    NSApp.terminate(nil)
                    return
                }
            } catch {
                permissionLog.error("Unable to open a new instance of Floating Return")
            }
            reopening = false
            registerHotKeys()
            watchSelectedSource()
            showMessage("无法重新打开应用", "可以从菜单退出，再打开这份浮动回车。")
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()

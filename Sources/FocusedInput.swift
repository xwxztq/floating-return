import AppKit
import ApplicationServices
import Carbon

enum ClearInputError: Error {
    case permission, secure, unsupported, noFocus, changed, unavailable
    case codexUnavailable, codexKeymap, codexBusy

    var message: String {
        switch self {
        case .permission: return "清空需要辅助功能权限"
        case .secure: return "安全输入无法清空"
        case .unsupported: return "无法核实此输入框可清空"
        case .noFocus: return "请先点入输入框"
        case .changed: return "输入框已切换"
        case .unavailable: return "无法操作此输入框"
        case .codexUnavailable: return "请聚焦本机的 Orca Codex 窗格"
        case .codexKeymap: return "清空需要 Codex 默认编辑键"
        case .codexBusy: return "请回到 Codex 草稿输入区"
        }
    }
}

@MainActor
final class FocusedInput {
    private enum Editor { case text, orcaComposer, orcaTerminal }

    private struct FieldKind: Equatable {
        let role: String
        let subrole: String?
        let webArea: AXUIElement?
        let editor: Editor
    }

    private let pid: pid_t
    private let bundleID: String
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let kind: FieldKind
    private var observer: AXObserver?
    private var onFocusChange: (() -> Void)?

    private init(pid: pid_t, bundleID: String, app: AXUIElement, window: AXUIElement, field: AXUIElement, kind: FieldKind) {
        self.pid = pid
        self.bundleID = bundleID
        self.app = app
        self.window = window
        self.field = field
        self.kind = kind
    }

    static func capture(pid: pid_t, bundleID: String?) throws -> FocusedInput {
        try checkAccess()
        guard let bundleID, allowsApplication(bundleID) else { throw ClearInputError.unsupported }
        let app = try element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute)
        guard processID(app) == pid else { throw ClearInputError.changed }
        let window = try element(app, kAXFocusedWindowAttribute)
        let field = try element(app, kAXFocusedUIElementAttribute)
        guard processID(window) == pid, processID(field) == pid,
              CFEqual(try element(field, kAXWindowAttribute), window) else { throw ClearInputError.changed }
        let kind = try validate(field: field, in: window, pid: pid, bundleID: bundleID)
        let input = FocusedInput(pid: pid, bundleID: bundleID, app: app, window: window, field: field, kind: kind)
        try input.verifyFocus()
        return input
    }

    func clear(pid: pid_t, bundleID: String?) throws {
        guard kind.editor != .orcaTerminal else { throw ClearInputError.unsupported }
        try revalidate(pid: pid, bundleID: bundleID)
        // AX writes to this object even if the app changes its keyboard responder after the final check.
        try Self.requireSuccess(AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString))
    }

    func orcaTerminalExecutable() throws -> URL? {
        guard kind.editor == .orcaTerminal else { return nil }
        // The runtime reports the active workspace for the Orca app, not a particular native window.
        guard let windows = try Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              windows.count == 1, CFEqual(windows[0], window),
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else {
            throw ClearInputError.codexUnavailable
        }
        let executable = bundle.appendingPathComponent("Contents/Resources/bin/orca")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ClearInputError.codexUnavailable
        }
        return executable
    }

    func revalidate(pid: pid_t, bundleID: String?) throws {
        guard self.pid == pid, self.bundleID == bundleID else { throw ClearInputError.changed }
        try Self.checkAccess()
        try verifyFocus()
        guard try Self.validate(field: field, in: window, pid: pid, bundleID: self.bundleID) == kind else { throw ClearInputError.changed }
        try verifyFocus()
        try Self.checkAccess()
    }

    func observeFocusChanges(_ onChange: @escaping () -> Void) throws {
        var newObserver: AXObserver?
        try Self.requireSuccess(AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<FocusedInput>.fromOpaque(context).takeUnretainedValue().onFocusChange?()
            }
        }, &newObserver))
        guard let newObserver else { throw ClearInputError.unavailable }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
            try Self.requireSuccess(AXObserverAddNotification(newObserver, app, notification as CFString, context))
        }
        // Cover the interval between initial capture and subscribing to both notifications.
        try verifyFocus()
        onFocusChange = onChange
        observer = newObserver
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
    }

    func stopObserving() {
        onFocusChange = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
        }
    }

    private func verifyFocus() throws {
        let front = try Self.element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute)
        guard Self.processID(front) == pid, CFEqual(front, app), Self.processID(window) == pid, Self.processID(field) == pid,
              CFEqual(try Self.element(app, kAXFocusedWindowAttribute), window),
              CFEqual(try Self.element(app, kAXFocusedUIElementAttribute), field),
              CFEqual(try Self.element(field, kAXWindowAttribute), window) else { throw ClearInputError.changed }
    }

    private static func checkAccess() throws {
        guard AXIsProcessTrusted() else { throw ClearInputError.permission }
        guard !IsSecureEventInputEnabled() else { throw ClearInputError.secure }
    }

    private static let excludedApplications = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm", "dev.warp.warp",
        "com.apple.textedit", "com.apple.iwork.pages", "com.microsoft.word", "org.libreoffice.script",
        "com.apple.dt.xcode", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92", "com.sublimetext",
        "com.jetbrains", "dev.zed.zed"
    ]

    private static func allowsApplication(_ id: String) -> Bool {
        let id = id.lowercased()
        return !id.isEmpty && !excludedApplications.contains { id == $0 || id.hasPrefix($0 + ".") || id.hasPrefix($0 + "-") }
    }

    private static let containers: Set<String> = [
        kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXTabGroupRole, kAXToolbarRole, kAXSheetRole,
        kAXDrawerRole, kAXLayoutAreaRole, kAXListRole, kAXRowRole, kAXCellRole, kAXTableRole, kAXOutlineRole, kAXPopoverRole
    ]

    private static let orcaID = "com.stablyai.orca"

    private static func validate(field: AXUIElement, in window: AXUIElement, pid: pid_t, bundleID: String) throws -> FieldKind {
        let orca = bundleID == orcaID
        guard let role = try attribute(field, kAXRoleAttribute) as? String,
              role == kAXTextFieldRole || (orca && role == kAXTextAreaRole),
              try attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              try attribute(field, kAXEnabledAttribute) as? Bool == true,
              try attribute(field, kAXFocusedAttribute) as? Bool == true else { throw ClearInputError.unsupported }
        let rawSubrole = try attribute(field, kAXSubroleAttribute)
        let subrole = rawSubrole as? String
        if subrole == kAXSecureTextFieldSubrole { throw ClearInputError.secure }
        if let protection = try attribute(field, NSAccessibility.Attribute.containsProtectedContent.rawValue) {
            guard let protected = protection as? Bool else { throw ClearInputError.unsupported }
            if protected { throw ClearInputError.secure }
        }
        guard rawSubrole == nil || subrole == kAXUnknownSubrole || subrole == kAXSearchFieldSubrole else {
            throw ClearInputError.unsupported
        }

        let renderer = try enclosingRenderer(of: field, in: window, orcaPID: orca ? pid : nil)
        if let renderer, renderer.inTerminal {
            guard subrole == nil || subrole == kAXUnknownSubrole, !renderer.inComposerCard,
                  try domClasses(field).contains("xterm-helper-textarea"),
                  try isWritable(field, kAXValueAttribute) else { throw ClearInputError.unsupported }
            return FieldKind(role: role, subrole: subrole, webArea: renderer.area, editor: .orcaTerminal)
        }

        guard try isWritable(field, kAXValueAttribute) else { throw ClearInputError.unsupported }
        guard let renderer else {
            guard role == kAXTextFieldRole, try attribute(window, kAXDocumentAttribute) == nil else { throw ClearInputError.unsupported }
            return FieldKind(role: role, subrole: subrole, webArea: nil, editor: .text)
        }

        let classes = try domClasses(field)
        let tiptap = classes.contains("ProseMirror") || classes.contains("tiptap")
        // NativeChatPromptEditor supplies this style even when the prompt is populated.
        let promptStyle = classes.contains("[&_p.is-editor-empty:only-child]:before:text-chat-foreground-faint")
        let marked = (tiptap && promptStyle) || (renderer.inComposerCard && (role == kAXTextFieldRole || tiptap))
        guard !hasEditorClasses(classes, allowProseMirror: marked),
              subrole == nil || subrole == kAXUnknownSubrole,
              try isWritable(field, kAXSelectedTextRangeAttribute),
              let length = try attribute(field, kAXNumberOfCharactersAttribute) as? Int, length >= 0 else {
            throw ClearInputError.unsupported
        }
        if !marked {
            // Chromium also exposes atomic form fields without DOM IDs or classes. An unmarked
            // editable document can have text children or a text-area role; keep it out of this path.
            var children: CFIndex = 0
            guard role == kAXTextFieldRole,
                  AXUIElementGetAttributeValueCount(field, kAXChildrenAttribute as CFString, &children) == .success,
                  children == 0 else { throw ClearInputError.unsupported }
        }
        return FieldKind(role: role, subrole: subrole, webArea: renderer.area, editor: marked ? .orcaComposer : .text)
    }

    private static func enclosingRenderer(of field: AXUIElement, in window: AXUIElement, orcaPID: pid_t?) throws
        -> (area: AXUIElement, inComposerCard: Bool, inTerminal: Bool)? {
        var webArea: AXUIElement?
        var inComposerCard = false
        var inTerminal = false
        var pageContainers: [AXUIElement] = []
        var ancestor = field
        for _ in 0..<48 {
            ancestor = try element(ancestor, kAXParentAttribute)
            if CFEqual(ancestor, window) { return webArea.map { ($0, inComposerCard, inTerminal) } }
            guard let role = try attribute(ancestor, kAXRoleAttribute) as? String else { throw ClearInputError.unsupported }
            if role == "AXWebArea" {
                guard let orcaPID, webArea == nil, processID(ancestor) == orcaPID,
                      let app = NSRunningApplication(processIdentifier: orcaPID), app.bundleIdentifier == orcaID,
                      let bundle = app.bundleURL else { throw ClearInputError.unsupported }
                let renderer = bundle.appendingPathComponent("Contents/Resources/app.asar/out/renderer/index.html")
                guard try isChromiumDocument(ancestor),
                      isRendererURL(try attribute(ancestor, kAXURLAttribute), expected: renderer) else { throw ClearInputError.unsupported }
                // Electron can advertise AXDocument and return an empty string for its main window.
                if let document = try attribute(window, kAXDocumentAttribute), (document as? String) != "",
                   !isRendererURL(document, expected: renderer) {
                    throw ClearInputError.unsupported
                }
                var hasTerminalClasses = false
                for container in pageContainers {
                    // Chromium exposes a presentational iframe's document as AXGroup.
                    guard processID(container) == orcaPID, try !isChromiumDocument(container) else { throw ClearInputError.unsupported }
                    let classes = try domClasses(container)
                    guard !hasEditorClasses(classes, allowTerminal: true) else { throw ClearInputError.unsupported }
                    if classes.contains(where: isTerminalClass) { hasTerminalClasses = true }
                    if classes.contains("xterm") { inTerminal = true }
                    if classes.contains("native-chat-composer-card") { inComposerCard = true }
                }
                if hasTerminalClasses && !inTerminal { throw ClearInputError.unsupported }
                webArea = ancestor
            } else if !containers.contains(role) {
                throw ClearInputError.unsupported
            } else if orcaPID != nil, webArea == nil {
                pageContainers.append(ancestor)
            }
        }
        throw ClearInputError.unsupported
    }

    private static func isChromiumDocument(_ element: AXUIElement) throws -> Bool {
        // Chromium advertises this parameterized attribute on platform documents, including a flattened
        // iframe. Inspect capabilities only; no text markers or document contents are requested.
        var names: CFArray?
        try requireSuccess(AXUIElementCopyParameterizedAttributeNames(element, &names))
        guard let names = names as? [String] else { throw ClearInputError.unsupported }
        return names.contains(kAXIndexForTextMarkerParameterizedAttribute)
    }

    private static func isRendererURL(_ value: CFTypeRef?, expected: URL) -> Bool {
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        guard let url, url.isFileURL, url.user == nil, url.password == nil, url.port == nil,
              (url.host ?? "").isEmpty || url.host?.lowercased() == "localhost" else { return false }
        // Compare the path inside this running copy of Orca. Renderer routes may have a query or fragment.
        return URL(fileURLWithPath: url.path).standardizedFileURL.resolvingSymlinksInPath().path
            == expected.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func domClasses(_ element: AXUIElement) throws -> [String] {
        guard let value = try attribute(element, "AXDOMClassList") else { return [] }
        guard let classes = value as? [String] else { throw ClearInputError.unsupported }
        return classes
    }

    private static func isTerminalClass(_ name: String) -> Bool {
        name == "xterm" || name.hasPrefix("xterm-")
    }

    private static func hasEditorClasses(
        _ classes: [String], allowProseMirror: Bool = false, allowTerminal: Bool = false
    ) -> Bool {
        classes.contains { name in
            (!allowTerminal && isTerminalClass(name)) || name.hasPrefix("monaco-")
                || name == "inputarea" || name == "native-edit-context" || name == "cm-editor" || name == "cm-content"
                || name == "CodeMirror" || name.hasPrefix("rich-markdown-editor-")
                || (!allowProseMirror && (name == "ProseMirror" || name == "tiptap"))
        }
    }

    private static func isWritable(_ element: AXUIElement, _ key: String) throws -> Bool {
        var writable = DarwinBoolean(false)
        try requireSuccess(AXUIElementIsAttributeSettable(element, key as CFString, &writable))
        return writable.boolValue
    }

    private static func processID(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private static func element(_ source: AXUIElement, _ key: String) throws -> AXUIElement {
        guard let value = try attribute(source, key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw ClearInputError.unavailable
        }
        return value as! AXUIElement
    }

    private static func attribute(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        if status == .noValue || status == .attributeUnsupported { return nil }
        try requireSuccess(status)
        return value
    }

    private static func requireSuccess(_ status: AXError) throws {
        switch status {
        case .success: return
        case .apiDisabled: throw ClearInputError.permission
        case .invalidUIElement: throw ClearInputError.changed
        default: throw ClearInputError.unavailable
        }
    }
}

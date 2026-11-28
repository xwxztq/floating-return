import AppKit

/// 浮动回车的模态提示：「识别语音工具」「选取识别结果」「回车权限」。
///
/// 这里只负责呈现并交回用户的选择。开始识别、保存来源、请求权限、打开系统设置和
/// 重新打开应用都由调用方决定，按钮顺序与返回值沿用控制器原有的判断。
@MainActor
enum AppPrompts {
    /// 「识别语音工具」。「开始识别」返回 `.alertFirstButtonReturn`，「取消」返回 `.alertSecondButtonReturn`。
    static func confirmVoiceLearning(seconds: Int = 30) -> NSApplication.ModalResponse {
        run(voiceLearningAlert(seconds: seconds))
    }

    /// 「选取识别结果」。返回选中项在 `names` 里的下标；取消或没有候选时返回 nil。
    static func chooseVoiceSource(names: [String]) -> Int? {
        guard !names.isEmpty else { return nil }
        let (alert, picker) = voiceSourceAlert(names: names)
        guard run(alert) == .alertFirstButtonReturn, names.indices.contains(picker.indexOfSelectedItem) else { return nil }
        return picker.indexOfSelectedItem
    }

    /// 「回车权限」。
    /// - 辅助功能尚未开启：「打开系统设置」为第一按钮，「重新打开应用」为第二，「取消」为第三。
    /// - 辅助功能已开启但本次运行仍不能发送按键：「重新打开应用」为第一按钮，「取消」为第二。
    static func returnPermission(accessibilityTrusted: Bool) -> NSApplication.ModalResponse {
        run(returnPermissionAlert(accessibilityTrusted: accessibilityTrusted))
    }

    /// 只有「好」的说明。
    static func notice(_ title: String, _ message: String) {
        run(noticeAlert(title, message))
    }

    // MARK: - 组装

    static func voiceLearningAlert(seconds: Int = 30) -> NSAlert {
        let alert = makeAlert(symbol: "waveform", title: "识别语音工具",
                              message: "让浮动回车认出你的语音工具，之后在它结束录音时显示回车键。")
        alert.accessoryView = StepsView(steps: [
            "点「开始识别」。",
            "\(seconds) 秒内用你的语音工具说一句话，再结束录音。",
            "到菜单栏的「语音来源」查看识别结果。",
        ])
        alert.addButton(withTitle: "开始识别")
        addCancelButton(to: alert)
        return alert
    }

    static func voiceSourceAlert(names: [String]) -> (alert: NSAlert, picker: NSPopUpButton) {
        let alert = makeAlert(symbol: "waveform", title: "选择语音来源",
                              message: "选中的进程结束录音后，浮动回车会在鼠标旁显示回车键。多个应用共用这个进程时，它们的录音也会触发。")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: StepsView.width, height: 28))
        let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        // NSPopUpButton 会合并同名项，重名的进程按出现顺序编号。
        for (index, name) in names.enumerated() {
            picker.addItem(withTitle: counts[name] == 1 ? name : "\(name)（\(index + 1)）")
        }
        picker.setAccessibilityLabel("语音来源")
        alert.accessoryView = picker
        alert.addButton(withTitle: "使用此来源")
        addCancelButton(to: alert)
        return (alert, picker)
    }

    static func returnPermissionAlert(accessibilityTrusted: Bool) -> NSAlert {
        if accessibilityTrusted {
            let alert = makeAlert(symbol: "accessibility", title: "重新打开浮动回车",
                                  message: "辅助功能已开启，但这次运行还不能发送按键。重新打开后，系统会重新检查授权。")
            alert.addButton(withTitle: "重新打开应用")
            addCancelButton(to: alert)
            return alert
        }

        let alert = makeAlert(symbol: "accessibility", title: "允许浮动回车操作输入框",
                              message: "开启后，浮动回车可以把回车送到原输入位置，也可以核对并清空你确认的输入框。")
        alert.accessoryView = StepsView(steps: [
            "点「打开系统设置」，进入「隐私与安全性」里的「辅助功能」或「无障碍」。",
            "在列表中允许当前这份「浮动回车」。",
            "仍显示「需授权」时，回到这里选「重新打开应用」。",
        ])
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "重新打开应用")
        addCancelButton(to: alert)
        return alert
    }

    static func noticeAlert(_ title: String, _ message: String) -> NSAlert {
        let alert = makeAlert(symbol: "info.circle", title: title, message: message)
        alert.addButton(withTitle: "好")
        return alert
    }

    // MARK: - 呈现

    @discardableResult
    private static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        // 菜单栏应用平时不在前台：先激活让对话框拿到键盘，结束后把前台还给原来的应用。
        NSApp.activate()
        let response = alert.runModal()
        NSApp.deactivate()
        return response
    }

    private static func makeAlert(symbol: String, title: String, message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let icon = icon(symbol: symbol) { alert.icon = icon }
        return alert
    }

    private static func addCancelButton(to alert: NSAlert) {
        // 应用没有本地化资源，系统认不出「取消」，Esc 需要自己指定。
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
    }

    /// 应用没有自己的图标，用强调色的系统符号给每类对话框一个可辨认的标识。
    private static func icon(symbol name: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 38, weight: .medium)
                .applying(.init(paletteColors: [.controlAccentColor]))) else { return nil }
        let size = NSSize(width: 64, height: 64)
        return NSImage(size: size, flipped: false) { rect in
            let glyph = symbol.size
            symbol.draw(in: NSRect(x: rect.midX - glyph.width / 2, y: rect.midY - glyph.height / 2,
                                   width: glyph.width, height: glyph.height))
            return true
        }
    }
}

/// 对话框里的编号步骤。按固定宽度手动排版，NSAlert 直接采用它的 frame。
private final class StepsView: NSView {
    static let width: CGFloat = 272

    override var isFlipped: Bool { true }

    init(steps: [String]) {
        super.init(frame: .zero)
        let badge: CGFloat = 16
        let spacing: CGFloat = 8
        let textX = badge + 8
        var y: CGFloat = 2

        for (index, step) in steps.enumerated() {
            let label = NSTextField(wrappingLabelWithString: step)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .labelColor
            label.isSelectable = false
            label.setAccessibilityLabel("第 \(index + 1) 步，\(step)")
            let textWidth = Self.width - textX
            let height = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 400)).height ?? 16
            label.frame = NSRect(x: textX, y: y, width: textWidth, height: height.rounded(.up))
            addSubview(label)

            if let image = NSImage(systemSymbolName: "\(index + 1).circle.fill", accessibilityDescription: nil) {
                let number = NSImageView(image: image)
                number.symbolConfiguration = .init(pointSize: 13, weight: .regular)
                number.contentTintColor = .secondaryLabelColor
                number.frame = NSRect(x: 0, y: y - 0.5, width: badge, height: badge)
                number.setAccessibilityElement(false)
                addSubview(number)
            }
            y = label.frame.maxY + spacing
        }
        frame = NSRect(x: 0, y: 0, width: Self.width, height: y - spacing + 2)
    }

    required init?(coder: NSCoder) { nil }
}

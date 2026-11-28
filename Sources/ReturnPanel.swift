import AppKit
import QuartzCore

/// 鼠标旁的浮动键：一整片「回车」，以及配置后挂在右下角的「清空」。
///
/// 没有统一的底板，每一片各是一个紧贴内容的非激活面板。`ReturnPanel` 自己是上面那一片
/// （回车、需授权，确认时换成提示），下排的键和说明文字各占一个附属面板。片与片之间、
/// 「清空」左边的空处没有窗口，点击会落到背后的应用。
///
/// 面板只负责呈现和命中。回车投递、权限判定、清空的定位与确认都留在持有
/// target/action 的控制器里；每一片都不会成为 key/main 窗口，也不会激活应用。
@MainActor
final class ReturnPanel: NSPanel {
    /// 仅含回车键时的尺寸，`origin(near:in:)` 以它为准。
    private static let size = PanelGeometry.size(ofSlots: [PanelGeometry.slabHeight])

    private enum Mode { case keys, permission, confirmingClear, clearUnavailable }

    /// 版式切换时要在屏幕上保持不动的位置：用户刚点过的那一排。
    private enum Role { case returnSlot, clearSlot }

    /// 自上而下的一排。`slab` 是本面板，`chips` 是下排的键，`note` 是说明文字。
    private enum Row { case slab, chips, note }

    private struct Slot {
        let row: Row
        let height: CGFloat
    }

    private let surface = PieceSurface(radius: PanelGeometry.slabRadius, glass: false)
    private let returnKey = PanelKey(look: .returnReady)
    private let clearPrompt = PanelLabels.clearPrompt()
    /// 下排贴右的键：平时是「清空」，确认时在原地换成「取消」。
    private let trailingKey = PanelKey(look: .clear)
    private let confirmKey = PanelKey(look: .confirm)
    private let permissionHint = PanelLabels.permissionHint()
    private let clearMessage = PanelLabels.message()

    private let trailingPiece: SatellitePanel
    private let confirmPiece: SatellitePanel
    private let notePiece: SatellitePanel

    private var mode = Mode.keys
    private var slots: [Slot] = []
    /// 各片合起来的外接矩形（屏幕坐标）。片的位置都由它和 `slots` 推出。
    private var groupFrame = NSRect(origin: .zero, size: ReturnPanel.size)
    private var needsPermission = false
    private var hasClearKey = false
    private var visibleFrame: NSRect?
    private var confirmationShownAt: TimeInterval = 0

    private weak var clearTarget: AnyObject?
    private var clearAction: Selector?
    private var cancelAction: Selector?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(target: AnyObject, action: Selector) {
        let chip = NSSize(width: PanelGeometry.trailingChipWidth, height: PanelGeometry.chipHeight)
        trailingPiece = SatellitePanel(title: "浮动回车：清空",
                                       surface: PieceSurface(radius: PanelGeometry.chipRadius, glass: true), size: chip)
        confirmPiece = SatellitePanel(title: "浮动回车：确认清空",
                                      surface: PieceSurface(radius: PanelGeometry.chipRadius, glass: false),
                                      size: NSSize(width: PanelGeometry.leadingChipWidth, height: PanelGeometry.chipHeight))
        notePiece = SatellitePanel(title: "浮动回车：说明",
                                   surface: PieceSurface(radius: PanelGeometry.noteRadius, glass: true),
                                   size: NSSize(width: PanelGeometry.width, height: PanelGeometry.chipHeight))

        let bounds = NSRect(origin: .zero, size: Self.size)
        // .nonactivatingPanel 必须在创建时给出，窗口服务器只在这时记下「点击不激活」。
        super.init(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        configureAsFloatingPiece(title: "浮动回车")

        surface.frame = bounds
        contentView = surface

        returnKey.target = target
        returnKey.action = action
        trailingKey.target = self
        trailingKey.action = #selector(trailingPressed(_:))
        confirmKey.target = self
        confirmKey.action = #selector(clearPressed(_:))

        surface.fill(with: returnKey)
        surface.addContent(clearPrompt)
        trailingPiece.surface.fill(with: trailingKey)
        confirmPiece.surface.fill(with: confirmKey)
        notePiece.surface.addContent(permissionHint)
        notePiece.surface.addContent(clearMessage)

        install(keySlots(), in: groupFrame)
    }

    // MARK: - 控制器调用的入口

    /// 接上「清空」。`clear` 由「清空」和「确认清空」共用，`cancel` 由「取消」触发。
    /// 不调用时只有回车那一片。
    func configureClearActions(target: AnyObject, clear: Selector, cancel: Selector) {
        clearTarget = target
        clearAction = clear
        cancelAction = cancel
        hasClearKey = true
        if mode == .keys { transition(to: .keys, anchoring: .returnSlot) }
    }

    /// 在指针旁以正常模式显示。还开着且指针就在某一片上时就地还原，不挪动位置。
    func showNearPointer() {
        let pointer = NSEvent.mouseLocation
        if isVisible, visiblePieces.contains(where: { $0.frame.contains(pointer) }) {
            needsPermission = false
            for piece in visiblePieces { piece.alphaValue = 1 }
            transition(to: .keys, anchoring: hasClearKey ? .clearSlot : .returnSlot)
            return
        }
        let screens = NSScreen.screens
        guard let index = PanelGeometry.screenIndex(containing: pointer, among: screens.map(\.frame)) else { return }
        show(near: pointer, in: screens[index].visibleFrame)
    }

    /// `showNearPointer()` 的定位与显示部分，指针和可用区域由调用方给出。
    func show(near pointer: NSPoint, in visibleFrame: NSRect) {
        self.visibleFrame = visibleFrame
        needsPermission = false
        mode = .keys
        let slots = keySlots()
        let size = PanelGeometry.size(ofSlots: slots.map(\.height))
        let origin = PanelGeometry.origin(near: pointer, in: visibleFrame, size: size)
        install(slots, in: NSRect(x: origin.x.rounded(), y: origin.y.rounded(), width: size.width, height: size.height))

        let pieces = [self] + activeSatellites
        for piece in pieces {
            piece.alphaValue = 0
            piece.orderFrontRegardless()
            piece.invalidateShadow()
        }
        syncHover()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            for piece in pieces { piece.animator().alphaValue = 1 }
        }
    }

    /// 回车没有发出去：回车那一片换成「需授权」，并就地说明从菜单栏开通。
    func showPermissionNeeded() {
        needsPermission = true
        transition(to: .permission, anchoring: .returnSlot)
        returnKey.nudge()
        announce("回车未发送。请从菜单栏的浮动回车打开「回车权限…」。")
    }

    /// 进入就地确认：上面那一片换成提示，「取消」落在刚才「清空」的位置，
    /// 「确认清空」出现在它左边原本没有窗口的地方。
    func showClearConfirmation(prompt: String = "清空当前输入框？") {
        guard hasClearKey else { return }
        clearPrompt.stringValue = prompt
        confirmationShownAt = ProcessInfo.processInfo.systemUptime
        transition(to: .confirmingClear, anchoring: .clearSlot)
        announce(prompt + "可选确认清空或取消。")
    }

    /// 清空不可用：清空键变灰，并在它旁边显示原因。回车键照常可用。
    func showClearUnavailable(_ message: String) {
        guard hasClearKey else { return }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        clearMessage.stringValue = text.isEmpty ? "这里无法清空" : text
        transition(to: .clearUnavailable, anchoring: .clearSlot)
        trailingKey.nudge()
        announce(clearMessage.stringValue)
    }

    static func origin(near pointer: NSPoint, in visibleFrame: NSRect) -> NSPoint {
        PanelGeometry.origin(near: pointer, in: visibleFrame, size: size)
    }

    // MARK: - 整组收起

    /// 控制器只认这一片的 `isVisible` 和 `orderOut`，其余各片跟着它一起收起。
    override func orderOut(_ sender: Any?) {
        for piece in satellites { piece.orderOut(sender) }
        super.orderOut(sender)
    }

    override func close() {
        for piece in satellites { piece.orderOut(nil) }
        super.close()
    }

    // MARK: - 点击

    @objc private func trailingPressed(_ sender: Any?) {
        if trailingKey.look == .cancel {
            cancelPressed(sender)
        } else {
            clearPressed(sender)
        }
    }

    @objc private func clearPressed(_ sender: Any?) {
        guard !continuesEarlierClick, let clearTarget, let clearAction else { return }
        NSApp.sendAction(clearAction, to: clearTarget, from: sender)
    }

    private func cancelPressed(_ sender: Any?) {
        guard !continuesEarlierClick else { return }
        transition(to: .keys, anchoring: .clearSlot)
        guard let clearTarget, let cancelAction else { return }
        NSApp.sendAction(cancelAction, to: clearTarget, from: sender)
    }

    /// 确认刚出现时，属于同一串连击的点击不算数：双击「清空」只会停在确认态。
    private var continuesEarlierClick: Bool {
        guard mode == .confirmingClear, let event = NSApp.currentEvent,
              event.type == .leftMouseUp || event.type == .leftMouseDown, event.clickCount > 1 else { return false }
        return event.timestamp - confirmationShownAt < NSEvent.doubleClickInterval
    }

    // MARK: - 版式

    private var satellites: [SatellitePanel] { [trailingPiece, confirmPiece, notePiece] }

    /// 当前版式里要露出的附属片。
    private var activeSatellites: [SatellitePanel] {
        var active: [SatellitePanel] = []
        if slots.contains(where: { $0.row == .chips }) {
            active.append(trailingPiece)
            if mode == .confirmingClear { active.append(confirmPiece) }
        }
        if slots.contains(where: { $0.row == .note }) { active.append(notePiece) }
        return active
    }

    private var visiblePieces: [NSPanel] {
        ([self] + satellites).filter(\.isVisible)
    }

    private func keySlots() -> [Slot] {
        var slots = [Slot(row: .slab, height: PanelGeometry.slabHeight)]
        if hasClearKey { slots.append(Slot(row: .chips, height: PanelGeometry.chipHeight)) }
        return slots
    }

    /// 每种模式的候选版式，靠前的优先；放不进屏幕时换下一个。
    private func arrangements(for mode: Mode) -> [[Slot]] {
        let keys = keySlots()
        switch mode {
        case .keys, .confirmingClear:
            // 确认时占位不变：提示换进上面那一片，「确认清空」填进「取消」左边的空处。
            return [keys]
        case .permission:
            // 说明紧贴回车那一片：先放在它下面，下方没有空间时放到上面。
            let hint = Slot(row: .note, height: noteHeight(for: permissionHint))
            return [[keys[0], hint] + keys.dropFirst(), [hint] + keys]
        case .clearUnavailable:
            let message = Slot(row: .note, height: noteHeight(for: clearMessage))
            return [keys + [message], [keys[0], message] + keys.dropFirst()]
        }
    }

    private func noteHeight(for label: NSView) -> CGFloat {
        PanelLabels.height(of: label) + 2 * PanelGeometry.notePadding
    }

    private func transition(to newMode: Mode, anchoring role: Role) {
        let anchorRow: Row = role == .returnSlot ? .slab : .chips
        let heights = slots.map(\.height)
        let anchorIndex = slots.firstIndex { $0.row == anchorRow } ?? 0
        let anchorTop = groupFrame.maxY - PanelGeometry.top(ofSlot: anchorIndex, in: heights)

        mode = newMode
        let candidates = arrangements(for: newMode).map { slots in
            (slots: slots, frame: PanelGeometry.frame(ofSlots: slots.map(\.height),
                                                      anchor: slots.firstIndex { $0.row == anchorRow } ?? 0,
                                                      anchorTop: anchorTop, x: groupFrame.minX))
        }
        let bounds = (visibleFrame ?? screen?.visibleFrame)?
            .insetBy(dx: PanelGeometry.screenMargin, dy: PanelGeometry.screenMargin)
        var chosen = candidates[0]
        if let bounds {
            if let fitting = candidates.first(where: { PanelGeometry.fitsVertically($0.frame, in: bounds) }) {
                chosen = fitting
            } else {
                chosen.frame = PanelGeometry.clamped(chosen.frame, to: bounds)
            }
        }

        install(chosen.slots, in: chosen.frame)
        syncHover()
    }

    /// 按版式摆好每一片的内容和位置。本面板已显示时，顺带露出或收起附属片。
    private func install(_ slots: [Slot], in group: NSRect) {
        self.slots = slots
        groupFrame = group

        let confirming = mode == .confirmingClear
        returnKey.look = needsPermission ? .returnLocked : .returnReady
        returnKey.isHidden = confirming
        clearPrompt.isHidden = !confirming
        surface.isGlass = confirming
        trailingKey.look = confirming ? .cancel : mode == .clearUnavailable ? .clearUnavailable : .clear
        permissionHint.isHidden = mode != .permission
        clearMessage.isHidden = mode != .clearUnavailable

        let inset = PanelGeometry.textInset
        let textWidth = PanelGeometry.width - 2 * inset
        let heights = slots.map(\.height)
        for (index, slot) in slots.enumerated() {
            let row = PanelGeometry.slot(index, of: heights, in: group)
            switch slot.row {
            case .slab:
                setFrame(row, display: true)
                let height = min(slot.height - 2 * inset, PanelLabels.height(of: clearPrompt))
                clearPrompt.frame = NSRect(x: inset, y: ((slot.height - height) / 2).rounded(),
                                           width: textWidth, height: height)
            case .chips:
                trailingPiece.setFrame(PanelGeometry.trailingChip(in: row), display: true)
                confirmPiece.setFrame(PanelGeometry.leadingChip(in: row), display: true)
            case .note:
                notePiece.setFrame(row, display: true)
                for label in [permissionHint, clearMessage] as [NSView] {
                    label.frame = NSRect(x: inset, y: PanelGeometry.notePadding, width: textWidth,
                                         height: slot.height - 2 * PanelGeometry.notePadding)
                }
            }
        }
        for key in [returnKey, trailingKey, confirmKey] { key.resetInteraction() }

        let active = activeSatellites
        for piece in satellites {
            if isVisible, active.contains(where: { $0 === piece }) {
                if !piece.isVisible { piece.alphaValue = 1 }
                piece.orderFrontRegardless()
            } else {
                piece.orderOut(nil)
            }
        }
        for piece in visiblePieces {
            piece.displayIfNeeded()
            piece.invalidateShadow()
        }
    }

    private func syncHover() {
        for key in [returnKey, trailingKey, confirmKey] { key.syncHover() }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

// MARK: - 附属片

/// 下排的键和说明文字各自的面板。位置和显隐都由 `ReturnPanel` 决定。
private final class SatellitePanel: NSPanel {
    let surface: PieceSurface

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(title: String, surface: PieceSurface, size: NSSize) {
        self.surface = surface
        let bounds = NSRect(origin: .zero, size: size)
        super.init(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        configureAsFloatingPiece(title: title)
        surface.frame = bounds
        contentView = surface
    }
}

private extension NSPanel {
    /// 每一片共用的窗口设定：透明底、系统阴影、浮在所有空间之上，点击不激活应用。
    func configureAsFloatingPiece(title: String) {
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        level = .floating
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.title = title
    }
}

// MARK: - 几何

/// 各片的尺寸与定位规则。全部是纯函数，便于脱离屏幕验证。
///
/// 一组由自上而下的几排组成，排与排之间留 `gap`。屏幕坐标自下而上，排的序号自上而下。
enum PanelGeometry {
    static let width: CGFloat = 136
    static let gap: CGFloat = 6
    /// 上面那一片：回车、需授权，或确认时的提示。
    static let slabHeight: CGFloat = 52
    static let slabRadius: CGFloat = 15
    /// 下排的键。「清空」和「取消」贴右，「确认清空」贴左。
    static let chipHeight: CGFloat = 28
    static let chipRadius: CGFloat = 14
    static let trailingChipWidth: CGFloat = 62
    static let leadingChipWidth: CGFloat = 68
    /// 说明文字那一片的圆角，以及文字到片边缘的距离。
    static let noteRadius: CGFloat = 12
    static let notePadding: CGFloat = 7
    static let textInset: CGFloat = 8
    static let screenMargin: CGFloat = 8
    static let pointerGap: CGFloat = 12

    static func size(ofSlots heights: [CGFloat]) -> NSSize {
        let gaps = gap * CGFloat(max(0, heights.count - 1))
        return NSSize(width: width, height: heights.reduce(0, +) + gaps)
    }

    /// 第 `index` 排的上沿到整组上沿的距离。
    static func top(ofSlot index: Int, in heights: [CGFloat]) -> CGFloat {
        heights.prefix(index).reduce(0, +) + gap * CGFloat(index)
    }

    /// 第 `index` 排在屏幕上的矩形，`group` 是整组的外接矩形。
    static func slot(_ index: Int, of heights: [CGFloat], in group: NSRect) -> NSRect {
        NSRect(x: group.minX, y: group.maxY - top(ofSlot: index, in: heights) - heights[index],
               width: group.width, height: heights[index])
    }

    /// 下排贴右的键：「清空」，确认时是「取消」。
    static func trailingChip(in row: NSRect) -> NSRect {
        NSRect(x: row.maxX - trailingChipWidth, y: row.minY, width: trailingChipWidth, height: row.height)
    }

    /// 下排贴左的「确认清空」。与贴右的键之间正好隔一个 `gap`。
    static func leadingChip(in row: NSRect) -> NSRect {
        NSRect(x: row.minX, y: row.minY, width: leadingChipWidth, height: row.height)
    }

    /// 整组放在指针右下方；右侧或下方放不下时换到另一侧，并始终留在可用区域内。
    static func origin(near pointer: NSPoint, in visibleFrame: NSRect, size: NSSize) -> NSPoint {
        let bounds = visibleFrame.insetBy(dx: screenMargin, dy: screenMargin)
        let right = pointer.x + pointerGap
        let below = pointer.y - pointerGap - size.height
        let x = right + size.width <= bounds.maxX ? right : pointer.x - pointerGap - size.width
        let y = below >= bounds.minY ? below : pointer.y + pointerGap

        return NSPoint(
            x: max(bounds.minX, min(x, bounds.maxX - size.width)),
            y: max(bounds.minY, min(y, bounds.maxY - size.height))
        )
    }

    /// 指针所在的屏幕。指针贴着屏幕上沿或右沿时坐标会落在 frame 的开边界上，
    /// 这时取最近的屏幕，而不是退回当前主屏。
    static func screenIndex(containing point: NSPoint, among frames: [NSRect]) -> Int? {
        if let index = frames.firstIndex(where: { $0.contains(point) }) { return index }
        func distance(to frame: NSRect) -> CGFloat {
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return dx * dx + dy * dy
        }
        return frames.indices.min { distance(to: frames[$0]) < distance(to: frames[$1]) }
    }

    /// 让第 `anchor` 排的上沿停在屏幕坐标 `anchorTop` 处的整组外接矩形。
    static func frame(ofSlots heights: [CGFloat], anchor: Int, anchorTop: CGFloat, x: CGFloat) -> NSRect {
        let size = size(ofSlots: heights)
        let maxY = anchorTop + top(ofSlot: anchor, in: heights)
        return NSRect(x: x, y: maxY - size.height, width: size.width, height: size.height)
    }

    static func fitsVertically(_ frame: NSRect, in bounds: NSRect) -> Bool {
        frame.minY >= bounds.minY && frame.maxY <= bounds.maxY
    }

    static func clamped(_ frame: NSRect, to bounds: NSRect) -> NSRect {
        var frame = frame
        frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
        frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
        return frame
    }
}

// MARK: - 片的底面

/// 一片的内容视图。`isGlass` 时铺圆角毛玻璃和发丝描边；否则透明，形状由里面的键自己画。
/// 坐标自上而下。
private final class PieceSurface: NSView {
    var isGlass: Bool {
        didSet {
            material.isHidden = !isGlass
            outline.isHidden = !isGlass
        }
    }

    private let radius: CGFloat
    private let material = NSVisualEffectView()
    private let outline: PanelOutlineView
    private var maskSize = NSSize.zero

    override var isFlipped: Bool { true }

    init(radius: CGFloat, glass: Bool) {
        self.radius = radius
        isGlass = glass
        outline = PanelOutlineView(radius: radius)
        super.init(frame: .zero)
        wantsLayer = true

        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        for view in [material, outline] as [NSView] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            view.isHidden = !glass
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { nil }

    /// 放在毛玻璃之上、描边之下。
    func addContent(_ view: NSView) {
        addSubview(view, positioned: .below, relativeTo: outline)
    }

    /// 让一个键铺满整片。
    func fill(with key: NSView) {
        key.frame = bounds
        key.autoresizingMask = [.width, .height]
        addContent(key)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize != maskSize, newSize.width > 0, newSize.height > 0 else { return }
        maskSize = newSize
        // 按实际尺寸出遮罩。胶囊形的键高度正好是两个圆角，九宫格拉伸留不出中段。
        let radius = min(radius, newSize.height / 2)
        material.maskImage = NSImage(size: newSize, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }
}

/// 毛玻璃片的发丝描边：深色背景上阴影不可见，靠它保住轮廓。
private final class PanelOutlineView: NSView {
    private let radius: CGFloat

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let radius = min(radius, bounds.height / 2) - 0.5
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        (highContrast ? NSColor.labelColor.withAlphaComponent(0.7) : PanelPalette.outline).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

// MARK: - 键

/// 一片上的键，铺满所在的面板。外观随 `look` 切换；悬停和按下自行绘制，
/// 点击仍走 NSButton 的 target/action。
private final class PanelKey: NSButton {
    enum Look {
        case returnReady, returnLocked, clear, clearUnavailable, cancel, confirm
    }

    var look: Look {
        didSet {
            guard look != oldValue else { return }
            applyLook()
        }
    }

    /// 图标和文字单独一层，`nudge()` 只晃它，键的轮廓留在原地。
    private let content = PanelKeyContent()
    private var hoverArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            if isHovered != oldValue { needsDisplay = true }
        }
    }

    init(look: Look) {
        self.look = look
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .noImage
        focusRingType = .none
        refusesFirstResponder = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        applyLook()
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { false }
    override var allowsVibrancy: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func applyLook() {
        title = look.title
        toolTip = look.toolTip
        // NSButton 的无障碍元素是它的 cell，两处都写，旁白读到的才是这里的名称。
        for element in [self, cell] as [NSAccessibilityProtocol?] {
            element?.setAccessibilityLabel(look.accessibilityLabel)
            element?.setAccessibilityHelp(look.accessibilityHelp)
        }
        content.look = look
        needsDisplay = true
    }

    /// 版式切换后清掉上一格留下的按下状态。
    func resetInteraction() {
        if isHighlighted { highlight(false) }
    }

    /// 图标和文字左右轻晃一下，表示这次点击没有生效。
    func nudge() {
        guard let layer = content.layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, -4, 4, -3, 3, -1.5, 1.5, 0]
        animation.duration = 0.32
        animation.isAdditive = true
        layer.add(animation, forKey: "nudge")
    }

    // MARK: 悬停与按下

    /// 按指针的实际位置重建跟踪区。键在指针下出现或移动时，不必等下一次进出事件。
    func syncHover() {
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }

        var inside = false
        if let window, window.isVisible, !isHiddenOrHasHiddenAncestor {
            inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if inside { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        isHovered = inside
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        let pressed = isHighlighted

        switch look {
        case .returnReady:
            let accent = NSColor.controlAccentColor
            let face = pressed ? accent.mixed(with: .black, 0.14) : isHovered ? accent.mixed(with: .white, 0.12) : accent
            drawSolid(top: face.mixed(with: .white, 0.09), bottom: face.mixed(with: .black, 0.05),
                      edge: face.mixed(with: .black, 0.4).withAlphaComponent(0.55),
                      sheen: pressed ? 0 : 0.34, radius: PanelGeometry.slabRadius)
        case .returnLocked:
            let warning = NSColor.systemOrange
            let base = PanelPalette.keyBase.mixed(with: warning, 0.18)
            let face = pressed ? base.mixed(with: .black, 0.08) : isHovered ? base.mixed(with: warning, 0.08) : base
            drawSolid(top: face, bottom: face, edge: PanelPalette.keyBase.mixed(with: warning, 0.62),
                      sheen: 0, radius: PanelGeometry.slabRadius)
        case .clear, .cancel:
            // 底面是所在片的毛玻璃，这里只叠悬停和按下的一层。
            drawTint(NSColor.labelColor.withAlphaComponent(pressed ? 0.16 : isHovered ? 0.08 : 0))
        case .clearUnavailable:
            drawTint(NSColor.labelColor.withAlphaComponent(pressed ? 0.08 : isHovered ? 0.04 : 0))
        case .confirm:
            let red = PanelPalette.confirm
            let face = pressed ? red.mixed(with: .black, 0.16) : isHovered ? red.mixed(with: .white, 0.12) : red
            drawSolid(top: face, bottom: face, edge: face.mixed(with: .black, 0.4).withAlphaComponent(0.5),
                      sheen: 0, radius: PanelGeometry.chipRadius)
        }
    }

    /// 屏幕上的一个物理像素。
    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    /// 不透明的一片：自上而下的平缓过渡，一圈贴边的暗线，可选一道上缘的亮线。没有厚度。
    private func drawSolid(top: NSColor, bottom: NSColor, edge: NSColor, sheen: CGFloat, radius: CGFloat) {
        let radius = min(radius, bounds.height / 2)
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: isFlipped ? 90 : -90)

        let line = hairline
        func stroke(_ color: NSColor, inset: CGFloat) {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                                    xRadius: radius - inset, yRadius: radius - inset)
            color.setStroke()
            ring.lineWidth = line
            ring.stroke()
        }
        if sheen > 0 {
            NSGraphicsContext.saveGraphicsState()
            let band = NSRect(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY - radius,
                              width: bounds.width, height: radius)
            NSBezierPath(rect: band).addClip()
            stroke(NSColor.white.withAlphaComponent(sheen), inset: line * 1.5)
            NSGraphicsContext.restoreGraphicsState()
        }
        stroke(edge, inset: line / 2)
    }

    private func drawTint(_ color: NSColor) {
        guard color.alphaComponent > 0 else { return }
        let radius = min(PanelGeometry.chipRadius, bounds.height / 2)
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// 键上的图标和文字，居中排成一行。不参与命中。
private final class PanelKeyContent: NSView {
    var look = PanelKey.Look.returnReady {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let tint: NSColor
        var symbolTint: NSColor?
        switch look {
        case .returnReady:
            tint = NSColor.controlAccentColor.isLight ? NSColor.black.withAlphaComponent(0.85) : .white
        case .returnLocked:
            tint = .labelColor
            symbolTint = .systemOrange
        case .clear, .cancel:
            tint = NSColor.labelColor.withAlphaComponent(0.86)
        case .clearUnavailable:
            tint = NSColor.labelColor.withAlphaComponent(0.4)
        case .confirm:
            tint = .white
        }

        let text = NSAttributedString(string: look.title, attributes: [.font: look.font, .foregroundColor: tint])
        let textSize = text.size()
        let symbol = look.symbolName.flatMap { name in
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: look.symbolPointSize, weight: look.symbolWeight)
                    .applying(.init(paletteColors: [symbolTint ?? tint])))
        }
        let spacing: CGFloat = symbol == nil ? 0 : look.symbolSpacing
        let symbolSize = symbol?.size ?? .zero
        var x = (bounds.midX - (symbolSize.width + spacing + textSize.width) / 2).rounded()

        if let symbol {
            let frame = NSRect(x: x, y: (bounds.midY - symbolSize.height / 2).rounded(),
                               width: symbolSize.width, height: symbolSize.height)
            symbol.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += symbolSize.width + spacing
        }
        text.draw(at: NSPoint(x: x, y: (bounds.midY - textSize.height / 2).rounded()))
    }
}

private extension PanelKey.Look {
    var title: String {
        switch self {
        case .returnReady: return "回车"
        case .returnLocked: return "需授权"
        case .clear, .clearUnavailable: return "清空"
        case .cancel: return "取消"
        case .confirm: return "确认清空"
        }
    }

    var symbolName: String? {
        switch self {
        case .returnReady: return "return"
        case .returnLocked: return "lock.fill"
        case .clear, .clearUnavailable: return "delete.left"
        case .cancel, .confirm: return nil
        }
    }

    var font: NSFont {
        switch self {
        case .returnReady, .returnLocked: return .systemFont(ofSize: 17, weight: .semibold)
        case .confirm: return .systemFont(ofSize: 12, weight: .semibold)
        case .clear, .clearUnavailable, .cancel: return .systemFont(ofSize: 12, weight: .medium)
        }
    }

    var symbolPointSize: CGFloat {
        switch self {
        case .returnReady: return 17
        case .returnLocked: return 15
        default: return 12
        }
    }

    var symbolWeight: NSFont.Weight {
        switch self {
        case .returnReady, .returnLocked: return .bold
        default: return .medium
        }
    }

    var symbolSpacing: CGFloat {
        switch self {
        case .returnReady, .returnLocked: return 7
        default: return 4
        }
    }

    var toolTip: String? {
        self == .returnLocked ? "从菜单栏的「浮动回车」打开「回车权限…」" : nil
    }

    var accessibilityLabel: String {
        switch self {
        case .returnLocked: return "需授权。从菜单栏打开回车权限。"
        case .clear: return "清空输入"
        case .clearUnavailable: return "清空输入，当前不可用"
        default: return title
        }
    }

    var accessibilityHelp: String? {
        switch self {
        case .returnReady: return "向刚才的输入位置发送一次回车"
        case .clear: return "清空光标所在的输入框，会先请你确认"
        case .confirm: return "清空光标所在输入框的全部内容"
        default: return nil
        }
    }
}

// MARK: - 说明文字

@MainActor
private enum PanelLabels {
    private static let width = PanelGeometry.width - 2 * PanelGeometry.textInset

    /// 「从菜单栏 ⏎ 打开「回车权限…」」，图标与菜单栏里的那个一致。
    static func permissionHint() -> NSTextField {
        let font = NSFont.systemFont(ofSize: 11.5)
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        let text = NSMutableAttributedString(string: "从菜单栏 ", attributes: plain)
        if let symbol = NSImage(systemSymbolName: "return", accessibilityDescription: "浮动回车")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                .applying(.init(paletteColors: [.labelColor]))) {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = NSRect(x: 0, y: -1.5, width: symbol.size.width, height: symbol.size.height)
            text.append(NSAttributedString(attachment: attachment))
        } else {
            text.append(NSAttributedString(string: "↩", attributes: plain))
        }
        text.append(NSAttributedString(string: " 打开\n", attributes: plain))
        text.append(NSAttributedString(string: "「回车权限…」", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.labelColor,
        ]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 1
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))

        let label = NSTextField(labelWithAttributedString: text)
        label.maximumNumberOfLines = 2
        label.setAccessibilityLabel("从菜单栏的浮动回车图标打开「回车权限…」")
        return label
    }

    /// 确认时上面那一片里的提示。常见的提示占一行，长的折成两行。
    static func clearPrompt() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "清空当前输入框？")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    static func message() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.maximumNumberOfLines = 4
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    /// 文字在一片的内容宽度下需要的高度。
    static func height(of view: NSView) -> CGFloat {
        guard let cell = (view as? NSTextField)?.cell else { return view.frame.height }
        let bounds = NSRect(x: 0, y: 0, width: width, height: 400)
        return cell.cellSize(forBounds: bounds).height.rounded(.up)
    }
}

// MARK: - 颜色

private enum PanelPalette {
    static let outline = dynamic(light: NSColor.black.withAlphaComponent(0.12),
                                 dark: NSColor.white.withAlphaComponent(0.2))
    /// 「需授权」那一片的底色，再混入警示色。
    static let keyBase = dynamic(light: .white, dark: NSColor(white: 0.24, alpha: 1))
    /// 「确认清空」的红。比系统红略深，白字在浅色模式下读得清。
    static let confirm = dynamic(light: NSColor(srgbRed: 0.898, green: 0.204, blue: 0.180, alpha: 1),
                                 dark: NSColor(srgbRed: 0.941, green: 0.271, blue: 0.235, alpha: 1))

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

private extension NSColor {
    /// 按当前绘制外观解析后在 sRGB 中混色。
    func mixed(with other: NSColor, _ fraction: CGFloat) -> NSColor {
        guard let base = usingColorSpace(.sRGB), let other = other.usingColorSpace(.sRGB) else { return self }
        return base.blended(withFraction: fraction, of: other) ?? self
    }

    /// 亮到白字读不清的颜色（例如黄色强调色）。
    var isLight: Bool {
        guard let color = usingColorSpace(.sRGB) else { return false }
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
        return luminance > 0.5
    }
}

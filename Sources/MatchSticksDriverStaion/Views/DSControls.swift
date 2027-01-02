import SwiftUI
import DSCore

struct DSSelectOption<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    let triggerLabel: String?
    var isEnabled: Bool = true
    var id: Value { value }

    init(value: Value, label: String, triggerLabel: String? = nil, isEnabled: Bool = true) {
        self.value = value
        self.label = label
        self.triggerLabel = triggerLabel
        self.isEnabled = isEnabled
    }
}

struct DSSelectControl<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [DSSelectOption<Value>]
    var searchText: ((Value) -> String)? = nil
    var searchPlaceholder: String = tr("搜索")
    var emptySearchMessage: String = tr("没有匹配项")
    @State private var isOpen = false
    @State private var active: Value?
    @State private var query = ""
    @State private var dismissal = SelectTriggerDismissal()
    @FocusState private var triggerFocused: Bool
    @FocusState private var focusedOption: Value?
    @FocusState private var searchFocused: Bool

    private var filteredOptions: [DSSelectOption<Value>] {
        Self.filter(options: options, query: query, searchText: searchText)
    }

    /// 禁用的选项仍占位显示（灰显、不可选），键盘导航与开房默认焦点都跳过它们。
    private var enabledOptions: [DSSelectOption<Value>] {
        filteredOptions.filter(\.isEnabled)
    }

    var body: some View {
        Button {
            toggle()
        } label: {
            HStack(spacing: 12) {
                Text(selectedLabel)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DSTheme.textSecondary)
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(DSSelectTriggerStyle())
        .focused($triggerFocused)
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(triggerFocused ? DSTheme.focusRing : .clear, lineWidth: 2))
        .accessibilityLabel(title)
        .accessibilityValue(selectedLabel)
        .onKeyPress(.downArrow) { open(); return .handled }
        .onKeyPress(.upArrow) { open(last: true); return .handled }
        .background(DSInstantPopover(isPresented: $isOpen, dismissal: dismissal, contentSize: popoverSize) {
            optionList
        })
    }

    /// 触发器是开关：收起状态下点击打开，展开状态下再点一下收起。
    private func toggle() {
        switch dismissal.intent(isPresented: isOpen) {
        case .close: close()
        case .open: open()
        }
    }

    private var selectedLabel: String {
        guard let option = options.first(where: { $0.value == selection }) else {
            return String(describing: selection)
        }
        return option.triggerLabel ?? option.label
    }

    private var listHeight: CGFloat {
        CGFloat(min(192, max(44, filteredOptions.count * 44 + 10)))
    }

    private var popoverSize: CGSize {
        let width: CGFloat = searchText == nil ? 240 : 320
        let contentHeight = searchText != nil && filteredOptions.isEmpty ? 64 : listHeight
        return CGSize(width: width, height: contentHeight + (searchText == nil ? 0 : 53))
    }

    private var optionList: some View {
        VStack(spacing: 0) {
            if searchText != nil {
                DSSearchField(title: searchPlaceholder, text: $query, onCommand: handleSearchCommand)
                    .focused($searchFocused)
                    .padding(10)
                Divider()
            }
            if filteredOptions.isEmpty {
                Text(emptySearchMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(filteredOptions) { option in
                                Button {
                                    choose(option.value)
                                } label: {
                                    HStack(spacing: 12) {
                                        Text(option.label)
                                            .font(.system(size: 12))
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(DSTheme.accentText)
                                            .opacity(option.value == selection ? 1 : 0)
                                            .frame(width: 16)
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                                    .background(active == option.value ? DSTheme.hover :
                                                    (option.value == selection ? DSTheme.segmentTrack : .clear),
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(DSSelectOptionStyle())
                                .focused($focusedOption, equals: option.value)
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(focusedOption == option.value ? DSTheme.focusRing : .clear,
                                                  lineWidth: 2))
                                .disabled(!option.isEnabled)
                                .accessibilityAddTraits(option.value == selection ? .isSelected : [])
                            }
                        }
                        .padding(5)
                    }
                    .onChange(of: active) {
                        if let active { proxy.scrollTo(active, anchor: .center) }
                    }
                }
            }
        }
        .frame(width: popoverSize.width, height: popoverSize.height)
        .background(DSTheme.surface)
        .foregroundStyle(DSTheme.textPrimary)
        .onAppear {
            if searchText != nil { searchFocused = true } else { focusCurrent() }
        }
        .onDisappear {
            query = ""
            active = nil
            focusedOption = nil
            searchFocused = false
        }
        .onChange(of: query) {
            let current = filteredOptions.first(where: { $0.value == selection })
            active = current?.isEnabled == true ? selection : enabledOptions.first?.value
        }
        .onKeyPress { handleKey($0) }
    }

    static func filter(options: [DSSelectOption<Value>], query: String,
                       searchText: ((Value) -> String)? = nil) -> [DSSelectOption<Value>] {
        guard let searchText else { return options }
        let needle = normalized(query)
        guard !needle.isEmpty else { return options }
        return options.filter { normalized(searchText($0.value)).contains(needle) }
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
    }

    private func open(last: Bool = false) {
        guard !enabledOptions.isEmpty else { return }
        query = ""
        let current = filteredOptions.first(where: { $0.value == selection })
        active = current?.isEnabled == true ? selection :
            (last ? enabledOptions.last?.value : enabledOptions.first?.value)
        isOpen = true
        DispatchQueue.main.async {
            if self.searchText != nil { self.searchFocused = true } else { self.focusedOption = self.active }
        }
    }

    private func focusCurrent() {
        let current = filteredOptions.first(where: { $0.value == selection })
        active = current?.isEnabled == true ? selection : enabledOptions.first?.value
        focusedOption = active
    }

    private func move(_ offset: Int) {
        guard !enabledOptions.isEmpty else { return }
        guard var index = filteredOptions.firstIndex(where: { $0.value == (active ?? selection) }) else {
            focus(offset > 0 ? enabledOptions.first?.value : enabledOptions.last?.value)
            return
        }
        index += offset
        while filteredOptions.indices.contains(index) {
            if filteredOptions[index].isEnabled {
                focus(filteredOptions[index].value)
                return
            }
            index += offset
        }
    }

    private func focus(_ value: Value?) {
        active = value
        if searchText == nil { focusedOption = value }
    }

    private func choose(_ value: Value) {
        guard options.first(where: { $0.value == value })?.isEnabled == true else { return }
        selection = value
        close()
    }

    private func close() {
        isOpen = false
        query = ""
        active = nil
        focusedOption = nil
        searchFocused = false
        triggerFocused = true
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .downArrow: return handleSearchCommand(.down) ? .handled : .ignored
        case .upArrow: return handleSearchCommand(.up) ? .handled : .ignored
        case .home: return handleSearchCommand(.home) ? .handled : .ignored
        case .end: return handleSearchCommand(.end) ? .handled : .ignored
        case .return: return handleSearchCommand(.confirm) ? .handled : .ignored
        case .escape: return handleSearchCommand(.escape) ? .handled : .ignored
        default: return .ignored
        }
    }

    private func handleSearchCommand(_ command: DSSearchCommand) -> Bool {
        switch command {
        case .down: move(1)
        case .up: move(-1)
        case .home: focus(enabledOptions.first?.value)
        case .end: focus(enabledOptions.last?.value)
        case .confirm:
            guard let active, filteredOptions.first(where: { $0.value == active })?.isEnabled == true else { return false }
            choose(active)
        case .escape: close()
        }
        return true
    }
}

/// 选择框触发器「再点一下收起」的判定（纯状态，可单测）。
///
/// 弹层是 `.transient` NSPopover：在它外面按下鼠标的瞬间系统就把它关掉，随后的点击动作看到的
/// `isOpen` 已经是 false。不记这一笔的话，再点触发器会立刻重新打开。所以在鼠标按下时记下
/// 「弹层开着、且按下点落在触发器内」，接下来的触发器动作就按「收起」处理。
@MainActor
final class SelectTriggerDismissal {
    enum Intent: Equatable {
        case open, close
    }

    /// 按下记录的有效期：只对紧随其后的那次点击动作生效，之后（如键盘触发）作废。
    static let pressLifetime: TimeInterval = 1.0

    private(set) var pressedWhilePresentedAt: Date?

    /// 每次鼠标按下都调用：弹层开着且按下点落在触发器内 → 记下时刻，否则清空。
    func noteMouseDown(isPresented: Bool, point: NSPoint, in bounds: NSRect, now: Date = Date()) {
        pressedWhilePresentedAt = isPresented && bounds.contains(point) ? now : nil
    }

    /// 触发器被激活时该做什么。
    func intent(isPresented: Bool, now: Date = Date()) -> Intent {
        if isPresented { return .close }
        if let pressedAt = pressedWhilePresentedAt, now.timeIntervalSince(pressedAt) <= Self.pressLifetime {
            return .close
        }
        return .open
    }
}

/// 即时弹出的选项列表（选择框共用）。FIRST Driver Station 界面的下拉框也用它。
struct DSInstantPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let dismissal: SelectTriggerDismissal
    let contentSize: CGSize
    @ViewBuilder let content: Content

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented, dismissal: dismissal, content: content)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ anchor: NSView, context: Context) {
        context.coordinator.isPresented = $isPresented
        context.coordinator.hostingController.rootView = content
        context.coordinator.popover.contentSize = contentSize
        context.coordinator.sync(isPresented, anchor: anchor)
    }

    static func dismantleNSView(_ anchor: NSView, coordinator: Coordinator) {
        coordinator.popover.delegate = nil
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        var isPresented: Binding<Bool>
        let dismissal: SelectTriggerDismissal
        let hostingController: NSHostingController<Content>
        let popover = NSPopover()
        private weak var anchor: NSView?
        private var mouseDownMonitor: Any?

        init(isPresented: Binding<Bool>, dismissal: SelectTriggerDismissal, content: Content) {
            self.isPresented = isPresented
            self.dismissal = dismissal
            hostingController = NSHostingController(rootView: content)
            super.init()
            popover.animates = false
            popover.behavior = .transient
            popover.delegate = self
            popover.contentViewController = hostingController
        }

        deinit {
            if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        }

        func sync(_ presented: Bool, anchor: NSView) {
            self.anchor = anchor
            if presented {
                guard !popover.isShown, anchor.window != nil else { return }
                installMouseDownMonitor()
                popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            } else if popover.isShown {
                close()
            }
        }

        func close() {
            removeMouseDownMonitor()
            if popover.isShown { popover.close() }
        }

        /// 弹层开着时在触发器上按下鼠标：记下来，让随后的触发器动作走「收起」。
        func noteMouseDown(window: NSWindow?, locationInWindow: NSPoint) {
            guard popover.isShown, let window, let anchor, anchor.window === window else {
                dismissal.noteMouseDown(isPresented: false, point: .zero, in: .zero)
                return
            }
            dismissal.noteMouseDown(isPresented: true, point: anchor.convert(locationInWindow, from: nil),
                                     in: anchor.bounds)
        }

        private func installMouseDownMonitor() {
            guard mouseDownMonitor == nil else { return }
            mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.noteMouseDown(window: event.window, locationInWindow: event.locationInWindow)
                }
                return event
            }
        }

        private func removeMouseDownMonitor() {
            if let mouseDownMonitor {
                NSEvent.removeMonitor(mouseDownMonitor)
            }
            mouseDownMonitor = nil
        }

        func popoverDidClose(_ notification: Notification) {
            removeMouseDownMonitor()
            guard isPresented.wrappedValue else { return }
            DispatchQueue.main.async {
                self.isPresented.wrappedValue = false
            }
        }
    }
}

private struct DSSelectTriggerStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(DSTheme.textPrimary)
            .background(configuration.isPressed || hovering ? DSTheme.hover : DSTheme.button,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))
            .opacity(isEnabled ? 1 : 0.5)
            .onHover { hovering = $0 }
    }
}

private struct DSSelectOptionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering || configuration.isPressed ? DSTheme.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovering = isEnabled && $0 }
    }
}

/// 分段控件的文字段：单选 DSSegmentedControl 与多选 DSMultiSelectControl 共用，保证两者视觉一致。
struct DSSegmentLabel: View {
    let text: String
    let isSelected: Bool
    var selectedColor: Color? = nil

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .frame(maxWidth: .infinity, minHeight: 26)
            .foregroundStyle(isSelected && selectedColor != nil ? Color.white : DSTheme.textPrimary)
            .background(isSelected ? (selectedColor ?? DSTheme.segmentSelected) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .shadow(color: isSelected ? .black.opacity(0.12) : .clear,
                    radius: 1, y: 1)
            .contentShape(Rectangle())
    }
}

/// 分段控件的轨道：内边距、轨道底色、描边与最小高度（单选 / 多选共用）。
private struct DSSegmentTrack<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) {
            content
        }
        .padding(2)
        .background(DSTheme.segmentTrack, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
        .frame(minHeight: 32)
    }
}

struct DSSegmentedControl<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [DSSelectOption<Value>]
    var selectedColor: ((Value) -> Color)? = nil
    @FocusState private var focusedOption: Value?

    var body: some View {
        DSSegmentTrack {
            ForEach(options) { option in
                let isSelected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    DSSegmentLabel(text: option.label, isSelected: isSelected,
                                   selectedColor: selectedColor?(option.value))
                }
                .buttonStyle(DSSegmentButtonStyle(isSelected: isSelected))
                .focused($focusedOption, equals: option.value)
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(focusedOption == option.value ? DSTheme.focusRing : .clear, lineWidth: 2))
                .disabled(!option.isEnabled)
                .accessibilityLabel(tr("%@，%@", title, option.label))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

private struct DSSegmentButtonStyle: ButtonStyle {
    let isSelected: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(!isSelected && (hovering || configuration.isPressed) ? DSTheme.hover.opacity(0.65) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovering = isEnabled && $0 }
    }
}

/// 多选版分段控件：分段视觉与 DSSegmentedControl 完全一致（共用轨道与纯文字段），
/// 但每个选项独立开关（可全部关闭）；选中态只靠底色区分，可访问性值报「已选择 / 未选择」。
struct DSMultiSelectControl<Value: Hashable>: View {
    let title: String
    @Binding var selection: Set<Value>
    let options: [DSSelectOption<Value>]
    @FocusState private var focusedOption: Value?

    var body: some View {
        DSSegmentTrack {
            ForEach(options) { option in
                let isSelected = selection.contains(option.value)
                Button {
                    toggle(option.value)
                } label: {
                    DSSegmentLabel(text: option.label, isSelected: isSelected)
                }
                .buttonStyle(DSSegmentButtonStyle(isSelected: isSelected))
                .focused($focusedOption, equals: option.value)
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(focusedOption == option.value ? DSTheme.focusRing : .clear, lineWidth: 2))
                .disabled(!option.isEnabled)
                .accessibilityLabel(tr("%@，%@", title, option.label))
                .accessibilityValue(isSelected ? tr("已选择") : tr("未选择"))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func toggle(_ value: Value) {
        if selection.contains(value) {
            selection.remove(value)
        } else {
            selection.insert(value)
        }
    }
}

struct DSTextFieldStyle: TextFieldStyle {
    var font: Font = .system(size: 13)
    @FocusState private var focused: Bool

    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .font(font)
            .foregroundStyle(DSTheme.textPrimary)
            .textFieldStyle(.plain)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(minHeight: 32)
            .background(DSTheme.button, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? DSTheme.focusRing : DSTheme.line))
            .focused($focused)
    }
}

struct DSSearchField: View {
    let title: String
    @Binding var text: String
    var onCommand: ((DSSearchCommand) -> Bool)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(DSTheme.textSecondary)
            if let onCommand {
                DSNativeSearchField(title: title, text: $text, focused: $focused, onCommand: onCommand)
            } else {
                TextField(title, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .accessibilityLabel(title)
                    .focused($focused)
            }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(DSTheme.textSecondary)
                .help(tr("清除搜索"))
                .accessibilityLabel(tr("清除搜索"))
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .frame(minHeight: 32)
        .background(DSTheme.button, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? DSTheme.focusRing : DSTheme.line))
    }
}

enum DSSearchCommand {
    case up, down, home, end, confirm, escape
}

struct DSNativeSearchField: NSViewRepresentable {
    let title: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let onCommand: (DSSearchCommand) -> Bool

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onTextChange: (String) -> Void
        var onFocusChange: (Bool) -> Void
        var onCommand: (DSSearchCommand) -> Bool

        init(onTextChange: @escaping (String) -> Void,
             onFocusChange: @escaping (Bool) -> Void,
             onCommand: @escaping (DSSearchCommand) -> Bool) {
            self.onTextChange = onTextChange
            self.onFocusChange = onFocusChange
            self.onCommand = onCommand
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            onTextChange(field.stringValue)
        }

        func controlTextDidBeginEditing(_ notification: Notification) { onFocusChange(true) }
        func controlTextDidEndEditing(_ notification: Notification) { onFocusChange(false) }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if selector == Selector(("noop:")), let event = NSApp.currentEvent,
               event.type == .keyDown,
               event.keyCode == 119 || event.keyCode == 124 && event.modifierFlags.contains(.function) {
                return onCommand(.end)
            }
            let commands = [
                "moveUp:": DSSearchCommand.up,
                "moveDown:": .down,
                "moveToBeginningOfDocument:": .home,
                "moveToBeginningOfLine:": .home,
                "moveToBeginningOfParagraph:": .home,
                "scrollToBeginningOfDocument:": .home,
                "moveToEndOfDocument:": .end,
                "moveToEndOfLine:": .end,
                "moveToEndOfParagraph:": .end,
                "scrollToEndOfDocument:": .end,
                "insertNewline:": .confirm,
                "cancelOperation:": .escape,
            ]
            guard let command = commands[selector.description] else { return false }
            return onCommand(command)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTextChange: { text = $0 }, onFocusChange: { focused.wrappedValue = $0 }, onCommand: onCommand)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = title
        field.font = .systemFont(ofSize: 12)
        field.textColor = NSColor(DSTheme.textPrimary)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel(title)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.onCommand = onCommand
        if field.stringValue != text { field.stringValue = text }
        guard focused.wrappedValue, field.currentEditor() == nil else { return }
        DispatchQueue.main.async {
            guard self.focused.wrappedValue, field.window != nil, field.currentEditor() == nil else { return }
            field.window?.makeFirstResponder(field)
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        field.delegate = nil
    }
}

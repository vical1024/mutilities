import AppKit
import ApplicationServices
import Carbon
import Foundation
import IOKit.hidsystem

final class KeyboardRemappingEngine {
    static let shared = KeyboardRemappingEngine()

    private(set) var isActive = false
    private var swapCommandControl = false
    private var windowsFinderMode = false
    private var windowsEditorMode = false
    /// Shift/Option-only shortcuts that Carbon hot keys no longer deliver on current macOS.
    private var languageShortcuts: [(keyCode: Int, modifiers: CGEventFlags)] = []
    /// With the Ctrl/Cmd swap on, the key a Windows user calls Ctrl reaches the tap as Command.
    private var windowsCtrlIsCommand = false
    private var manualAccessibilityPIDs: Set<pid_t> = []
    private var activationObserver: NSObjectProtocol?
    private var finderFeatures = Set(FinderFeature.allCases)
    private var windowSwitcherEnabled = false
    private var finderCut = FinderCutState()
    private var consumedKeys: Set<Int> = []
    private var heldCloseKey: Int?
    private let windowSwitcher: WindowSwitching
    private var rewrittenKeys: [Int: (Int, CGEventFlags)] = [:]
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    enum FinderContext { case files, text, otherApplication }

    init(swapCommandControl: Bool = false, windowsFinderMode: Bool = false, finderFeatures: Set<FinderFeature> = Set(FinderFeature.allCases),
         windowSwitcherEnabled: Bool = false, windowsEditorMode: Bool = false, windowsCtrlIsCommand: Bool = false, languageShortcuts: [ShortcutRule] = [], windowSwitcher: WindowSwitching = WindowSwitcherController.shared) {
        self.swapCommandControl = swapCommandControl
        self.windowsFinderMode = windowsFinderMode
        self.windowsEditorMode = windowsEditorMode
        self.windowsCtrlIsCommand = windowsCtrlIsCommand
        self.languageShortcuts = Self.tapHandledLanguageShortcuts(languageShortcuts)
        self.finderFeatures = finderFeatures
        self.windowSwitcherEnabled = windowSwitcherEnabled
        self.windowSwitcher = windowSwitcher
    }

    var accessibilityGranted: Bool { AXIsProcessTrusted() }
    var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }

    var isOperational: Bool {
        guard isActive, let eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    @discardableResult
    func requestAccessibilityPermission() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func requestInputMonitoringPermission() -> Bool {
        CGRequestListenEventAccess()
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func openInputMonitoringSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else { return }
        NSWorkspace.shared.open(url)
    }

    func configure(
        swapCommandControl: Bool,
        windowsFinderMode: Bool,
        finderFeatures: Set<FinderFeature> = Set(FinderFeature.allCases),
        windowSwitcherEnabled: Bool,
        windowsEditorMode: Bool = false,
        windowsCtrlIsCommand: Bool = false,
        languageShortcuts: [ShortcutRule] = [],
        macrosEnabled: Bool = false
    ) -> String? {
        if self.windowsFinderMode != windowsFinderMode || self.finderFeatures != finderFeatures { finderCut.cancel() }
        if !windowSwitcherEnabled { windowSwitcher.cancel() }
        self.swapCommandControl = swapCommandControl
        self.windowsFinderMode = windowsFinderMode
        self.finderFeatures = finderFeatures
        self.windowSwitcherEnabled = windowSwitcherEnabled
        self.windowsEditorMode = windowsEditorMode
        self.windowsCtrlIsCommand = windowsCtrlIsCommand
        self.languageShortcuts = Self.tapHandledLanguageShortcuts(languageShortcuts)

        guard swapCommandControl || windowsFinderMode || windowSwitcherEnabled || windowsEditorMode || macrosEnabled || !self.languageShortcuts.isEmpty else {
            stop()
            return nil
        }
        guard accessibilityGranted, inputMonitoringGranted else {
            stop()
            return "접근성과 입력 모니터링 권한을 모두 허용해 주세요."
        }
        if isOperational { return nil }
        if isActive { stop() }

        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
            | CGEventMask(1) << CGEventType.keyUp.rawValue
            | CGEventMask(1) << CGEventType.flagsChanged.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return AXIsProcessTrusted() && CGPreflightListenEventAccess()
                ? "키 리매핑 이벤트 탭을 만들지 못했습니다. 다른 입력 엔진과의 충돌을 확인해 주세요."
                : "접근성 및 입력 모니터링 권한을 확인해 주세요."
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        isActive = true
        if windowsEditorMode {
            // Turn the accessibility tree on as soon as an app comes forward, so the first Home/End already sees the focus.
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.enableAccessibilityTree(of: app)
            }
            if let front = NSWorkspace.shared.frontmostApplication { enableAccessibilityTree(of: front) }
        }
        return nil
    }

    func stop() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        eventTap = nil
        runLoopSource = nil
        finderCut.cancel()
        rewrittenKeys.removeAll()
        consumedKeys.removeAll()
        heldCloseKey = nil
        windowSwitcher.cancel()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        isActive = false
    }

    private static let eventCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let engine = Unmanaged<KeyboardRemappingEngine>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = engine.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        return engine.transform(type: type, event: event)
    }

    func transform(type: CGEventType, event: CGEvent, finderContext: FinderContext? = nil, textFocused: Bool? = nil) -> Unmanaged<CGEvent>? {
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == LiveMacroBackend.eventTag {
            return Unmanaged.passUnretained(event)
        }
        let originalKey = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyDown && originalKey == kVK_Escape && MacroRunner.shared.isRunning {
            MacroRunner.shared.cancel()
            consumedKeys.insert(originalKey)
            return nil
        }
        // Keep the held close key consumed even after closing hides the overlay.
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
           heldCloseKey == originalKey { return nil }
        if type == .keyUp, heldCloseKey == originalKey { heldCloseKey = nil }
        if type == .keyUp, consumedKeys.remove(originalKey) != nil { return nil }
        if type == .keyUp, let rewritten = rewrittenKeys.removeValue(forKey: originalKey) {
            rewrite(event, keyCode: rewritten.0, modifiers: rewritten.1)
            return Unmanaged.passUnretained(event)
        }

        // Normalize once. Every shortcut below and Carbon registration use the
        // resulting macOS key meaning, never the original physical modifier.
        if swapCommandControl { applyCommandControlSwap(to: event) }

        if type == .keyDown, !languageShortcuts.isEmpty {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = relevantModifiers(event.flags)
            if languageShortcuts.contains(where: { $0.keyCode == keyCode && $0.modifiers == modifiers }) {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    // The tap runs on the main run loop. Switching here, before the next key is
                    // delivered, keeps the characters typed right after the toggle in the new language.
                    InputSourceFileLog.shared.write("language shortcut matched key=\(keyCode) flags=0x\(String(modifiers.rawValue, radix: 16))")
                    MainActor.assumeIsolated { ActionRunner.run(.toggleInputSource) }
                }
                consumedKeys.insert(keyCode)
                return nil
            }
        }

        if windowSwitcherEnabled {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = relevantModifiers(event.flags)

            if windowSwitcher.isVisible {
                // Releasing Option opens the targeted window, like the native switcher.
                if type == .flagsChanged && !modifiers.contains(.maskAlternate) {
                    windowSwitcher.commitSelection()
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown && Self.isWindowCloseShortcut(keyCode: keyCode, modifiers: modifiers) {
                    if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                        heldCloseKey = keyCode
                        windowSwitcher.closeSelection()
                    }
                    consumedKeys.insert(keyCode)
                    return nil
                }
                if type == .keyDown && (keyCode == kVK_UpArrow || keyCode == kVK_LeftArrow) {
                    windowSwitcher.showOrCycle(reverse: true)
                    consumedKeys.insert(keyCode)
                    return nil
                }
                if type == .keyDown && (keyCode == kVK_DownArrow || keyCode == kVK_RightArrow) {
                    windowSwitcher.showOrCycle(reverse: false)
                    consumedKeys.insert(keyCode)
                    return nil
                }
                if type == .keyDown && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter) {
                    windowSwitcher.commitSelection()
                    consumedKeys.insert(keyCode)
                    return nil
                }
                if type == .keyDown && keyCode == kVK_Escape {
                    windowSwitcher.cancel()
                    consumedKeys.insert(keyCode)
                    return nil
                }
            }

            if type == .keyDown && Self.isWindowSwitcherShortcut(keyCode: keyCode, modifiers: modifiers) {
                let reverse = modifiers.contains(.maskShift)
                windowSwitcher.showOrCycle(reverse: reverse)
                consumedKeys.insert(keyCode)
                return nil
            }
        }

        let context: FinderContext = finderContext ?? (windowsFinderMode && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
            ? (finderHasFocusedTextInput() ? .text : .files) : .otherApplication)
        if windowsFinderMode, context != .otherApplication {
            let handled = context == .text
                ? applyFinderTextEditingMapping(event: event)
                : applyFinderMapping(type: type, event: event)
            if handled {
                if type == .keyDown {
                    rewrittenKeys[originalKey] = (Int(event.getIntegerValueField(.keyboardEventKeycode)), relevantModifiers(event.flags))
                }
                return Unmanaged.passUnretained(event)
            }
        }

        if windowsEditorMode, type == .keyDown, applyEditorMapping(event: event, textFocused: textFocused) {
            rewrittenKeys[originalKey] = (Int(event.getIntegerValueField(.keyboardEventKeycode)), relevantModifiers(event.flags))
            return Unmanaged.passUnretained(event)
        }

        if swapCommandControl {
            if type == .keyDown {
                rewrittenKeys[originalKey] = (Int(event.getIntegerValueField(.keyboardEventKeycode)), relevantModifiers(event.flags))
            }
        }
        return Unmanaged.passUnretained(event)
    }

    /// Language toggles without Command/Control. Carbon hot keys with only Shift/Option never fire on this macOS.
    static func tapHandledLanguageShortcuts(_ rules: [ShortcutRule]) -> [(keyCode: Int, modifiers: CGEventFlags)] {
        LanguageShortcutPolicy.independentRules(from: rules).map { rule in
            var flags = CGEventFlags()
            if rule.modifiers.contains(.shift) { flags.insert(.maskShift) }
            if rule.modifiers.contains(.option) { flags.insert(.maskAlternate) }
            return (Int(rule.key.keyCode), flags)
        }
    }

    static func isWindowCloseShortcut(keyCode: Int, modifiers: CGEventFlags) -> Bool {
        keyCode == kVK_ANSI_W
            && (modifiers.isEmpty || modifiers == .maskAlternate || modifiers == [.maskAlternate, .maskShift])
    }

    static func isWindowSwitcherShortcut(keyCode: Int, modifiers: CGEventFlags) -> Bool {
        keyCode == kVK_Tab && modifiers.contains(.maskAlternate)
            && modifiers.subtracting([.maskAlternate, .maskShift]).isEmpty
    }

    private func applyCommandControlSwap(to event: CGEvent) {
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        switch keyCode {
        case kVK_Command: event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_Control))
        case kVK_RightCommand: event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_RightControl))
        case kVK_Control: event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_Command))
        case kVK_RightControl: event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_RightCommand))
        default: break
        }

        let original = event.flags
        var rewritten = original
        rewritten.remove([.maskCommand, .maskControl])
        if original.contains(.maskCommand) { rewritten.insert(.maskControl) }
        if original.contains(.maskControl) { rewritten.insert(.maskCommand) }
        // Some apps inspect the left/right device flags as well as the aggregate flags.
        var raw = rewritten.rawValue
        for (control, command) in [(NX_DEVICELCTLKEYMASK, NX_DEVICELCMDKEYMASK), (NX_DEVICERCTLKEYMASK, NX_DEVICERCMDKEYMASK)] {
            let c = UInt64(control), m = UInt64(command)
            raw &= ~(c | m)
            if original.rawValue & c != 0 { raw |= m }
            if original.rawValue & m != 0 { raw |= c }
        }
        event.flags = CGEventFlags(rawValue: raw)
    }

    private func applyFinderMapping(type: CGEventType, event: CGEvent) -> Bool {
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = relevantModifiers(event.flags)
        let isKeyDown = type == .keyDown

        if finderFeatures.contains(.open), modifiers.isEmpty && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter) {
            rewrite(event, keyCode: kVK_ANSI_O, modifiers: [.maskCommand])
            return true
        }
        if finderFeatures.contains(.rename), modifiers.isEmpty && keyCode == kVK_F2 {
            rewrite(event, keyCode: kVK_Return, modifiers: [])
            return true
        }
        if finderFeatures.contains(.trash), modifiers.isEmpty && keyCode == kVK_ForwardDelete {
            rewrite(event, keyCode: kVK_Delete, modifiers: [.maskCommand])
            return true
        }
        if finderFeatures.contains(.navigation), modifiers == [.maskCommand] && keyCode == kVK_LeftArrow {
            rewrite(event, keyCode: kVK_ANSI_LeftBracket, modifiers: [.maskCommand])
            return true
        }
        if finderFeatures.contains(.navigation), modifiers == [.maskCommand] && keyCode == kVK_RightArrow {
            rewrite(event, keyCode: kVK_ANSI_RightBracket, modifiers: [.maskCommand])
            return true
        }
        if finderFeatures.contains(.navigation), modifiers == [.maskCommand] && keyCode == kVK_UpArrow {
            rewrite(event, keyCode: kVK_UpArrow, modifiers: [.maskCommand])
            return true
        }
        if finderFeatures.contains(.info), modifiers == [.maskAlternate] && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter) {
            rewrite(event, keyCode: kVK_ANSI_I, modifiers: [.maskCommand])
            return true
        }

        if modifiers == [.maskControl] {
            switch keyCode {
            case kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_F, kVK_ANSI_N, kVK_ANSI_W, kVK_ANSI_Z:
                guard finderFeatures.contains(.editing) else { return false }
                if isKeyDown && keyCode == kVK_ANSI_C { finderCut.cancel() }
                rewrite(event, keyCode: keyCode, modifiers: [.maskCommand])
                return true
            case kVK_ANSI_X:
                guard finderFeatures.contains(.move) else { return false }
                if isKeyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    let token = finderCut.begin(copyChangeCount: NSPasteboard.general.changeCount)
                    observeCopiedFiles(token: token, attempts: 10)
                }
                rewrite(event, keyCode: kVK_ANSI_C, modifiers: [.maskCommand])
                return true
            case kVK_ANSI_V:
                guard finderFeatures.contains(.editing) || finderFeatures.contains(.move) else { return false }
                let move = isKeyDown && finderCut.consume(changeCount: NSPasteboard.general.changeCount)
                let pasteModifiers: CGEventFlags = move ? [.maskCommand, .maskAlternate] : [.maskCommand]
                rewrite(event, keyCode: kVK_ANSI_V, modifiers: pasteModifiers)
                return true
            case kVK_ANSI_Y:
                guard finderFeatures.contains(.editing) else { return false }
                rewrite(event, keyCode: kVK_ANSI_Z, modifiers: [.maskCommand, .maskShift])
                return true
            case kVK_ANSI_L:
                guard finderFeatures.contains(.location) else { return false }
                rewrite(event, keyCode: kVK_ANSI_G, modifiers: [.maskCommand, .maskShift])
                return true
            default: break
            }
        }

        if finderFeatures.contains(.newFolder), modifiers == [.maskControl, .maskShift] && keyCode == kVK_ANSI_N {
            rewrite(event, keyCode: kVK_ANSI_N, modifiers: [.maskCommand, .maskShift])
            return true
        }
        return false
    }

    private func applyFinderTextEditingMapping(event: CGEvent) -> Bool {
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        guard finderFeatures.contains(.editing), relevantModifiers(event.flags) == [.maskControl] else { return false }
        switch keyCode {
        case kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_F, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z:
            if keyCode == kVK_ANSI_C || keyCode == kVK_ANSI_X { finderCut.cancel() }
            rewrite(event, keyCode: keyCode, modifiers: [.maskCommand])
            return true
        case kVK_ANSI_Y:
                guard finderFeatures.contains(.editing) else { return false }
            rewrite(event, keyCode: kVK_ANSI_Z, modifiers: [.maskCommand, .maskShift])
            return true
        default:
            return false
        }
    }

    /// Windows-style editing keys, applied after the swap so Ctrl means the logical Control key.
    /// Line/word/document moves only apply while a text input has focus; Ctrl+Page Up/Down switch tabs anywhere.
    private func applyEditorMapping(event: CGEvent, textFocused: Bool?) -> Bool {
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = relevantModifiers(event.flags)
        let shift = modifiers.contains(.maskShift)
        let base = modifiers.subtracting(.maskShift)
        let ctrl: CGEventFlags = windowsCtrlIsCommand ? .maskCommand : .maskControl

        if base == ctrl, !shift, keyCode == kVK_PageUp || keyCode == kVK_PageDown {
            rewrite(event, keyCode: kVK_Tab, modifiers: keyCode == kVK_PageUp ? [.maskControl, .maskShift] : [.maskControl])
            return true
        }

        if base == ctrl, keyCode == kVK_LeftArrow || keyCode == kVK_RightArrow {
            rewrite(event, keyCode: keyCode, modifiers: shift ? [.maskAlternate, .maskShift] : [.maskAlternate])
            return true
        }

        let target: (Int, CGEventFlags)?
        switch (keyCode, base) {
        // Chromium ignores Cmd+Shift+Left/Right in web text fields, so select to the paragraph edge with Option+Shift+Up/Down.
        case (kVK_Home, []) where shift && Self.frontmostIsChromium(): target = (kVK_UpArrow, [.maskAlternate])
        case (kVK_End, []) where shift && Self.frontmostIsChromium(): target = (kVK_DownArrow, [.maskAlternate])
        case (kVK_Home, []): target = (kVK_LeftArrow, [.maskCommand])
        case (kVK_End, []): target = (kVK_RightArrow, [.maskCommand])
        case (kVK_Home, ctrl): target = (kVK_UpArrow, [.maskCommand])
        case (kVK_End, ctrl): target = (kVK_DownArrow, [.maskCommand])
        default: target = nil
        }
        guard let (mappedKey, mappedModifiers) = target, textFocused ?? focusedElementIsTextInput() else { return false }
        rewrite(event, keyCode: mappedKey, modifiers: shift ? mappedModifiers.union(.maskShift) : mappedModifiers)
        return true
    }

    private static func frontmostIsChromium() -> Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return id.hasPrefix("com.google.Chrome") || id.hasPrefix("com.brave.Browser") || id == "com.microsoft.edgemac"
            || id == "company.thebrowser.Browser" || id.hasPrefix("org.chromium.Chromium")
    }

    /// Chromium and Electron only publish their accessibility tree after a client asks for it:
    /// Electron answers AXManualAccessibility, Chrome answers AXEnhancedUserInterface.
    /// Returns true when this call was the first one for the process.
    @discardableResult
    private func enableAccessibilityTree(of app: NSRunningApplication) -> Bool {
        guard manualAccessibilityPIDs.insert(app.processIdentifier).inserted else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return true
    }

    private func focusedElementIsTextInput() -> Bool {
        let freshlyEnabled = NSWorkspace.shared.frontmostApplication.map(enableAccessibilityTree(of:)) ?? false
        if freshlyEnabled, focusedElement() == nil {
            // The tree is built asynchronously; give Chrome a moment before treating the focus as unknown.
            for _ in 0..<4 {
                Thread.sleep(forTimeInterval: 0.03)
                if focusedElement() != nil { break }
            }
        }
        return finderHasFocusedTextInput()
    }

    private func finderHasFocusedTextInput() -> Bool {
        let result = focusedElement().map(isTextInput) ?? false
        if UserDefaults.standard.bool(forKey: "editorDetectionLog") { logEditorDetection(result: result) }
        return result
    }

    /// Chromium often answers the system-wide query with nothing, while the frontmost application element still knows its focus.
    private func focusedElement() -> AXUIElement? {
        var focusedValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
           let focusedValue { return unsafeBitCast(focusedValue, to: AXUIElement.self) }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
              let focusedValue else { return nil }
        return unsafeBitCast(focusedValue, to: AXUIElement.self)
    }

    private func isTextInput(_ focusedElement: AXUIElement) -> Bool {
        var roleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focusedElement,
            kAXRoleAttribute as CFString,
            &roleValue
        ) == .success, let role = roleValue as? String else { return false }

        if role == (kAXTextFieldRole as String)
            || role == (kAXTextAreaRole as String)
            || role == (kAXComboBoxRole as String) { return true }
        // Web editors (Gmail compose, Jira comments, ...) are contenteditable elements whose role is not a text role.
        // Only an editable ancestor that is actually present counts; the attribute names exist on every web element.
        for name in ["AXHighestEditableAncestor", "AXEditableAncestor"] {
            var ancestor: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusedElement, name as CFString, &ancestor) == .success, ancestor != nil { return true }
        }
        var editable: CFTypeRef?
        return AXUIElementCopyAttributeValue(focusedElement, "AXEditable" as CFString, &editable) == .success
            && (editable as? Bool) == true
    }

    /// Diagnostics for `defaults write dev.local.MacInterfaceController editorDetectionLog -bool YES`.
    private func logEditorDetection(result: Bool) {
        func describe(_ element: AXUIElement?) -> String {
            guard let element else { return "none" }
            func text(_ name: String) -> String {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? String(describing: value as Any) : "-"
            }
            var names: CFArray?
            AXUIElementCopyAttributeNames(element, &names)
            return "role=\(text("AXRole")) subrole=\(text("AXSubrole")) desc=\(text("AXRoleDescription")) editableAncestor=\(text("AXEditableAncestor") != "-") highest=\(text("AXHighestEditableAncestor") != "-") AXEditable=\(text("AXEditable")) attrs=\((names as? [String] ?? []).joined(separator: ","))"
        }
        var systemFocused: CFTypeRef?
        let system = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &systemFocused) == .success
            ? systemFocused.map { unsafeBitCast($0, to: AXUIElement.self) } : nil
        let line = "\(ISO8601DateFormatter().string(from: Date())) app=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") result=\(result)\n  systemWide: \(describe(system))\n  resolved: \(describe(focusedElement()))\n"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacInterfaceController/editor-detection.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func relevantModifiers(_ flags: CGEventFlags) -> CGEventFlags {
        flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
    }


    private func observeCopiedFiles(token: UUID, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.isActive, self.windowsFinderMode, self.finderCut.token == token else { return }
            self.finderCut.observe(changeCount: NSPasteboard.general.changeCount)
            if self.finderCut.isAwaitingCopy {
                if attempts > 1 { self.observeCopiedFiles(token: token, attempts: attempts - 1) }
                else { self.finderCut.cancel() }
            }
        }
    }

    private func rewrite(_ event: CGEvent, keyCode: Int, modifiers: CGEventFlags) {
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        let deviceModifiers = UInt64(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK | NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK
            | NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK | NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)
        let originalDevice = event.flags.rawValue & deviceModifiers
        let unrelated = event.flags.subtracting([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        // Keep the left/right device bits of modifiers that stay held (Shift was pressed physically and Chrome tracks it),
        // and add the device bit for modifiers the rewrite introduces, so both agree with the device-independent flags.
        var device: UInt64 = 0
        if modifiers.contains(.maskShift) { device |= originalDevice & UInt64(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK) }
        if modifiers.contains(.maskShift), device == 0 { device |= UInt64(NX_DEVICELSHIFTKEYMASK) }
        if modifiers.contains(.maskCommand) { device |= UInt64(NX_DEVICELCMDKEYMASK) }
        if modifiers.contains(.maskControl) { device |= UInt64(NX_DEVICELCTLKEYMASK) }
        if modifiers.contains(.maskAlternate) { device |= UInt64(NX_DEVICELALTKEYMASK) }
        event.flags = CGEventFlags(rawValue: (unrelated.rawValue & ~deviceModifiers) | device).union(modifiers)
    }
}

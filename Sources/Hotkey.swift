import ApplicationServices
import CoreGraphics
import Foundation

/// Pure state machine for Option (⌥) push-to-talk and double-tap hands-free recording.
struct OptionKeyStateMachine {
    enum Action: Equatable {
        case none
        case start
        case finish
        case cancel
        case silentCancel
    }

    static let quickTapMaxDuration: TimeInterval = 0.25
    static let doubleTapMaxInterval: TimeInterval = 0.35

    private(set) var altDown = false
    private(set) var handsFree = false
    private var altDownTime: TimeInterval = 0
    private var lastQuickTapUpTime: TimeInterval = -.infinity
    private var ignoreNextAltUp = false

    mutating func resetHandsFree() {
        handsFree = false
        ignoreNextAltUp = false
    }

    mutating func flagsChanged(alt: Bool, othersEmpty: Bool, at time: TimeInterval) -> Action {
        if alt && !altDown && othersEmpty {
            altDown = true
            altDownTime = time
            if handsFree {
                handsFree = false
                ignoreNextAltUp = true
                lastQuickTapUpTime = -.infinity
                return .finish
            }
            if time - lastQuickTapUpTime <= Self.doubleTapMaxInterval {
                handsFree = true
                ignoreNextAltUp = true
                lastQuickTapUpTime = -.infinity
                return .start
            }
            return .start
        } else if altDown && !othersEmpty {
            altDown = false
            lastQuickTapUpTime = -.infinity
            if handsFree {
                if ignoreNextAltUp {
                    // Another modifier pressed during the double-tap activation itself.
                    handsFree = false
                    ignoreNextAltUp = false
                    return .cancel
                }
                return .none
            }
            if ignoreNextAltUp {
                ignoreNextAltUp = false
                return .none
            }
            return .cancel
        } else if !alt && altDown {
            altDown = false
            if ignoreNextAltUp {
                ignoreNextAltUp = false
                return .none
            }
            if handsFree {
                return .none
            }
            if time - altDownTime <= Self.quickTapMaxDuration {
                lastQuickTapUpTime = time
                return .silentCancel
            }
            lastQuickTapUpTime = -.infinity
            return .finish
        }
        return .none
    }

    mutating func keyDown(keyCode: Int64, modifiersEmpty: Bool) -> Action {
        if handsFree {
            // Escape cancels an active hands-free recording.
            if keyCode == 53 && modifiersEmpty {
                handsFree = false
                ignoreNextAltUp = false
                altDown = false
                lastQuickTapUpTime = -.infinity
                return .cancel
            }
            return .none
        }
        if altDown {
            altDown = false
            lastQuickTapUpTime = -.infinity
            if ignoreNextAltUp {
                ignoreNextAltUp = false
                return .none
            }
            return .cancel
        }
        return .none
    }
}

/// Watches for Option (⌥) held down on its own (push-to-talk) or double-tapped
/// (hands-free recording). Needs Accessibility / shortcut permission.
final class HotkeyMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var stateMachine = OptionKeyStateMachine()

    var onOptionDown: (() -> Void)?
    var onOptionUp: (() -> Void)?
    /// Option held and another key or modifier pressed, or Escape during hands-free: cancel the dictation.
    var onCancel: (() -> Void)?
    /// Short Option tap (potential first tap of a double-tap): stop quietly without transcribing.
    var onSilentCancel: (() -> Void)?
    var onTerminalEvent: ((CGEvent?) -> Void)?
    /// Cancel edit tracking on shortcuts such as paste and undo.
    var onDiscardCorrection: (() -> Void)?
    /// Any user typing or click outside a dictation (ends paste continuation).
    var onUserInput: (() -> Void)?

    /// Marks our own synthetic ⌘V so it is not mistaken for user input.
    static let syntheticMarker: Int64 = 0x0056_4F49_4345

    func resetHandsFree() {
        stateMachine.resetHandsFree()
    }

    func start() -> Bool {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon = refcon {
                let mon = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                mon.handle(type: type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .listenOnly,
                                          eventsOfInterest: CGEventMask(mask),
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap = tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil
        source = nil
    }

    private func dispatch(_ action: OptionKeyStateMachine.Action) {
        switch action {
        case .none: break
        case .start: DispatchQueue.main.async { [weak self] in self?.onOptionDown?() }
        case .finish: DispatchQueue.main.async { [weak self] in self?.onOptionUp?() }
        case .cancel: DispatchQueue.main.async { [weak self] in self?.onCancel?() }
        case .silentCancel: DispatchQueue.main.async { [weak self] in self?.onSilentCancel?() }
        }
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            onDiscardCorrection?()
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        if type == .flagsChanged {
            let flags = event.flags
            let alt = flags.contains(.maskAlternate)
            let others = flags.intersection([.maskShift, .maskControl, .maskCommand])
            let action = stateMachine.flagsChanged(alt: alt, othersEmpty: others.isEmpty,
                                                   at: ProcessInfo.processInfo.systemUptime)
            dispatch(action)
        } else if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            onTerminalEvent?(nil)
            DispatchQueue.main.async { [weak self] in self?.onUserInput?() }
        } else if type == .keyDown {
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker { return }
            onTerminalEvent?(event)
            if event.flags.contains(.maskCommand) {
                DispatchQueue.main.async { [weak self] in self?.onDiscardCorrection?() }
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let modifiers = event.flags.intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate])
            let action = stateMachine.keyDown(keyCode: keyCode, modifiersEmpty: modifiers.isEmpty)
            if action != .none {
                dispatch(action)
            } else {
                DispatchQueue.main.async { [weak self] in self?.onUserInput?() }
            }
        }
    }
}

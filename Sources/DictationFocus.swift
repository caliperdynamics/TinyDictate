import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A single dictation is bound to the destination present on Option-down.
/// All probes, notifications and writes run on the main run loop.
final class DictationFocus {
    struct Destination: Equatable {
        let pid: pid_t
        let window: AXUIElement?
        let field: AXUIElement?
        let windowNumber: CGWindowID?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.pid == rhs.pid && lhs.windowNumber == rhs.windowNumber &&
                same(lhs.window, rhs.window) && same(lhs.field, rhs.field)
        }

        private static func same(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (a?, b?): return CFEqual(a, b)
            default: return false
            }
        }
    }

    private let initial: Destination?
    private let probe: () -> Destination?
    private var observer: AXObserver?
    private var timer: Timer?
    private(set) var lost = false

    init(probe: @escaping () -> Destination?) {
        self.probe = probe
        initial = probe()
        guard let initial, initial.window != nil || initial.windowNumber != nil || initial.field != nil else {
            lost = true
            return
        }
        // Some editors do not send AX notifications. Check between speech
        // updates too, so moving away during a pause cannot resume dictation.
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.check()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    convenience init(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        let trusted = AXIsProcessTrusted()
        AXUIElementSetMessagingTimeout(app, 0.025)
        self.init {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  !IsSecureEventInputEnabled() else { return nil }
            let window = trusted ? Self.element(app, kAXFocusedWindowAttribute) : nil
            let field = trusted ? Self.element(app, kAXFocusedUIElementAttribute) : nil
            if let field {
                AXUIElementSetMessagingTimeout(field, 0.025)
                var role: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &role)
                guard status == .success || status == .attributeUnsupported || status == .noValue,
                      role as? String != kAXSecureTextFieldSubrole else { return nil }
            }
            return Destination(pid: pid, window: window, field: field,
                               windowNumber: window == nil ? Self.frontWindow(pid) : nil)
        }
        guard !lost, trusted else { return }
        var result: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            let focus = Unmanaged<DictationFocus>.fromOpaque(context).takeUnretainedValue()
            focus.check()
        }, &result) == .success, let result else { return }
        observer = result
        for name in [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification] {
            AXObserverAddNotification(result, app, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
    }

    private static func element(_ app: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    // WindowServer orders windows front to back. Do not compare window titles:
    // editors and shells routinely change those as the user dictates.
    private static func frontWindow(_ pid: pid_t) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]]
        return windows?.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
                $0[kCGWindowLayer as String] as? Int == 0
        }?[kCGWindowNumber as String] as? CGWindowID
    }

    @discardableResult
    func check() -> Bool {
        guard !lost else { return false }
        guard let initial, probe() == initial else {
            invalidate()
            return false
        }
        return true
    }

    func invalidate() {
        lost = true
        timer?.invalidate()
        timer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
        }
    }

    deinit { invalidate() }
}

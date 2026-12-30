import AppKit
import ApplicationServices

/// A cancellation can only undo an insertion at a previously empty selection.
/// AX offsets and lengths are measured in UTF-16, including any leading space.
struct LiveCancellation {
    let start: Int
    let originalCount: Int
    let expected: String

    struct Snapshot {
        let count: Int
        let selection: NSRange
        let text: String
    }

    /// A nil snapshot means the original editable field is no longer verifiable.
    /// Never fall back to global keystrokes if an editor rejects an AX operation.
    func undo(snapshot: (NSRange) -> Snapshot?, select: (NSRange) -> Bool,
              deleteSelection: () -> Bool) {
        let length = expected.utf16.count
        guard length > 0, start >= 0, start <= originalCount,
              originalCount <= Int.max - length else { return }
        let range = NSRange(location: start, length: length)
        let caret = NSRange(location: NSMaxRange(range), length: 0)
        func matches(_ selection: NSRange) -> Bool {
            guard let state = snapshot(range) else { return false }
            return state.count == originalCount + length && state.selection == selection
                && state.text.utf16.elementsEqual(expected.utf16)
        }
        guard matches(caret), select(range) else { return }
        // Selection and replacement are separate AX calls. Check the destination
        // again, and never issue a second deletion after a failed write.
        guard matches(range), deleteSelection() else {
            if let state = snapshot(range), state.selection == range {
                _ = select(caret)
            }
            return
        }
    }
}

extension PasteSite {
    func undoLiveInsertion(_ expected: String, stillCurrent: () -> Bool) {
        guard !expected.isEmpty, stillCurrent(), !Self.secureField(pid) else { return }
        let selection = kAXSelectedTextRangeAttribute as CFString
        let text = kAXSelectedTextAttribute as CFString
        for key in [selection, text] {
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(field, key, &writable) == .success,
                  writable.boolValue else { return }
        }
        let undo = LiveCancellation(start: start, originalCount: outside, expected: expected)
        undo.undo(snapshot: { range in
            guard stillCurrent(), !Self.secureField(pid),
                  let (now, selected) = Self.focusedSelection(pid), CFEqual(field, now.field),
                  NSMaxRange(range) <= now.outside else { return nil }
            var r = CFRange(location: range.location, length: range.length)
            var value: CFTypeRef?
            guard let param = AXValueCreate(.cfRange, &r),
                  AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                             param, &value) == .success,
                  let string = value as? String else { return nil }
            return LiveCancellation.Snapshot(count: now.outside, selection: selected, text: string)
        }, select: { range in
            var r = CFRange(location: range.location, length: range.length)
            guard stillCurrent(), let value = AXValueCreate(.cfRange, &r) else { return false }
            return AXUIElementSetAttributeValue(field, selection, value) == .success
        }, deleteSelection: {
            stillCurrent() && AXUIElementSetAttributeValue(field, text, "" as CFString) == .success
        })
    }
}

import AppKit

/// A menu row with independent actions. Close menu tracking before opening a modal dialog.
final class RecentTermRow: NSView {
    private let edit: () -> Void
    private let remove: () -> Void

    init(term: String, observations: Int, edit: @escaping () -> Void, remove: @escaping () -> Void) {
        self.edit = edit
        self.remove = remove
        let label = NSTextField(labelWithString: term)
        label.font = .menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        let width = min(360, max(260, ceil(label.intrinsicContentSize.width) + 92))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        autoresizingMask = [.width]
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 14, y: floor((30 - height) / 2), width: width - 92, height: height)
        label.autoresizingMask = [.width]
        label.toolTip = "\(term) · \(observations) user edits"
        addSubview(label)

        func addButton(_ symbol: String, _ name: String, _ action: Selector, offset: CGFloat) {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: name) ?? NSImage()
            let button = TermActionButton(image: image, target: self, action: action)
            button.frame = NSRect(x: width - offset, y: 2, width: 28, height: 26)
            button.autoresizingMask = [.minXMargin]
            button.isBordered = false
            button.contentTintColor = symbol == "trash" ? .systemRed : .systemBlue
            button.symbolConfiguration = .init(pointSize: 14, weight: .semibold)
            button.toolTip = "\(name) “\(term)”"
            button.setAccessibilityLabel("\(name) \(term)")
            addSubview(button)
        }
        addButton("pencil", "Edit", #selector(editPressed), offset: 70)
        addButton("trash", "Delete", #selector(deletePressed), offset: 40)
    }

    required init?(coder: NSCoder) { nil }

    private func dismissAndRun(_ action: @escaping () -> Void) {
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async { action() }
    }

    @objc private func editPressed() { dismissAndRun(edit) }
    @objc private func deletePressed() { dismissAndRun(remove) }
}

private final class TermActionButton: NSButton {
    override var allowsVibrancy: Bool { false }
}

import AppKit

_ = NSApplication.shared
let menu = NSMenu()
menu.autoenablesItems = false
var calls = [String]()
for term in ["Example", String(repeating: "W", count: 40)] {
    let item = menu.addItem(withTitle: term, action: nil, keyEquivalent: "")
    item.view = RecentTermRow(term: term, observations: 3,
                              edit: { calls.append("Edit " + term) },
                              remove: { calls.append("Delete " + term) })
}
for (index, action) in ["Edit", "Delete"].enumerated() {
    let item = menu.items[index]
    let row = item.view!
    let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
        precondition(row.window != nil && item.submenu == nil)
        let buttons = row.subviews.compactMap { $0 as? NSButton }
        precondition(buttons.count == 2)
        precondition(buttons.allSatisfy { $0.isEnabled && !$0.isBordered && !$0.showsBorderOnlyWhileMouseInside })
        precondition(buttons[0].contentTintColor == .systemBlue && buttons[1].contentTintColor == .systemRed)
        let label = row.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(label.frame.maxX <= buttons[0].frame.minX)
        precondition(buttons[0].frame.maxX <= buttons[1].frame.minX)
        precondition(buttons[1].frame.maxX <= row.bounds.maxX)
        precondition(buttons[index].accessibilityLabel() == action + " " + item.title)
        buttons[index].performClick(nil)
    }
    RunLoop.main.add(timer, forMode: .eventTracking)
    let timeout = Timer(timeInterval: 3, repeats: false) { _ in menu.cancelTracking() }
    RunLoop.main.add(timeout, forMode: .eventTracking)
    menu.popUp(positioning: item, at: NSPoint(x: 120, y: 280), in: nil)
    timeout.invalidate()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(calls.count == index + 1 && calls.last == action + " " + item.title)
}
print("Recent term menu buttons, focus dismissal and long label layout passed")

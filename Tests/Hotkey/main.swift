import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() { fatalError("FAILED: \(label)") }
}

// 1. Push-to-talk (hold > quickTapMaxDuration)
do {
    var sm = OptionKeyStateMachine()
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 1.0) == .start, "ptt start")
    check(!sm.handsFree, "ptt not handsFree")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 2.0) == .finish, "ptt finish")
}

// 2. Option + another key cancels push-to-talk
do {
    var sm = OptionKeyStateMachine()
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 1.0) == .start, "combo start")
    check(sm.keyDown(keyCode: 0, modifiersEmpty: false) == .cancel, "combo key cancel")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 1.2) == .none, "combo release ignored")
}

// 3. Single quick tap cancels silently
do {
    var sm = OptionKeyStateMachine()
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 1.0) == .start, "quick tap start")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 1.1) == .silentCancel, "quick tap silent cancel")
    check(!sm.handsFree, "quick tap not handsFree")
}

// 4. Double-tap enters hands-free, releasing 2nd tap keeps recording, pressing Option again finishes
do {
    var sm = OptionKeyStateMachine()
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 1.00) == .start, "dt tap1 down")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 1.10) == .silentCancel, "dt tap1 up")
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 1.25) == .start, "dt tap2 down")
    check(sm.handsFree, "dt handsFree active")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 1.35) == .none, "dt tap2 up keeps recording")
    check(sm.handsFree, "dt still handsFree after tap2 up")
    // Regular typing during hands-free does not cancel
    check(sm.keyDown(keyCode: 0, modifiersEmpty: true) == .none, "dt other key ignored")
    check(sm.handsFree, "dt still handsFree after other key")
    // Pressing Option stops hands-free
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 120.0) == .finish, "dt stop down")
    check(!sm.handsFree, "dt handsFree cleared")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 120.1) == .none, "dt stop up ignored")
}

// 5. Escape cancels hands-free recording
do {
    var sm = OptionKeyStateMachine()
    _ = sm.flagsChanged(alt: true, othersEmpty: true, at: 1.00)
    _ = sm.flagsChanged(alt: false, othersEmpty: true, at: 1.10)
    _ = sm.flagsChanged(alt: true, othersEmpty: true, at: 1.20)
    _ = sm.flagsChanged(alt: false, othersEmpty: true, at: 1.28)
    check(sm.handsFree, "esc handsFree active")
    check(sm.keyDown(keyCode: 53, modifiersEmpty: true) == .cancel, "esc cancels handsFree")
    check(!sm.handsFree, "esc clears handsFree")
}

// 6. Slow second tap does NOT enter hands-free
do {
    var sm = OptionKeyStateMachine()
    _ = sm.flagsChanged(alt: true, othersEmpty: true, at: 1.00)
    _ = sm.flagsChanged(alt: false, othersEmpty: true, at: 1.10)
    check(sm.flagsChanged(alt: true, othersEmpty: true, at: 2.00) == .start, "slow tap2 is normal start")
    check(!sm.handsFree, "slow tap2 not handsFree")
    check(sm.flagsChanged(alt: false, othersEmpty: true, at: 3.00) == .finish, "slow tap2 finishes on release")
}

// 7. resetHandsFree clears state when stopped via menu
do {
    var sm = OptionKeyStateMachine()
    _ = sm.flagsChanged(alt: true, othersEmpty: true, at: 1.00)
    _ = sm.flagsChanged(alt: false, othersEmpty: true, at: 1.10)
    _ = sm.flagsChanged(alt: true, othersEmpty: true, at: 1.20)
    _ = sm.flagsChanged(alt: false, othersEmpty: true, at: 1.28)
    check(sm.handsFree, "menu stop handsFree active")
    sm.resetHandsFree()
    check(!sm.handsFree, "menu stop cleared handsFree")
}

print("Hotkey state machine tests passed")

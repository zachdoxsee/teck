import Testing
@testable import TeccCore

struct KeyLayoutTests {
    private let german = KeyLayout(plain: ["7": 26, "q": 12], shifted: ["/": 26, "Q": 12], withCommand: ["7": 26, "q": 12])

    @Test func aPlainKeyNeedsNoShift() {
        #expect(german.key(for: "7", isCommand: true) == KeyLayout.Key(code: 26, needsShift: false))
        #expect(german.key(for: "7", isCommand: false) == KeyLayout.Key(code: 26, needsShift: false))
    }

    @Test func aShiftedSignIsFound() {
        #expect(german.key(for: "/", isCommand: true) == KeyLayout.Key(code: 26, needsShift: true))
        #expect(german.key(for: "?", isCommand: true) == nil)
    }

    /// Command-Shift-Q is not Command-Q.
    @Test func shiftIsNeverAddedToALetter() {
        #expect(german.key(for: "Q", isCommand: true) == nil)
    }

    /// Such as Dvorak with the keys of QWERTY for shortcuts.
    @Test func commandCanHaveItsOwnKeys() {
        let layout = KeyLayout(plain: ["c": 34], withCommand: ["c": 8])
        #expect(layout.key(for: "c", isCommand: true)?.code == 8)
        #expect(layout.key(for: "c", isCommand: false)?.code == 34)
    }
}

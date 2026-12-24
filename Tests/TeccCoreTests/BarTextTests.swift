import Synchronization
import Testing
@testable import TeccCore

struct BarTextTests {
    @Test func aSlowAIIsNamedOnlyWhileTeccWorks() {
        var text = BarText()
        text.isSlow("Claude")
        #expect(text.line.isEmpty)
        text.apply(.started)
        text.isSlow("Claude")
        #expect(text.line == "Claude is slow right now")
        text.willAct("Click “OK”")
        #expect(text.line == "Click “OK”")
        text.gaveWay(isPaused: true)
        text.isSlow("Claude")
        #expect(text.line.isEmpty)
    }

    @Test func itFollowsTheRequest() {
        var text = BarText()
        text.prepare()
        #expect(text.mode == .working)
        #expect(text.line == "Getting ready")
        text.apply(.started)
        #expect(text.line == "")
        text.willAct("Press “New” in “Notes”.")
        text.apply(.doing("press"))
        #expect(text.line == "Press “New” in “Notes”.")
        text.apply(.opening("“Mail”"))
        #expect(text.line == "Opening “Mail”")
        text.apply(.finished)
        #expect(text.mode == .done)
        #expect(text.line == "")
    }

    @Test func onlyTheLastWordsOfTheModelAreShown() {
        var text = BarText()
        text.prepare()
        text.apply(.says("I will open the note."))
        #expect(text.line == "Getting ready")
        text.willAct("Something")
        text.apply(.says("It is at "))
        text.apply(.says("10:30."))
        #expect(text.line == "Something")
        text.apply(.finished)
        #expect(text.mode == .answer)
        #expect(text.line == "It is at 10:30.")
    }

    @Test func anAnswerStaysWhenTheRequestIsDone() {
        var text = BarText()
        text.apply(.says("Let me look."))
        text.apply(.answers("It is\u{202E} 3 pm."))
        #expect(text.mode == .answer && text.line == "It is 3 pm.")
        text.apply(.finished)
        #expect(text.mode == .answer && text.line == "It is 3 pm.")
    }

    @Test func anAnswerWithNothingToReadIsNotShown() {
        var text = BarText()
        text.apply(.answers("\u{202E}"))
        #expect(text.mode == .done && text.line == "")
    }

    @Test func aNewRequestBeginsEmpty() {
        var text = BarText()
        text.apply(.says("Old"))
        text.prepare()
        text.apply(.finished)
        #expect(text.mode == .done)
    }

    @Test func longTextsAreCutToOneShortLine() {
        var text = BarText()
        text.willAct("Type in “Notes”.\nThe text:\n" + String(repeating: "x", count: 5000))
        #expect(text.line.hasPrefix("Type in “Notes”. The text"))
        #expect(text.line.count <= BarText.longest)
        #expect(!text.line.contains("\n"))
        for number in 0..<500 { text.apply(.says("word\(number)\n\n\n")) }
        text.apply(.finished)
        // An answer has more room, and its beginning says the most.
        #expect(text.line.count <= 380)
        #expect(text.line.hasPrefix("word0 word1"))
        #expect(text.line.hasSuffix("…"))
        #expect(!text.line.contains("\n"))
    }

    /// The user knows why, and a message about it only gets in the way.
    @Test(arguments: [StopReason.escape, .button, .pausedTooLong])
    func whatTheUserStoppedNeedsNoWords(_ reason: StopReason) {
        var text = BarText()
        text.willAct("Something")
        text.apply(.stopped(reason))
        #expect(text.mode == .asking)
        #expect(text.line == "")
    }

    @Test func aMovedMouseChangesNoWords() {
        var text = BarText()
        text.willAct("Click “Reply”")
        text.gaveWay(isPaused: false)
        #expect(text.mode == .givingWay)
        #expect(text.line == "Click “Reply”")
    }

    @Test func aFailureIsShown() {
        var text = BarText()
        text.willAct("Something")
        text.apply(.failed("No\u{202E} connection."))
        #expect(text.mode == .problem)
        #expect(text.line == "No connection.")
    }

    @Test func noWordsAreNoFailure() {
        var text = BarText()
        text.hears("")
        text.heardNothing()
        #expect(text.mode == .unheard)
        #expect(text.line == "")
    }

    @Test func itWaitsForTheUser() {
        var text = BarText()
        text.isAsking(true)
        #expect(text.line == "Waiting for you")
        text.isAsking(false)
        #expect(text.line == "")
        text.gaveWay(isPaused: false)
        #expect(text.mode == .givingWay)
        text.gaveWay(isPaused: true)
        #expect(text.mode == .paused)
        text.goesOn()
        #expect(text.mode == .working)
    }
}

private final class FakeStore: KeyStore {
    let key = Mutex<String?>(nil)
    let fails = Mutex(false)
    func hasKey() -> Bool { key.withLock { $0 != nil } }
    func read() throws(KeyStoreError) -> String? { key.withLock { $0 } }
    func save(_ key: String) throws(KeyStoreError) {
        if fails.withLock({ $0 }) { throw KeyStoreError(status: -25293) }
        self.key.withLock { $0 = key }
    }
    func remove() throws(KeyStoreError) {
        if fails.withLock({ $0 }) { throw KeyStoreError(status: -25293) }
        key.withLock { $0 = nil }
    }
}

struct KeyFormTests {
    private let store = FakeStore()
    private var form: KeyForm { KeyForm(store: store) }

    @Test func aKeyIsSavedAndRemoved() {
        #expect(form.status == "No key is stored.")
        #expect(form.save("  secret-1\n") == "The key is stored.")
        #expect(store.key.withLock { $0 } == "secret-1")
        #expect(form.status == "A key is stored.")
        #expect(form.remove() == "The key is removed.")
        #expect(form.status == "No key is stored.")
    }

    @Test func whatIsNoKeyIsNotSaved() {
        for input in ["", "  \n"] { #expect(form.save(input) == "Paste a key first.") }
        for input in ["two words", "a\nb", "kéy", "a\u{0}b"] {
            let message = form.save(input)
            #expect(message == "That is not a key: a key has only letters, digits and signs, without spaces.")
        }
        #expect(!store.hasKey())
    }

    @Test func aFailureNeverShowsTheKey() {
        store.fails.withLock { $0 = true }
        #expect(form.save("secret-1") == "The keychain did not store the key (error -25293).")
        #expect(form.remove() == "The keychain did not remove the key (error -25293).")
        #expect(KeyStoreError(status: -1).localizedDescription == "The keychain did not give the key (error -1).")
    }
}

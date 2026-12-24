import Synchronization
import Testing
@testable import TeccCore

struct BarTextTests {
    @Test func itFollowsTheRequest() {
        var text = BarText()
        text.prepare()
        #expect(text.status == "Getting ready…")
        text.apply(.started)
        #expect(text.status == "Working…")
        text.apply(.says("I will open "))
        text.apply(.says("the note."))
        #expect(text.status == "I will open the note.")
        text.willAct("Press “New” in “Notes”.")
        #expect(text.step == "Press “New” in “Notes”.")
        text.apply(.doing("press"))
        #expect(text.step == "Press “New” in “Notes”.")
        text.apply(.says("Next one."))
        #expect(text.status == "Next one.")
        text.apply(.finished)
        #expect(text.status == "Next one.")
        #expect(text.step == "Done.")
    }

    @Test func itSaysThatAnAppIsBeingOpened() {
        var text = BarText()
        text.willAct("Press “New” in “Notes”.")
        text.apply(.opening("“Mail”"))
        #expect(text.step == "Opening “Mail”…")
        // What the model says after this is about the next thing.
        text.apply(.says("Mail is next."))
        #expect(text.status == "Mail is next.")
    }

    @Test func aNewRequestBeginsEmpty() {
        var text = BarText()
        text.apply(.says("Old"))
        text.willAct("Old")
        text.prepare()
        text.apply(.says("New"))
        #expect(text.status == "New")
        #expect(text.step == "")
    }

    @Test func whatTheModelSaysIsCutToItsLatestPart() {
        var text = BarText()
        for number in 0..<500 { text.apply(.says("word\(number)\n\n\n")) }
        #expect(text.status.count <= BarText.longest)
        #expect(text.status.hasPrefix("…"))
        #expect(text.status.hasSuffix("word499"))
        #expect(!text.status.contains("\n"))
    }

    @Test func whatHappensIsCutToOneShortLine() {
        var text = BarText()
        text.willAct("Type in “Notes”.\nThe text, up to the end of this message:\n" + String(repeating: "x", count: 5000))
        #expect(text.step.hasPrefix("Type in “Notes”. The text"))
        #expect(text.step.count <= BarText.longest)
        #expect(!text.step.contains("\n"))
    }

    @Test func itSaysWhyItStopped() {
        for (reason, words) in [
            (StopReason.mouseMoved, "Stopped, because you moved the mouse."),
            (.doubleEscape, "Stopped, because you pressed Escape twice."),
            (.button, "Stopped."), (.connectionLost, "Stopped, because the connection was lost."),
            (.controllerEnded, "Stopped, because the part of Tecc that works the Mac ended unexpectedly."),
        ] {
            var text = BarText()
            text.willAct("Something")
            text.apply(.stopped(reason))
            #expect(text.status == words)
            #expect(text.step == "")
        }
    }

    @Test func itSaysThatItIsStillEnding() {
        var text = BarText()
        text.prepare()
        text.isEnding()
        #expect(text.status == "Still ending. If macOS is asking you something, answer that first.")
        text.apply(.stopped(.button))
        #expect(text.status == "Stopped.")
    }

    @Test func aFailureIsShown() {
        var text = BarText()
        text.willAct("Something")
        text.apply(.failed("No\u{202E} connection."))
        #expect(text.status == "No connection.")
        #expect(text.step == "")
    }

    @Test func itAsksForAnAnswer() {
        var text = BarText()
        text.isAsking(true)
        #expect(text.step == "Waiting for your answer.")
        text.isAsking(false)
        #expect(text.step == "")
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

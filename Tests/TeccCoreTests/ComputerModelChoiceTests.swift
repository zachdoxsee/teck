import Testing
@testable import TeccCore

@Suite struct ComputerModelChoiceTests {
    @Test func theArgumentCountsBeforeTheSavedOne() {
        #expect(ComputerModelChoice.chosen(arguments: ["Tecc"], saved: nil) == .opus)
        #expect(ComputerModelChoice.chosen(arguments: ["Tecc"], saved: "gemini-helium") == .helium)
        #expect(ComputerModelChoice.chosen(arguments: ["Tecc"], saved: "gone") == .opus)
        #expect(ComputerModelChoice.chosen(
            arguments: ["Tecc", "--measure", "--model", "gemini-4-carbon"], saved: "gemini-helium") == .carbon)
    }

    @Test func whatWasAskedForIsKnownEvenIfThereIsNoSuchModel() {
        #expect(ComputerModelChoice.named(in: ["Tecc"]) == nil)
        #expect(ComputerModelChoice.named(in: ["Tecc", "--model", "x"]) == "x")
        #expect(ComputerModelChoice.named(in: ["Tecc", "--model"]) == "")
    }
}

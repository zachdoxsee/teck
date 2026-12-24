import Testing
@testable import TeccCore

struct QuestionTests {
    @Test(arguments: [
        "What time is it", "what’s on my screen?", "How many tabs are open", "Is the Wi-Fi on?", "Do I have mail?",
        "Look at this page. Who wrote it?",
    ])
    func aQuestionIsNoticed(_ request: String) { #expect(Question.isAsked(in: request)) }

    @Test(arguments: ["Open Safari", "Can you open Safari?", "Could you please close this window?", "Do it", "", "?"])
    func aRequestIsNoQuestion(_ request: String) { #expect(!Question.isAsked(in: request)) }
}

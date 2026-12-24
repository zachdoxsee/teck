import Testing
@testable import TeccCore

@Test func listsMissingAccessInPlainWords() {
    let s = PermissionStatus(accessibility: false, input: true, screen: false, listening: true)
    #expect(s.missing == ["Device Control and Data Access", "Screen Recording"])
}

@Test func listsMissingInputAccessByName() {
    let s = PermissionStatus(accessibility: true, input: false, screen: true, listening: true)
    #expect(s.missing == ["Keyboard and Mouse Control"])
}

@Test func listsNothingWhenAllAccessIsGranted() {
    let s = PermissionStatus(accessibility: true, input: true, screen: true, listening: true)
    #expect(s.missing.isEmpty)
}

@Test func itSaysWhereToTurnOnWhatWasDenied() {
    let all = PermissionStatus(accessibility: false, input: false, screen: false, listening: false).help
    #expect(all == "If macOS does not ask, or you chose Deny before, turn on Tecc in System Settings, Privacy & Security: "
        + "Device Control and Data Access, Screen & System Audio Recording, Input Monitoring. "
        + "If it is still listed here after that, quit and reopen Tecc.")
    let input = PermissionStatus(accessibility: true, input: false, screen: true, listening: true).help
    #expect(input?.contains("Privacy & Security: Device Control and Data Access. If") == true)
    #expect(PermissionStatus(accessibility: true, input: true, screen: true, listening: true).help == nil)
}

@Test func inputMonitoringIsListedButDoesNotHoldBackATask() {
    let s = PermissionStatus(accessibility: false, input: true, screen: true, listening: false)
    #expect(s.missing == ["Device Control and Data Access", "Input Monitoring"])
    #expect(s.missingToStart == ["Device Control and Data Access"])
}

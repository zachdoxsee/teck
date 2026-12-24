import Testing
@testable import TeccCore

@Test func listsMissingAccessInPlainWords() {
    let s = PermissionStatus(accessibility: false, input: true, screen: false, listening: true)
    #expect(s.missing == ["Accessibility", "Screen Recording"])
}

@Test func listsMissingInputAccessByName() {
    let s = PermissionStatus(accessibility: true, input: false, screen: true, listening: true)
    #expect(s.missing == ["Keyboard and Mouse Control"])
}

@Test func listsNothingWhenAllAccessIsGranted() {
    let s = PermissionStatus(accessibility: true, input: true, screen: true, listening: true)
    #expect(s.missing.isEmpty)
}

@Test func inputMonitoringIsListedButDoesNotHoldBackATask() {
    let s = PermissionStatus(accessibility: false, input: true, screen: true, listening: false)
    #expect(s.missing == ["Accessibility", "Input Monitoring"])
    #expect(s.missingToStart == ["Accessibility"])
}

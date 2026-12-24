import Darwin
import Testing
@testable import TeccCore

struct ControllerGroupTests {
    /// 500 leads the controller's group and started 501. 600 and 700 are other
    /// programs, and nothing else can be looked up.
    private let group = ControllerGroup(own: 42) { [500: 500, 501: 500, 600: 600, 700: 600][$0] ?? -1 }

    @Test func onlyItsOwnGroupIsTheController() {
        group.set(leader: 500)
        #expect(group.posted(500))
        #expect(group.posted(501))
        for pid: Int64 in [600, 700] { #expect(!group.posted(pid)) }
    }

    @Test(arguments: [0, -1, -500, 999, .max, .min, 1 << 32, (1 << 32) + 500])
    func whatCannotBeLookedUpCountsAsTheUser(pid: Int64) {
        group.set(leader: 500)
        #expect(!group.posted(pid))
        #expect(!ControllerGroup(own: 42) { _ in -1 }.posted(pid))
    }

    @Test func withoutAControllerEverythingCountsAsTheUser() {
        for pid: Int64 in [0, 500, 501, 600] { #expect(!group.posted(pid)) }
        group.set(leader: 500)
        group.set(leader: nil)
        for pid: Int64 in [0, 500, 501, 600] { #expect(!group.posted(pid)) }
    }

    /// What Tecc sends itself, with or without a controller.
    @Test func teccsOwnEventsAreNotTheUsers() {
        #expect(group.posted(42))
        group.set(leader: 500)
        #expect(group.posted(42))
        #expect(!group.posted(43))
        #expect(!group.posted(42 + (1 << 32)))
    }

    @Test func itAsksTheSystem() {
        let group = ControllerGroup()
        group.set(leader: getpgrp())
        #expect(group.posted(Int64(getpid())))
        #expect(!group.posted(1))
        #expect(!group.posted(0))
    }
}

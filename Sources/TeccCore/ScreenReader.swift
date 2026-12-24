import CoreGraphics

/// Asks macOS what is on the screen. Nothing it does may change anything there.
public protocol ScreenReader: Sendable {
    /// What is at this place, in the coordinates of `Display`, or without one
    /// what has the keyboard: the selected control and the button that Return
    /// presses.
    ///
    /// `controls` lists parents before their children, so that the last one is
    /// what a click lands on. It is empty if macOS says nothing. `bundleID` is
    /// that of the app there all the same, and for an excluded app nothing
    /// else is read. `stateID` does not matter.
    ///
    /// Throws when it got only a part, since a missing button would not show.
    func read(at point: CGPoint?) async throws -> ScreenState

    /// The bundle ID of the app that has the keyboard, by the same rule as
    /// `read(at: nil)`. Nil if it is not known.
    func typingApp() async -> String?
}

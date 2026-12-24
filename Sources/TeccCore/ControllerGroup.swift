import Darwin
import Synchronization

/// Which input events the controller posted itself. All others count as the
/// user's: mouse and keyboard tools can post again, under their own process ID,
/// what the user does. Safe to use from any thread, and quick.
public final class ControllerGroup: Sendable {
    /// The controller leads a process group of its own, which also holds the
    /// processes it started. Nil while there is none.
    private let leader = Mutex<pid_t?>(nil)
    private let group: @Sendable (pid_t) -> pid_t

    public convenience init() { self.init { getpgid($0) } }

    init(group: @escaping @Sendable (pid_t) -> pid_t) { self.group = group }

    public func set(leader: pid_t?) { self.leader.withLock { $0 = leader } }

    /// `sourcePID` as the event carries it. 0 means hardware.
    public func posted(_ sourcePID: Int64) -> Bool {
        // `getpgid(0)` would be Tecc's own group.
        guard let pid = pid_t(exactly: sourcePID), pid > 0, let leader = leader.withLock({ $0 }) else { return false }
        return group(pid) == leader
    }
}

import Carbon
import Darwin
import Foundation
import Security
import TeccCore

/// Runs the controller as a child process on 127.0.0.1, with a certificate and
/// token of its own for each launch.
///
/// The child watches a pipe that only this app holds. However the app ends,
/// also by a crash or force quit, macOS closes the pipe and the child stops
/// and deletes its files.
@MainActor
final class ControllerProcess {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// One start of the controller, from its first step on.
    @MainActor
    private final class Launch {
        let directory: URL
        let lifeline = Pipe()
        let certificateStopper = LocalCertificate.Stopper()
        /// Nil until the certificate is made.
        var process: Process?
        var isReady = false

        init(directory: URL) { self.directory = directory }
    }

    private static let startLimit = Duration.seconds(20)
    private static let stopLimit = 2.5

    private let controller: URL
    /// Kept up to date, so that others can tell the controller's input from the user's.
    private let group: ControllerGroup
    private var launch: Launch?
    /// Controllers that are being ended in the background.
    private let endings = DispatchGroup()

    /// Whether there is a controller process, ready or still starting.
    var isRunning: Bool { launch?.process?.isRunning == true }

    /// Called when the controller ends by itself after `start()` returned, for
    /// example because it crashed. `start()` works again from then on.
    var onUnexpectedEnd: (() -> Void)?

    /// `controller` holds NOCA and its Python, as made by controller/setup.sh.
    init(group: ControllerGroup, controller: URL = ControllerProcess.installed) {
        self.group = group
        self.controller = controller
    }

    /// The copy inside the app. Development builds have none and use the repo's.
    static var installed: URL {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Resources/controller")
        #if DEBUG
        if !FileManager.default.fileExists(atPath: bundled.path) {
            return URL(filePath: #filePath).appending(path: "../../../controller").standardizedFileURL
        }
        #endif
        return bundled
    }

    /// Returns once the controller is ready, or throws and leaves nothing running.
    func start() async throws -> NOCAClient {
        guard launch == nil else { throw Failure("The controller is already running.") }
        guard FileManager.default.fileExists(atPath: controller.appending(path: "venv/.tecc-ready").path) else {
            throw Failure("The controller is not installed. Run controller/setup.sh and build again.")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let launch = Launch(directory: directory)
        self.launch = launch
        do {
            // Two controllers must never work the Mac at once.
            await withCheckedContinuation { done in endings.notify(queue: .global()) { @Sendable in done.resume() } }
            let certificate = try await Self.makeCertificate(in: directory, launch.certificateStopper)
            guard self.launch === launch else { throw Self.stopped }
            let (client, process) = try run(launch, certificate)
            try await waitUntilReady(client, process, launch)
            return client
        } catch {
            // A stop() during the wait may already have been followed by another start().
            guard self.launch === launch else {
                // stop() deletes the directory, but perhaps while the
                // certificate was still being written to it.
                if launch.process == nil { try? FileManager.default.removeItem(at: directory) }
                throw Self.stopped
            }
            stop()
            throw error
        }
    }

    /// Returns at once. The controller is ended and its files are deleted in
    /// the background, by force after a few seconds.
    func stop() {
        guard let launch else { return }
        self.launch = nil
        end(launch)
    }

    /// `stop()` for an app that is about to quit: blocks until the controller
    /// is gone, normally for a fraction of a second and never for long.
    func stopBeforeQuitting() {
        stop()
        _ = endings.wait(timeout: .now() + Self.stopLimit + 1)
    }

    private static let stopped = Failure("The controller was stopped.")
    private static let endedEarly = Failure("The controller ended while starting.")

    private func run(_ launch: Launch, _ certificate: LocalCertificate) throws -> (NOCAClient, Process) {
        let token = try Self.makeToken()
        let tokenFile = launch.directory.appending(path: "token")
        guard FileManager.default.createFile(
            atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]
        ) else { throw Failure("The controller's token could not be stored.") }
        let port = try Self.freePort()

        let process = Process()
        process.executableURL = controller.appending(path: "venv/bin/python3.12")
        // -P keeps the current directory out of Python's search path.
        process.arguments = ["-P", "-c", Self.launcher]
        process.currentDirectoryURL = launch.directory
        process.environment = environment(launch.directory, certificate, tokenFile: tokenFile, port: port)
        process.standardInput = launch.lifeline
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.processEnded(launch) }
        }
        try process.run()
        launch.process = process
        group.set(leader: process.processIdentifier)
        return (NOCAClient(
            baseURL: URL(string: "https://127.0.0.1:\(port)")!, token: token, trustedCertificate: certificate.der,
            // It may only be called on the main thread.
            isKeyboardProtected: { await MainActor.run { IsSecureEventInputEnabled() } }
        ), process)
    }

    /// An end before the controller was ready is left to `start()`.
    private func processEnded(_ launch: Launch) {
        guard self.launch === launch, launch.isReady else { return }
        self.launch = nil
        end(launch)
        onUnexpectedEnd?()
    }

    private func end(_ launch: Launch) {
        group.set(leader: nil)
        launch.certificateStopper.stop()
        try? launch.lifeline.fileHandleForWriting.close()
        let process = launch.process, directory = launch.directory, seconds = Self.stopLimit
        DispatchQueue.global(qos: .userInitiated).async(group: endings) { @Sendable in
            if let process {
                let limit = Date(timeIntervalSinceNow: seconds)
                while process.isRunning, Date.now < limit { usleep(20_000) }
                // The launcher made the child the leader of its own group,
                // which also holds the processes it started. After a crash,
                // some of these may be left.
                kill(-process.processIdentifier, SIGKILL)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func waitUntilReady(_ client: NOCAClient, _ process: Process, _ launch: Launch) async throws {
        let clock = ContinuousClock()
        let end = clock.now + Self.startLimit
        var problem = "it did not answer"
        while clock.now < end {
            var isReady = false
            do {
                let parts = try await client.partsNotReady()
                isReady = parts == nil
                problem = "not ready: " + (parts ?? []).joined(separator: ", ")
            } catch {
                // Normal while Python is still loading.
            }
            guard self.launch === launch else { throw Self.stopped }
            // From here on, processEnded() deals with an end.
            launch.isReady = isReady
            guard process.isRunning else { throw Self.endedEarly }
            if isReady { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("The controller did not start in time (\(problem)).")
    }

    /// Not on the main thread, since it can take a moment.
    private nonisolated static func makeCertificate(
        in directory: URL, _ stopper: LocalCertificate.Stopper
    ) async throws -> LocalCertificate {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(with: Result { try LocalCertificate.create(in: directory, stopper: stopper) })
            }
        }
    }

    // MARK: - What the child gets

    private func environment(
        _ directory: URL, _ certificate: LocalCertificate, tokenFile: URL, port: UInt16
    ) -> [String: String] {
        [
            "PATH": "/usr/bin:/bin",
            "TMPDIR": directory.path,
            "PYTHONPATH": controller.appending(path: "noca/controllers").path,
            // Files written into the app would break its signature.
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONNOUSERSITE": "1",
            "NOCA_SERVICE_AUTH_TOKEN_FILE": tokenFile.path,
            "NOCA_SERVICE_TLS_CERT_FILE": certificate.certificateFile.path,
            "NOCA_SERVICE_TLS_KEY_FILE": certificate.keyFile.path,
            "NOCA_SERVICE_AUTH_PUBLIC_DOCS": "false",
            "COMPUTER_INTERACTION_HOST": "127.0.0.1",
            "COMPUTER_INTERACTION_PORT": String(port),
            "COMPUTER_INTERACTION_LOG_LEVEL": "WARNING",
            // Its largest value. Bigger pictures of the screen go to the disk.
            "INLINE_IMAGE_BYTES_MAX": "100663296",
        ]
    }

    /// Runs the controller until standard input closes, then deletes its files
    /// and ends itself and every process it started.
    private static let launcher = """
        import os, shutil, signal, sys, threading, time

        directory = os.getcwd()
        os.setpgid(0, 0)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))

        def clean():
            shutil.rmtree(directory, ignore_errors=True)

        def watch():
            while os.read(0, 64):
                pass
            os.kill(os.getpid(), signal.SIGTERM)
            time.sleep(2)
            clean()
            os.killpg(0, signal.SIGKILL)

        threading.Thread(target=watch, daemon=True).start()
        try:
            from computer_controller.run_server import main
            main()
        finally:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            clean()
            os.killpg(0, signal.SIGKILL)
        """

    /// 32 random bytes from the system, as text.
    private static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw Failure("The controller's token could not be made.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// A port that is free now. Should another program take it first, the child
    /// ends, and the client does not trust whoever answers instead.
    private static func freePort() throws -> UInt16 {
        let failure = Failure("There is no free port for the controller.")
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard found else { throw failure }
        return UInt16(bigEndian: address.sin_port)
    }
}

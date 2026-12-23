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

    private struct Running {
        let process: Process
        let lifeline: Pipe
        let directory: URL
    }

    private static let startLimit = Duration.seconds(20)
    private static let stopLimit = 2.5

    private let controller: URL
    private var running: Running?

    /// `controller` holds NOCA and its Python, as made by controller/setup.sh.
    init(controller: URL = ControllerProcess.installed) {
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
        guard running == nil else { throw Failure("The controller is already running.") }
        guard FileManager.default.fileExists(atPath: controller.appending(path: "venv/.tecc-ready").path) else {
            throw Failure("The controller is not installed. Run controller/setup.sh and build again.")
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let client: NOCAClient
        let process = Process()
        do {
            let certificate = try LocalCertificate.create(in: directory)
            let token = try Self.makeToken()
            let tokenFile = directory.appending(path: "token")
            guard FileManager.default.createFile(
                atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]
            ) else { throw Failure("The controller's token could not be stored.") }
            let port = try Self.freePort()

            let lifeline = Pipe()
            process.executableURL = controller.appending(path: "venv/bin/python3.12")
            // -P keeps the current directory out of Python's search path.
            process.arguments = ["-P", "-c", Self.launcher]
            process.currentDirectoryURL = directory
            process.environment = environment(directory, certificate, tokenFile: tokenFile, port: port)
            process.standardInput = lifeline
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            running = Running(process: process, lifeline: lifeline, directory: directory)
            client = NOCAClient(
                baseURL: URL(string: "https://127.0.0.1:\(port)")!, token: token, trustedCertificate: certificate.der
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }

        do {
            try await waitUntilReady(client, process)
        } catch {
            // A stop() during the wait may already have been followed by another start().
            if running?.process === process { stop() }
            throw error
        }
        return client
    }

    /// Ends the controller and deletes its files. Waits for at most a few seconds.
    func stop() {
        guard let running else { return }
        self.running = nil
        try? running.lifeline.fileHandleForWriting.close()
        let end = Date(timeIntervalSinceNow: Self.stopLimit)
        while running.process.isRunning, Date.now < end { usleep(20_000) }
        if running.process.isRunning {
            // The launcher made the child the leader of its own group, which
            // also holds the processes it started.
            let child = running.process.processIdentifier
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
        }
        try? FileManager.default.removeItem(at: running.directory)
    }

    private func waitUntilReady(_ client: NOCAClient, _ process: Process) async throws {
        let clock = ContinuousClock()
        let end = clock.now + Self.startLimit
        var problem = "it did not answer"
        while clock.now < end {
            do {
                let parts = try await client.partsNotReady()
                guard running?.process === process else { throw Failure("The controller was stopped.") }
                guard let parts else { return }
                problem = "not ready: " + parts.joined(separator: ", ")
            } catch let failure as Failure {
                throw failure
            } catch {
                // Normal while Python is still loading.
            }
            guard running?.process === process else { throw Failure("The controller was stopped.") }
            guard process.isRunning else { throw Failure("The controller ended while starting.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("The controller did not start in time (\(problem)).")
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

    /// Runs the controller until standard input closes, then deletes its files.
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
            clean()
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

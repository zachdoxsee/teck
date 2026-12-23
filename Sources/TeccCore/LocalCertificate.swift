import Foundation
import Synchronization

/// A short-lived certificate for one controller on 127.0.0.1.
///
/// Made with macOS's own openssl, which only writes files, so nothing ever
/// reaches a keychain.
public struct LocalCertificate: Sendable {
    public let certificateFile, keyFile: URL
    /// The certificate itself, for `NOCAClient` to compare with.
    public let der: Data

    public struct CreationFailed: LocalizedError {
        public let errorDescription: String? = "The controller's certificate could not be made."
    }

    /// Ends the openssl of one `create`, from any thread.
    public final class Stopper: Sendable {
        private struct State {
            var isStopped = false
            var openssl: pid_t?
        }
        private let state = Mutex(State())

        public init() {}

        /// Returns at once. That `create` fails, also if it has yet to begin.
        public func stop() {
            state.withLock { state in
                state.isStopped = true
                if let openssl = state.openssl { kill(openssl, SIGKILL) }
            }
        }

        fileprivate func run(_ openssl: Process) throws {
            try state.withLock { state in
                guard !state.isStopped else { throw CreationFailed() }
                try openssl.run()
                state.openssl = openssl.processIdentifier
            }
        }

        /// From here on, its process ID may belong to another program.
        fileprivate func ended() { state.withLock { $0.openssl = nil } }
    }

    /// `directory` must be readable by this user only.
    public static func create(in directory: URL, stopper: Stopper = Stopper()) throws -> LocalCertificate {
        try create(in: directory, openssl: URL(filePath: "/usr/bin/openssl"), limit: 10, stopper: stopper)
    }

    /// `limit` is in seconds. A slower openssl is ended.
    static func create(
        in directory: URL, openssl program: URL, limit: Double, stopper: Stopper = Stopper()
    ) throws -> LocalCertificate {
        let certificateFile = directory.appending(path: "certificate.pem")
        let keyFile = directory.appending(path: "key.pem")
        let settings = directory.appending(path: "openssl.cnf")
        // Created first, so that openssl fills files that are already private.
        for file in [certificateFile, keyFile, settings] {
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CreationFailed() }
        }
        try Data("""
            [req]
            prompt = no
            distinguished_name = name
            x509_extensions = extensions
            [name]
            CN = 127.0.0.1
            [extensions]
            subjectAltName = IP:127.0.0.1
            basicConstraints = critical, CA:FALSE
            extendedKeyUsage = serverAuth
            """.utf8).write(to: settings)

        let openssl = Process()
        openssl.executableURL = program
        openssl.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "30",
            "-config", settings.path, "-keyout", keyFile.path, "-out", certificateFile.path,
        ]
        openssl.environment = ["PATH": "/usr/bin:/bin"]
        openssl.standardInput = FileHandle.nullDevice
        openssl.standardOutput = FileHandle.nullDevice
        openssl.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        openssl.terminationHandler = { _ in
            stopper.ended()
            ended.signal()
        }
        try stopper.run(openssl)
        guard ended.wait(timeout: .now() + limit) == .success else {
            kill(openssl.processIdentifier, SIGKILL)
            ended.wait()
            throw CreationFailed()
        }

        let base64 = try String(contentsOf: certificateFile, encoding: .utf8)
            .split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard openssl.terminationStatus == 0, let der = Data(base64Encoded: base64), !der.isEmpty
        else { throw CreationFailed() }
        return LocalCertificate(certificateFile: certificateFile, keyFile: keyFile, der: der)
    }
}

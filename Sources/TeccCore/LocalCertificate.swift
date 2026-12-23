import Foundation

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

    /// `directory` must be readable by this user only.
    public static func create(in directory: URL) throws -> LocalCertificate {
        try create(in: directory, openssl: URL(filePath: "/usr/bin/openssl"), limit: 10)
    }

    /// `limit` is in seconds. A slower openssl is ended.
    static func create(in directory: URL, openssl program: URL, limit: Double) throws -> LocalCertificate {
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
        openssl.terminationHandler = { _ in ended.signal() }
        try openssl.run()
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

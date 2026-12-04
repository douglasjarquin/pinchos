import Foundation
import XCTest

/// Fail-closed regressions for `site/public/install.sh` (#163), run against
/// local `file://` release fixtures. Nothing here is signed, so every case
/// must stop before anything reaches the install directory.
final class InstallScriptTests: XCTestCase {
    private let version = "9.9.9"
    private var artifact: String { "Pinchos-\(version)-macos-arm64.zip" }
    private let fixtureCLI = """
        #!/bin/bash
        if [ "${PINCHOS_FIXTURE_SMOKE_FAILS:-0}" = "1" ]; then
          exit 1
        fi
        printf '%s\\n' "${HOME}/.config/pinchos/pinchos.toml"
        """
    private var fixture: URL!
    private var dist: URL { fixture.appendingPathComponent("dist") }
    private var installDir: URL { fixture.appendingPathComponent("install") }

    override func setUpWithError() throws {
        fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installDir, withIntermediateDirectories: true)
        // An unsigned but well-formed bundle: only the signature gate can stop it.
        let bundle = fixture.appendingPathComponent("bundle/Pinchos.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let cli = bundle.appendingPathComponent("pinchos")
        try fixtureCLI.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "Pinchos.app", dist.appendingPathComponent(artifact).path],
                in: fixture.appendingPathComponent("bundle"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixture)
    }

    func testSidecarNamingAnotherFileIsRejectedBeforeExtraction() throws {
        // `shasum -c` would verify /bin/ls here and report OK.
        try writeSidecar(run("/usr/bin/shasum", ["-a", "256", "/bin/ls"]))
        let result = try install()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("checksum file is not"), result.output)
        XCTAssertFalse(result.output.contains("Extracting"), result.output)
        try assertNothingInstalled()
    }

    func testMalformedSidecarsAreRejected() throws {
        let digest = try artifactDigest()
        for sidecar in [
            "",
            "\(digest)  \(artifact)\n\(digest)  \(artifact)\n",
            "\(digest) *\(artifact)\n",
            "\(digest)  dist/\(artifact)\n",
            "\(digest.uppercased())  \(artifact)\n",
            // Byte-level variants that command substitution would normalize away.
            "\(digest)  \(artifact)",
            "\(digest)  \(artifact)\n\n",
            "\(digest)  \(artifact)\r\n",
            "\(digest)  \(artifact)\u{0}\n",
            "\(digest.prefix(32))\u{0}\(digest.dropFirst(32))  \(artifact)\n"
        ] {
            try writeSidecar(sidecar)
            let result = try install()
            XCTAssertNotEqual(result.status, 0, "accepted sidecar: \(sidecar.debugDescription)")
            XCTAssertFalse(result.output.contains("Extracting"), "sidecar \(sidecar.debugDescription): \(result.output)")
        }
        try assertNothingInstalled()
    }

    func testDigestMismatchIsRejected() throws {
        try writeSidecar(String(repeating: "0", count: 64) + "  \(artifact)\n")
        let result = try install()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("SHA-256 mismatch"), result.output)
        try assertNothingInstalled()
    }

    func testValidChecksumStillRequiresASignature() throws {
        try writeSidecar("\(try artifactDigest())  \(artifact)\n")
        let result = try install()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("\(artifact): OK"), result.output)
        XCTAssertTrue(result.output.contains("signature verification failed"), result.output)
        try assertNothingInstalled()
    }

    func testFailedSmokeCheckPreservesExistingInstallAndCleansStaging() throws {
        try writeSidecar("\(try artifactDigest())  \(artifact)\n")
        let originalCLI = "#!/bin/bash\necho original\n"
        try installExistingApp(cliContents: originalCLI)
        let shimBin = try writeSignatureShims()

        let result = try install(
            path: shimBin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            extraEnvironment: ["PINCHOS_FIXTURE_SMOKE_FAILS": "1"]
        )

        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("CLI smoke check"), result.output)
        XCTAssertEqual(try String(contentsOf: installedCLI(), encoding: .utf8), originalCLI)
        let contents = try FileManager.default.contentsOfDirectory(atPath: installDir.path)
        XCTAssertEqual(contents, ["Pinchos.app"], "installer left staging or backup files behind")
    }

    func testFailedSmokeCheckOnFreshInstallLeavesNothingBehind() throws {
        try writeSidecar("\(try artifactDigest())  \(artifact)\n")
        let shimBin = try writeSignatureShims()

        let result = try install(
            path: shimBin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            extraEnvironment: ["PINCHOS_FIXTURE_SMOKE_FAILS": "1"]
        )

        XCTAssertNotEqual(result.status, 0, result.output)
        try assertNothingInstalled()
    }

    func testPassingSmokeCheckUpgradesExistingInstallAndRemovesBackup() throws {
        try writeSidecar("\(try artifactDigest())  \(artifact)\n")
        try installExistingApp(cliContents: "#!/bin/bash\necho original\n")
        let shimBin = try writeSignatureShims()

        let result = try install(path: shimBin.path + ":/usr/bin:/bin:/usr/sbin:/sbin")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try String(contentsOf: installedCLI(), encoding: .utf8), fixtureCLI)
        let contents = try FileManager.default.contentsOfDirectory(atPath: installDir.path)
        XCTAssertEqual(contents, ["Pinchos.app"], "installer left staging or backup files behind")
    }

    // MARK: - Helpers

    private func artifactDigest() throws -> String {
        let line = try run("/usr/bin/shasum", ["-a", "256", artifact], in: dist)
        return String(line.prefix(64))
    }

    private func writeSidecar(_ contents: String) throws {
        try Data(contents.utf8).write(to: dist.appendingPathComponent("\(artifact).sha256"))
    }

    private func installedCLI() -> URL {
        installDir.appendingPathComponent("Pinchos.app/Contents/MacOS/pinchos")
    }

    private func installExistingApp(cliContents: String) throws {
        let bundle = installDir.appendingPathComponent("Pinchos.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try writeExecutable(cliContents, at: bundle.appendingPathComponent("pinchos"))
    }

    private func writeSignatureShims() throws -> URL {
        let bin = fixture.appendingPathComponent("shim-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let codesignScript = """
            #!/bin/bash
            for arg in "$@"; do
              if [ "$arg" = "-dvv" ]; then
                echo 'Authority=Developer ID Application: Test' >&2
              fi
            done
            exit 0
            """
        let spctlScript = """
            #!/bin/bash
            exit 0
            """
        try writeExecutable(codesignScript, at: bin.appendingPathComponent("codesign"))
        try writeExecutable(spctlScript, at: bin.appendingPathComponent("spctl"))
        return bin
    }

    private func writeExecutable(_ contents: String, at url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func assertNothingInstalled(file: StaticString = #filePath, line: UInt = #line) throws {
        let contents = try FileManager.default.contentsOfDirectory(atPath: installDir.path)
        XCTAssertEqual(contents, [], "installer left files behind", file: file, line: line)
    }

    private func install(
        path: String = "/usr/bin:/bin:/usr/sbin:/sbin",
        extraEnvironment: [String: String] = [:]
    ) throws -> (status: Int32, output: String) {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("site/public/install.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var environment = [
            "PATH": path,
            "HOME": fixture.path,
            "TMPDIR": fixture.path,
            "PINCHOS_VERSION": version,
            "PINCHOS_BASE_URL": dist.absoluteString,
            "PINCHOS_INSTALL_DIR": installDir.path
        ]
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String], in directory: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(executable) \(arguments) failed")
        return output
    }
}

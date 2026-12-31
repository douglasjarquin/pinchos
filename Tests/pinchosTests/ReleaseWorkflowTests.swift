import Foundation
import XCTest

/// Deterministic release-gate coverage for the tag-driven release workflow.
/// These tests never use real Apple signing material or contact GitHub.
final class ReleaseWorkflowTests: XCTestCase {
    private var fixture: URL!

    override func setUpWithError() throws {
        fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-release-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixture)
    }

    func testValidateTagAcceptsOnlyStrictSemver() throws {
        let valid = try runRelease(["validate-tag", "v0.1.0"])
        XCTAssertEqual(valid.status, 0, valid.output)
        XCTAssertEqual(valid.output.trimmingCharacters(in: .whitespacesAndNewlines), "0.1.0")

        for tag in ["1.2.3", "v1.2", "v01.2.3", "v1.2.3-beta", "v1.2.3+build", "v1.2.x"] {
            let result = try runRelease(["validate-tag", tag])
            XCTAssertNotEqual(result.status, 0, "accepted invalid tag \(tag)")
            XCTAssertTrue(result.output.contains("strict semver"), result.output)
        }
    }

    func testMissingSecretsFailClosedWithoutPrintingValues() throws {
        let missing = try runRelease(["check-secrets"])
        XCTAssertNotEqual(missing.status, 0)
        for name in Self.requiredSecrets {
            XCTAssertTrue(missing.output.contains(name), missing.output)
        }

        let secretValues = [
            "MACOS_SIGNING_CERT_P12_B64": "certificate-sentinel",
            "MACOS_SIGNING_CERT_PASSWORD": "password-sentinel",
            "APPLE_NOTARY_KEY_P8_B64": "key-sentinel",
            "APPLE_NOTARY_KEY_ID": "key-id-sentinel",
            "APPLE_NOTARY_ISSUER_ID": "issuer-sentinel"
        ]
        let present = try runRelease(["check-secrets"], extraEnvironment: secretValues)
        XCTAssertEqual(present.status, 0, present.output)
        for value in secretValues.values {
            XCTAssertFalse(present.output.contains(value), present.output)
        }
    }

    func testBundleVersionMismatchFailsClosed() throws {
        let matching = fixture.appendingPathComponent("matching/Pinchos.app/Contents")
        try writeBundle(at: matching, shortVersion: "0.1.0", bundleVersion: "0.1.0")
        let good = try runRelease(["verify-bundle", matching.deletingLastPathComponent().path, "0.1.0"])
        XCTAssertEqual(good.status, 0, good.output)

        let mismatched = fixture.appendingPathComponent("mismatched/Pinchos.app/Contents")
        try writeBundle(at: mismatched, shortVersion: "0.1.0", bundleVersion: "0.0.9")
        let bad = try runRelease(["verify-bundle", mismatched.deletingLastPathComponent().path, "0.1.0"])
        XCTAssertNotEqual(bad.status, 0)
        XCTAssertTrue(bad.output.contains("bundle version mismatch"), bad.output)

        let wrongID = fixture.appendingPathComponent("wrong-id/Pinchos.app/Contents")
        try writeBundle(at: wrongID, shortVersion: "0.1.0", bundleVersion: "0.1.0", bundleID: "com.example.other")
        let badID = try runRelease(["verify-bundle", wrongID.deletingLastPathComponent().path, "0.1.0"])
        XCTAssertNotEqual(badID.status, 0)
        XCTAssertTrue(badID.output.contains("bundle identifier mismatch"), badID.output)
    }

    func testReleaseConflictCheckFailsOnAnyExistingRelease() throws {
        let shims = fixture.appendingPathComponent("curl-shims")
        try FileManager.default.createDirectory(at: shims, withIntermediateDirectories: true)
        try writeExecutable(curlShim(status: "200", body: #"{"tag_name":"v0.1.0","assets":[]}"#), at: shims.appendingPathComponent("curl"))
        let existing = try runRelease(
            ["check-release-conflict", "v0.1.0"],
            path: shims.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            extraEnvironment: ["GITHUB_REPOSITORY": "douglasjarquin/pinchos", "GITHUB_TOKEN": "dummy"]
        )
        XCTAssertNotEqual(existing.status, 0)
        XCTAssertTrue(existing.output.contains("already exists"), existing.output)

        try writeExecutable(curlShim(status: "404", body: #"{"message":"Not Found"}"#), at: shims.appendingPathComponent("curl"))
        let absent = try runRelease(
            ["check-release-conflict", "v0.1.0"],
            path: shims.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            extraEnvironment: ["GITHUB_REPOSITORY": "douglasjarquin/pinchos", "GITHUB_TOKEN": "dummy"]
        )
        XCTAssertEqual(absent.status, 0, absent.output)
    }

    func testArtifactChecksumOrderingAndMutationGuard() throws {
        let script = try String(contentsOf: releaseScript(), encoding: .utf8)
        let staple = try position(of: "xcrun stapler staple \"$app_path\"", in: script)
        let archive = try position(of: "ditto -c -k --sequesterRsrc --keepParent Pinchos.app \"$artifact_dir/$artifact\"", in: script)
        let checksum = try position(of: "shasum -a 256 \"$artifact\"", in: script)
        let verify = try position(of: "verify_artifacts \"$artifact_dir\" \"$version\"", in: script)
        XCTAssertLessThan(staple, archive, "archive must be created only after stapling")
        XCTAssertLessThan(archive, checksum, "checksum must be created only after the final archive bytes exist")
        XCTAssertLessThan(checksum, verify, "final checksum verification must follow checksum creation")

        let dist = fixture.appendingPathComponent("dist")
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
        let zip = dist.appendingPathComponent("Pinchos-0.1.0-macos-arm64.zip")
        try Data("final signed bytes".utf8).write(to: zip)
        let digest = try run("/usr/bin/shasum", ["-a", "256", zip.lastPathComponent], in: dist).prefix(64)
        try String(digest + "  \(zip.lastPathComponent)\n").write(
            to: dist.appendingPathComponent(zip.lastPathComponent + ".sha256"), atomically: true, encoding: .utf8
        )
        let valid = try runRelease(["verify-artifacts", dist.path, "0.1.0"])
        XCTAssertEqual(valid.status, 0, valid.output)

        try Data("mutated after checksumming".utf8).write(to: zip)
        let invalid = try runRelease(["verify-artifacts", dist.path, "0.1.0"])
        XCTAssertNotEqual(invalid.status, 0)
        XCTAssertTrue(invalid.output.contains("checksum mismatch"), invalid.output)
    }

    func testPublishRevalidatesChecksumBeforeGitHubOrReleaseCommands() throws {
        let dist = fixture.appendingPathComponent("publish-dist")
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
        let zip = dist.appendingPathComponent("Pinchos-0.1.0-macos-arm64.zip")
        try Data("published bytes".utf8).write(to: zip)
        try String(repeating: "0", count: 64).appending("  \(zip.lastPathComponent)\n").write(
            to: dist.appendingPathComponent(zip.lastPathComponent + ".sha256"), atomically: true, encoding: .utf8
        )

        let shims = fixture.appendingPathComponent("publish-shims")
        try FileManager.default.createDirectory(at: shims, withIntermediateDirectories: true)
        let log = fixture.appendingPathComponent("shim-calls")
        try writeExecutable("#!/bin/bash\nprintf 'curl\\n' >> \"\(log.path)\"\nexit 42\n", at: shims.appendingPathComponent("curl"))
        try writeExecutable("#!/bin/bash\nprintf 'gh\\n' >> \"\(log.path)\"\nexit 42\n", at: shims.appendingPathComponent("gh"))

        let result = try runRelease(
            ["publish", "v0.1.0", String(repeating: "a", count: 40), dist.path],
            path: shims.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            extraEnvironment: ["GITHUB_REPOSITORY": "douglasjarquin/pinchos", "GITHUB_TOKEN": "dummy"]
        )
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("checksum mismatch"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "publish contacted curl/gh before revalidating final bytes")
    }

    func testRetaggedTargetMismatchFailsClosed() throws {
        let origin = fixture.appendingPathComponent("origin.git")
        let seed = fixture.appendingPathComponent("seed")
        let candidate = fixture.appendingPathComponent("candidate")
        try run("/usr/bin/env", ["git", "init", "--bare", origin.path])
        try run("/usr/bin/env", ["git", "init", seed.path])
        try run("/usr/bin/env", ["git", "-C", seed.path, "config", "user.email", "release-tests@example.invalid"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "config", "user.name", "Release Tests"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "remote", "add", "origin", origin.path])

        try Data("first\n".utf8).write(to: seed.appendingPathComponent("file.txt"))
        try run("/usr/bin/env", ["git", "-C", seed.path, "add", "file.txt"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "commit", "-m", "first"])
        let firstCommit = try run("/usr/bin/env", ["git", "-C", seed.path, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try run("/usr/bin/env", ["git", "-C", seed.path, "tag", "-a", "v0.1.0", "-m", "first release"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "push", "origin", "refs/tags/v0.1.0"])
        try run("/usr/bin/env", ["git", "clone", origin.path, candidate.path])

        try Data("second\n".utf8).write(to: seed.appendingPathComponent("file.txt"), options: .atomic)
        try run("/usr/bin/env", ["git", "-C", seed.path, "add", "file.txt"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "commit", "-m", "second"])
        let secondCommit = try run("/usr/bin/env", ["git", "-C", seed.path, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try run("/usr/bin/env", ["git", "-C", seed.path, "tag", "-f", "-a", "v0.1.0", "-m", "moved release"])
        try run("/usr/bin/env", ["git", "-C", seed.path, "push", "--force", "origin", "refs/tags/v0.1.0"])

        let mismatch = try runRelease(["verify-tag-target", "v0.1.0", firstCommit], directory: candidate)
        XCTAssertNotEqual(mismatch.status, 0)
        XCTAssertTrue(mismatch.output.contains("tag target mismatch"), mismatch.output)

        let match = try runRelease(["verify-tag-target", "v0.1.0", secondCommit], directory: candidate)
        XCTAssertEqual(match.status, 0, match.output)
    }

    func testWorkflowAndShellSyntax() throws {
        try run("/bin/bash", ["-n", releaseScript().path])
        try run("/usr/bin/env", ["shellcheck", releaseScript().path])

        let workflow = repositoryRoot().appendingPathComponent(".github/workflows/release.yml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workflow.path), "release workflow is missing")
        let ruby = """
        require 'yaml'
        YAML.load_file(ARGV[0])
        """
        try run("/usr/bin/env", ["ruby", "-e", ruby, workflow.path])

        let workflowText = try String(contentsOf: workflow, encoding: .utf8)
        for requiredWiring in [
            "- 'v*'",
            "contents: write",
            "mise-tasks/release check-secrets",
            "mise-tasks/release check-release-conflict",
            "mise-tasks/release verify-tag-target",
            "mise-tasks/release build",
            "mise-tasks/release publish",
            "if: always()",
            "persist-credentials: false"
        ] {
            XCTAssertTrue(workflowText.contains(requiredWiring), "release workflow is missing \(requiredWiring)")
        }
        XCTAssertFalse(workflowText.contains("--clobber"), "release workflow must never clobber existing assets")
    }

    // MARK: - Helpers

    private static let requiredSecrets = [
        "MACOS_SIGNING_CERT_P12_B64",
        "MACOS_SIGNING_CERT_PASSWORD",
        "APPLE_NOTARY_KEY_P8_B64",
        "APPLE_NOTARY_KEY_ID",
        "APPLE_NOTARY_ISSUER_ID"
    ]

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func releaseScript() -> URL {
        repositoryRoot().appendingPathComponent("mise-tasks/release")
    }

    private func position(of needle: String, in text: String) throws -> Int {
        guard let range = text.range(of: needle) else {
            throw NSError(domain: "ReleaseWorkflowTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "missing expected release script text: \(needle)"
            ])
        }
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func writeBundle(at contents: URL, shortVersion: String, bundleVersion: String, bundleID: String = "com.douglasjarquin.pinchos") throws {
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
          <key>CFBundleIdentifier</key><string>\(bundleID)</string>
          <key>CFBundleShortVersionString</key><string>\(shortVersion)</string>
          <key>CFBundleVersion</key><string>\(bundleVersion)</string>
          <key>LSMinimumSystemVersion</key><string>14.0</string>
        </dict>
        </plist>
        """
        try plist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    }

    private func writeExecutable(_ contents: String, at url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func curlShim(status: String, body: String) -> String {
        """
        #!/bin/bash
        out=""
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
        done
        [ -z "$out" ] || printf '%s' '\(body)' > "$out"
        printf '%s' '\(status)'
        """
    }

    private func runRelease(
        _ arguments: [String],
        path: String = "/usr/bin:/bin:/usr/sbin:/sbin",
        extraEnvironment: [String: String] = [:],
        directory: URL? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [releaseScript().path] + arguments
        var environment = [
            "PATH": path,
            "HOME": fixture.path,
            "TMPDIR": fixture.path
        ]
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        process.currentDirectoryURL = directory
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
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(executable) \(arguments): \(output)")
        return output
    }

    func testCaskBumpInstructionsUseTappedCaskName() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let caskURL = repoRoot.appendingPathComponent("Casks/pinchos.rb")
        let cask = try String(contentsOf: caskURL, encoding: .utf8)
        for stale in [
            "brew audit --cask Casks/pinchos.rb",
            "brew style --cask Casks/pinchos.rb",
            "brew install --cask Casks/pinchos.rb",
        ] {
            XCTAssertFalse(
                cask.contains(stale),
                "Casks/pinchos.rb prescribes broken direct-path command `\(stale)`; tap the repo and target `--cask pinchos` instead (see AGENTS.md)."
            )
        }
        XCTAssertTrue(
            cask.contains("brew audit --cask pinchos"),
            "Casks/pinchos.rb bump instructions should document `brew audit --cask pinchos` inside a tap."
        )
        XCTAssertTrue(
            cask.contains("brew style --cask pinchos"),
            "Casks/pinchos.rb bump instructions should document `brew style --cask pinchos` inside a tap."
        )
    }
}

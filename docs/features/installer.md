# Installer

The curl|bash installer at `https://douglasjarquin.github.io/pinchos/install.sh` downloads `Pinchos-<version>-macos-arm64.zip` from GitHub Releases, verifies the published SHA-256 sidecar, runs a Gatekeeper assessment, and installs `Pinchos.app` only after a CLI smoke check. Until `v0.1.0` is published, that script and the Homebrew cask fail closed on a missing artifact or checksum. The same repository is the Homebrew tap.

## Sub-features

| ID | Behavior | Driver |
| --- | --- | --- |
| `install-checksum` | The sidecar must be exactly one lowercase `<64-hex>  Pinchos-<version>-macos-arm64.zip` line. A sidecar that names another file, is empty, two-line, binary (`*`), path-prefixed, uppercase, missing the trailing newline, trailing-blank, CRLF, or contains NUL is refused before extraction and nothing is installed. A digest mismatch is refused the same way. | automated — `InstallScriptTests.testSidecarNamingAnotherFileIsRejectedBeforeExtraction` (`Tests/pinchosTests/InstallScriptTests.swift`); `InstallScriptTests.testMalformedSidecarsAreRejected`; `InstallScriptTests.testDigestMismatchIsRejected` |
| `install-signature` | A valid checksum is not enough. An unsigned bundle is refused (`signature verification failed`) and nothing is installed. | automated — `InstallScriptTests.testValidChecksumStillRequiresASignature` (`Tests/pinchosTests/InstallScriptTests.swift`) |
| `install-gatekeeper` | After a valid checksum, an ad hoc-signed app is refused (`is not signed with a Developer ID Application certificate`) and a non-notarized app is refused (`Gatekeeper assessment failed`). Nothing is installed. | manual — no test in `Tests/` asserts those messages; `InstallScriptTests.testValidChecksumStillRequiresASignature` stops at `signature verification failed` |
| `install-smoke` | The staged CLI must succeed at `config-path` before any existing `Pinchos.app` is replaced. A failed smoke check keeps the original app and leaves no extra files in the install directory. A failed smoke check with no prior app leaves the directory empty. A passing smoke check upgrades in place and removes the backup. | automated — `InstallScriptTests.testFailedSmokeCheckPreservesExistingInstallAndCleansStaging` (`Tests/pinchosTests/InstallScriptTests.swift`); `InstallScriptTests.testFailedSmokeCheckOnFreshInstallLeavesNothingBehind`; `InstallScriptTests.testPassingSmokeCheckUpgradesExistingInstallAndRemovesBackup` |
| `install-curl` | `curl -fsSL https://douglasjarquin.github.io/pinchos/install.sh \| bash` is the live install. With no published release it exits non-zero (`no published release found`, `v0.1.0`). After a signed release it installs `Pinchos.app` to `/Applications` (or `~/Applications` when `/Applications` is not writable; override with `PINCHOS_INSTALL_DIR`), prints `Installed Pinchos v…`, and suggests `open -a Pinchos`, `init`, and `doctor`. Pin a version with `PINCHOS_VERSION=0.1.0`. Re-running upgrades in place. | manual — no test hits the public URL or GitHub Releases |
| `install-homebrew` | `brew tap douglasjarquin/pinchos https://github.com/douglasjarquin/pinchos`, `brew trust douglasjarquin/pinchos`, then `brew install --cask pinchos` installs `Pinchos.app` and links `pinchos` onto `PATH`. Until `v0.1.0` the cask fails closed on the missing artifact and placeholder SHA-256. Upgrade: `brew update && brew upgrade --cask pinchos`. Uninstall: `brew uninstall --cask pinchos` removes the app and CLI link and leaves config. | manual — no test in `Tests/` installs or refuses the cask |
| `install-host` | The script refuses non-macOS, non-arm64, and pre-macOS 14 hosts before downloading. | manual — no named test asserts those messages; `InstallScriptTests` run only on a qualifying host |

## How to get to it (user POV)

- On an Apple Silicon Mac running macOS 14+: `curl -fsSL https://douglasjarquin.github.io/pinchos/install.sh | bash`. The script source is [`site/public/install.sh`](../../site/public/install.sh), served by the project site.
- Pin a release with `PINCHOS_VERSION=0.1.0`. Override the destination with `PINCHOS_INSTALL_DIR`.
- Homebrew: `brew tap douglasjarquin/pinchos https://github.com/douglasjarquin/pinchos`, `brew trust douglasjarquin/pinchos`, then `brew install --cask pinchos`. The tap URL is required; `user/repo` is not enough.
- Until `v0.1.0` is published, both methods fail closed. Build from source instead: `swift build -c release` (see [cli.md](./cli.md) and [menu-bar-item.md](./menu-bar-item.md)).
- After a successful install: `open -a Pinchos`, then `pinchos init` and `pinchos doctor` (the Homebrew cask links `pinchos` onto `PATH`; the script prints the CLI path inside `Pinchos.app`).

## Driving it with install.sh

Preconditions:

- Repository root, macOS 14+ Apple Silicon, `swift --version` succeeds.
- For automated rows, `mise run verify` or the named `swift test --filter` commands below.
- For `install-gatekeeper`, `python3` on PATH is enough; that check does not need Swift or Darwin.
- For the live curl or Homebrew rows, an Apple Silicon Mac on macOS 14+. Those rows fail closed until `v0.1.0` is published; do not treat a non-zero exit as a broken map.
- No other Pinchos instance started outside this run is being driven.

- **Automated suite.** From the repository root, run `mise run verify`. Exit code `0`. That is `swift build && swift test && swift build -c release`.
- **Sidecar names another file.** Run `swift test --filter InstallScriptTests.testSidecarNamingAnotherFileIsRejectedBeforeExtraction`. Exit code `0`; the installer exits non-zero, output contains `checksum file is not`, does not contain `Extracting`, and the install directory is empty.
- **Malformed sidecar.** Run `swift test --filter InstallScriptTests.testMalformedSidecarsAreRejected`. Exit code `0`; empty, two-line, binary-marker, path-prefixed, uppercase, missing-newline, trailing-blank, CRLF, and NUL sidecars each exit non-zero with no `Extracting`, and the install directory is empty.
- **Digest mismatch.** Run `swift test --filter InstallScriptTests.testDigestMismatchIsRejected`. Exit code `0`; the installer exits non-zero, output contains `SHA-256 mismatch`, and the install directory is empty.
- **Unsigned bundle.** Run `swift test --filter InstallScriptTests.testValidChecksumStillRequiresASignature`. Exit code `0`; output contains `Pinchos-9.9.9-macos-arm64.zip: OK` and `signature verification failed`, and the install directory is empty.
- **Ad hoc or non-notarized bundle.** Run `python3 scripts/checks/test_installer_gatekeeper.py`. Exit code `0`; unittest result is `OK` (`InstallerGatekeeperTests.test_current_tree_passes`, `InstallerGatekeeperTests.test_reverting_to_codesign_verify_alone_fails` in `scripts/checks/test_installer_gatekeeper.py`). That check fails when Developer ID authority or Gatekeeper assessment is dropped. TODO(verify) a checksum-valid zip whose app is signed but not notarized: installer exits non-zero, output contains `Gatekeeper assessment failed` or `is not signed with a Developer ID Application certificate`, and the install directory is empty. This `install-gatekeeper` path is manual. Do not treat `swift test --filter InstallScriptTests.testValidChecksumStillRequiresASignature` as this proof.
- **Smoke keeps the existing app.** Run `swift test --filter InstallScriptTests.testFailedSmokeCheckPreservesExistingInstallAndCleansStaging`. Exit code `0`; the installer exits non-zero, output contains `CLI smoke check`, the existing CLI is unchanged, and the install directory contains only `Pinchos.app`.
- **Smoke on a fresh destination.** Run `swift test --filter InstallScriptTests.testFailedSmokeCheckOnFreshInstallLeavesNothingBehind`. Exit code `0`; the installer exits non-zero and the install directory is empty.
- **Smoke upgrades in place.** Run `swift test --filter InstallScriptTests.testPassingSmokeCheckUpgradesExistingInstallAndRemovesBackup`. Exit code `0`; the installer exits `0` and the install directory contains only the new `Pinchos.app`.
- **Live curl.** On an arm64 Mac running macOS 14+, run `curl -fsSL https://douglasjarquin.github.io/pinchos/install.sh | bash`. Until `v0.1.0` is published, exit non-zero; stderr contains `no published release found` and `v0.1.0`. After a signed release, stdout contains `Installed Pinchos v` and `open -a Pinchos`. This `install-curl` path is manual.
- **Homebrew.** Run `brew tap douglasjarquin/pinchos https://github.com/douglasjarquin/pinchos`, `brew trust douglasjarquin/pinchos`, then `brew install --cask pinchos`. Until `v0.1.0` is published, the cask fails closed on the missing artifact or placeholder SHA-256. This `install-homebrew` path is manual.
- **Host gate.** On a non-macOS, Intel, or pre-macOS 14 host, run the same `curl | bash` (or `bash site/public/install.sh` from a checkout). Exit non-zero. stderr is `required tool not found on PATH:` when a tool such as `sw_vers` is missing, otherwise `Pinchos is a macOS app`, `Apple Silicon (arm64) only`, or `macOS 14 or later`. This `install-host` path is manual.

## Gotchas

- Until `v0.1.0` is published, `curl | bash` and `brew install --cask pinchos` are not a working first-run path. Build with `swift build -c release`.
- The Homebrew tap needs the explicit GitHub URL. `brew install douglasjarquin/pinchos/pinchos` without that tap resolves to the nonexistent `homebrew-pinchos` convention repo. Current Homebrew also requires `brew trust` before a third-party tap cask will run.
- `codesign --verify` alone accepts ad hoc signatures. The installer still refuses unsigned, ad hoc, or non-notarized bundles. curl does not set `com.apple.quarantine`, so Gatekeeper is the install-time assessment, not first launch.
- If Pinchos is already running after an upgrade, quit and relaunch it. The script prints that reminder; it does not restart the extra.
- `brew uninstall --cask pinchos` leaves `~/.config/pinchos/pinchos.toml` (or `$XDG_CONFIG_HOME`). `init` still refuses to overwrite an existing file.
- A local unsigned bundle from `scripts/package-app.sh` is not what this installer accepts. Gatekeeper will block it on other Macs.
- Intel, Rosetta, and macOS 13 hosts are refused. A host missing `sw_vers`, `ditto`, `codesign`, or `spctl` fails on the missing tool before the Darwin check.
- `swift test` is the automated proof. It does not download a GitHub release. Do not report `install-curl`, `install-homebrew`, or `install-gatekeeper` as verified through `swift test`.

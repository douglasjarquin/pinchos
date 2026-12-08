# Release workflow

Pushing an annotated `vMAJOR.MINOR.PATCH` tag runs the GitHub Actions release workflow. It publishes only `Pinchos-<version>-macos-arm64.zip` and `Pinchos-<version>-macos-arm64.zip.sha256` after signing, notarization, stapling, and Gatekeeper assessment succeed. Missing signing secrets, a loose tag, a bundle identity mismatch, an existing GitHub release, a moved tag, or a mutated archive fail closed and publish nothing. The first public release is `v0.1.0`; until that tag is published there is no GitHub Release.

## Sub-features

| ID | Behavior | Driver |
| --- | --- | --- |
| `release-tag` | Only a strict `vMAJOR.MINOR.PATCH` tag is accepted. `mise-tasks/release validate-tag v0.1.0` prints `0.1.0` and exits 0. Tags without `v`, with a leading zero, pre-release, build metadata, or an incomplete version exit non-zero with `strict semver`. | automated — `ReleaseWorkflowTests.testValidateTagAcceptsOnlyStrictSemver` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`) |
| `release-secrets` | Missing any of `MACOS_SIGNING_CERT_P12_B64`, `MACOS_SIGNING_CERT_PASSWORD`, `APPLE_NOTARY_KEY_P8_B64`, `APPLE_NOTARY_KEY_ID`, or `APPLE_NOTARY_ISSUER_ID` exits non-zero and names the missing variables. When all five are present, stdout is `required signing and notarization secrets are present` and the values are not printed. | automated — `ReleaseWorkflowTests.testMissingSecretsFailClosedWithoutPrintingValues` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`) |
| `release-bundle` | The app bundle identifier must be `com.douglasjarquin.pinchos` and both embedded version strings must match the release version. A version mismatch exits non-zero with `bundle version mismatch`. A different identifier exits non-zero with `bundle identifier mismatch`. | automated — `ReleaseWorkflowTests.testBundleVersionMismatchFailsClosed` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`) |
| `release-conflict` | An existing GitHub release for that tag is refused (`already exists`) and nothing is overwritten. When GitHub reports the tag has no release, the check exits 0. | automated — `ReleaseWorkflowTests.testReleaseConflictCheckFailsOnAnyExistingRelease` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`) |
| `release-checksum` | The sidecar must be the exact one-line `shasum -a 256` output (`<64-hex>  Pinchos-<version>-macos-arm64.zip` plus newline). A zip that no longer matches that sidecar is refused (`checksum mismatch`). Publish revalidates those bytes and does not contact GitHub when they mismatch. | automated — `ReleaseWorkflowTests.testArtifactChecksumOrderingAndMutationGuard` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`); `ReleaseWorkflowTests.testPublishRevalidatesChecksumBeforeGitHubOrReleaseCommands` |
| `release-tag-target` | The remote tag must point at the expected full commit SHA. A tag that has been moved to another commit exits non-zero with `tag target mismatch`. | automated — `ReleaseWorkflowTests.testRetaggedTargetMismatchFailsClosed` (`Tests/pinchosTests/ReleaseWorkflowTests.swift`) |
| `release-publish` | An annotated `v*` tag push is the live publish. Until `v0.1.0` exists, `gh release view v0.1.0 --repo douglasjarquin/pinchos` exits non-zero (`release not found`) and `git ls-remote --tags origin refs/tags/v0.1.0` prints nothing. After a successful intended run the GitHub Release contains exactly the zip and `.sha256` sidecar. | manual — no test pushes a tag, signs with Apple, or creates a GitHub Release |

## How to get to it (user POV)

- Maintainers follow [`docs/pinchos/release.md`](../pinchos/release.md). The workflow file is [`.github/workflows/release.yml`](../../.github/workflows/release.yml). Local gates are [`mise-tasks/release`](../../mise-tasks/release).
- On the reviewed `main` commit: `git status --short --branch`, `git log -1 --format=%H`, and `mise run verify`. Confirm the five GitHub secrets with `gh secret list --repo douglasjarquin/pinchos` (names only). Confirm the tag and release do not already exist: `git ls-remote --tags origin refs/tags/v0.1.0` and `gh release view v0.1.0 --repo douglasjarquin/pinchos`.
- Publish: `git tag -a v0.1.0 -m "Pinchos v0.1.0" <commit-sha>` then `git push origin refs/tags/v0.1.0`. Substitute the reviewed full commit SHA. Watch with `gh run list --repo douglasjarquin/pinchos --workflow release.yml`, then `run_id="$(gh run list --repo douglasjarquin/pinchos --workflow release.yml --limit 1 --json databaseId --jq '.[0].databaseId')"` and `gh run watch "$run_id" --repo douglasjarquin/pinchos --exit-status`.
- After a successful run, download both assets with `gh release download` and check the sidecar with `shasum -a 256` plus `cmp` as in the runbook. Consuming those assets is [installer.md](./installer.md).
- A later Homebrew cask SHA update is a separate change after those checks pass, not part of the tag push. Until then `Casks/pinchos.rb` stays at the all-zero placeholder digest.
- Patch a published release with a new semver tag such as `v0.1.1`. Do not retag, overwrite assets, or reuse a version number.

## Driving it with mise-tasks/release

Preconditions:

- Repository root, `git` and `bash` available. `mise-tasks/release` is executable.
- For automated rows, `mise run verify` or the named `swift test --filter` commands below. Those require macOS 14+ with Swift, `shellcheck`, and `ruby` (`VERIFY.md`).
- For the live `release-publish` current-state check, `gh` authenticated to `douglasjarquin/pinchos` is enough. Do not push a `v*` tag from a verification run that is not an intended release.
- No other Pinchos instance started outside this run is being driven.

- **Automated suite.** From the repository root, run `mise run verify`. Exit code `0`. That is `swift build && swift test && swift build -c release`.
- **Strict tag.** Run `mise-tasks/release validate-tag v0.1.0`. Exit code `0`. Stdout is `0.1.0`. Run `mise-tasks/release validate-tag 1.2.3` and `mise-tasks/release validate-tag v1.2.3-beta`. Each exits non-zero; stderr contains `strict semver`. Run `swift test --filter ReleaseWorkflowTests.testValidateTagAcceptsOnlyStrictSemver`. Exit code `0`; `v0.1.0` prints `0.1.0`, and `1.2.3`, `v1.2`, `v01.2.3`, `v1.2.3-beta`, `v1.2.3+build`, and `v1.2.x` each exit non-zero with `strict semver`.
- **Missing secrets.** Run `mise-tasks/release check-secrets` with those five variables unset. Exit code non-zero. Stderr contains `missing required secret environment variables` and each of `MACOS_SIGNING_CERT_P12_B64`, `MACOS_SIGNING_CERT_PASSWORD`, `APPLE_NOTARY_KEY_P8_B64`, `APPLE_NOTARY_KEY_ID`, and `APPLE_NOTARY_ISSUER_ID`. Run `swift test --filter ReleaseWorkflowTests.testMissingSecretsFailClosedWithoutPrintingValues`. Exit code `0`; missing secrets fail the same way, and when dummy values are present stdout is `required signing and notarization secrets are present` without those values.
- **Bundle identity.** Run `swift test --filter ReleaseWorkflowTests.testBundleVersionMismatchFailsClosed`. Exit code `0`; a matching `0.1.0` bundle exits `0`, `CFBundleVersion` `0.0.9` exits non-zero with `bundle version mismatch`, and identifier `com.example.other` exits non-zero with `bundle identifier mismatch`.
- **Existing release.** Run `swift test --filter ReleaseWorkflowTests.testReleaseConflictCheckFailsOnAnyExistingRelease`. Exit code `0`; an existing GitHub release exits non-zero with `already exists`, and a missing release exits `0`.
- **Sidecar and mutation.** Create a zip named `Pinchos-0.1.0-macos-arm64.zip` and its sidecar with `shasum -a 256 Pinchos-0.1.0-macos-arm64.zip > Pinchos-0.1.0-macos-arm64.zip.sha256` in the same directory. Run `mise-tasks/release verify-artifacts <dir> 0.1.0`. Exit code `0`; stdout contains `final artifact checksum verified`. Overwrite the zip and run the same command. Exit non-zero; stderr contains `checksum mismatch`. Run `swift test --filter ReleaseWorkflowTests.testArtifactChecksumOrderingAndMutationGuard`. Exit code `0`; valid sidecar exits `0`, mutated zip exits non-zero with `checksum mismatch`. Run `swift test --filter ReleaseWorkflowTests.testPublishRevalidatesChecksumBeforeGitHubOrReleaseCommands`. Exit code `0`; publish exits non-zero with `checksum mismatch` and does not contact GitHub.
- **Moved tag.** Run `swift test --filter ReleaseWorkflowTests.testRetaggedTargetMismatchFailsClosed`. Exit code `0`; a remote tag that no longer points at the expected commit exits non-zero with `tag target mismatch`, and the matching commit exits `0`.
- **Live publish state.** Run `gh release view v0.1.0 --repo douglasjarquin/pinchos`. Until `v0.1.0` is published, exit non-zero; output contains `release not found`. Run `git ls-remote --tags origin refs/tags/v0.1.0`. Until that tag exists, stdout is empty. After an intended successful tag push, `gh release view v0.1.0 --repo douglasjarquin/pinchos --json tagName,targetCommitish,assets` shows tag `v0.1.0` and exactly `Pinchos-0.1.0-macos-arm64.zip` plus `Pinchos-0.1.0-macos-arm64.zip.sha256`. This `release-publish` path is manual.

## Gotchas

- Until `v0.1.0` is published there is no GitHub Release. `curl | bash` and the Homebrew cask fail closed on that missing artifact; that consume path is [installer.md](./installer.md).
- Do not push `refs/tags/v0.1.0` (or any other `v*` tag) from a verification run that is not an intended release. The tag-push commands in this map are the maintainer publish path, not a probe.
- Never retag a published release, overwrite its assets, or reuse its version number. A defect is a new patch tag such as `v0.1.1`. If a rollback is required before a patch is ready, `gh release edit v0.1.1 --repo douglasjarquin/pinchos --latest=false` and `gh release edit v0.1.0 --repo douglasjarquin/pinchos --latest`.
- Leave `Casks/pinchos.rb` at the all-zero placeholder SHA until the published zip exists and post-release checks pass. Do not guess a digest.
- `mise-tasks/release check-secrets` only checks that the five variables are non-empty. Invalid or mismatched values fail later at keychain import, signing, or notarization. Do not print secret values.
- `mise-tasks/release` with no arguments or an unknown command prints `usage: mise-tasks/release COMMAND [ARGS]` and exits `2`.
- `mise-tasks/release verify-bundle` needs `plutil` (macOS). `mise-tasks/release build` needs Darwin arm64 plus real Developer ID and notary credentials. `validate-tag`, `check-secrets`, and `verify-artifacts` run without those.
- `swift test` is the automated proof. `ReleaseWorkflowTests` never uses real Apple signing material and does not contact GitHub. Do not report `release-publish` as verified through `swift test`.
- Confirm `Package.resolved` is committed before tagging. The workflow refuses a dirty dependency pin.
- `gh secret list` prints secret names, not values. The five names must be present before the first tag.

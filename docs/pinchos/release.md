# Release runbook

This runbook is the maintainer procedure for publishing signed and notarized Pinchos releases.
It is written for the tag-driven workflow in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) and the local release task in [`mise-tasks/release`](../../mise-tasks/release).
The first public release is `v0.1.0`.

## Release contract

Releases are Apple Silicon-only `Pinchos.app` bundles for macOS 14 or later.
The project is built with Swift Package Manager from the exact tagged commit and its committed `Package.resolved` dependency pins.
The bundle identifier is `com.douglasjarquin.pinchos`.
Tags must be strict semver tags in the form `vMAJOR.MINOR.PATCH`.
Published assets are `Pinchos-<version>-macos-arm64.zip` and `Pinchos-<version>-macos-arm64.zip.sha256`.
The checksum sidecar must be the exact one-line output format `<64-hex>  <zip file name>` produced by `shasum -a 256` for the zip file name.
The final zip and checksum are created only after signing, notarization, stapling, signature verification, Gatekeeper assessment, and stapler validation have all succeeded.
The workflow refuses missing credentials, malformed tags, bundle-version mismatches, non-arm64 hosts, existing release collisions, and pre-existing output artifacts.
Never retag a published release, overwrite its assets, or reuse its version number.

## Required GitHub secrets

Configure these exact repository secrets under GitHub Settings, Secrets and variables, Actions before the first tag.

| Secret | Contents |
| --- | --- |
| `MACOS_SIGNING_CERT_P12_B64` | Base64-encoded exported `.p12` containing the Developer ID Application certificate and private key. |
| `MACOS_SIGNING_CERT_PASSWORD` | Password for that `.p12` export. |
| `APPLE_NOTARY_KEY_P8_B64` | Base64-encoded App Store Connect API `.p8` private key used by `notarytool`. |
| `APPLE_NOTARY_KEY_ID` | The key identifier for that App Store Connect API key. |
| `APPLE_NOTARY_ISSUER_ID` | The issuer UUID for that App Store Connect API key. |

Do not put the certificate, private key, passwords, or base64 payloads in issues, pull requests, documentation, workflow logs, or shell history.
The workflow checks only that these values are present.
Invalid or mismatched values fail closed later at keychain import, signing, or notarization.

## Provision the signing certificate

Create or install the Apple Developer Program `Developer ID Application` certificate for the account that is authorized to distribute Pinchos.
Use Apple's certificate flow rather than a self-signed certificate.
Confirm that exactly one intended signing identity is visible locally.

```sh
security find-identity -v -p codesigning
```

Open Keychain Access, select the correct `Developer ID Application` certificate together with its private key, and export them as a `.p12` file with a strong unique password.
Do not export unrelated identities into the same file.
Base64-encode that export directly into the GitHub secret.

```sh
base64 -i /path/to/Pinchos-Developer-ID.p12 | gh secret set MACOS_SIGNING_CERT_P12_B64 --repo douglasjarquin/pinchos
```

Store the `.p12` password as the second secret.
Running `gh secret set` without a value prompts without echoing the typed secret.

```sh
gh secret set MACOS_SIGNING_CERT_PASSWORD --repo douglasjarquin/pinchos
```

Keep the original `.p12` only in the maintainer's approved encrypted credential store, and remove temporary copies after the GitHub secret is verified.

## Provision the notarization API key

In App Store Connect, create an App Store Connect API key with a role permitted to submit notarization requests.
Download its `.p8` private key immediately because Apple does not offer the private key again later.
Record that key's Key ID and the issuer ID shown by App Store Connect.
Base64-encode the `.p8` directly into the GitHub secret.

```sh
base64 -i /path/to/AuthKey.p8 | gh secret set APPLE_NOTARY_KEY_P8_B64 --repo douglasjarquin/pinchos
```

Store the non-secret-looking identifiers as secrets as well so the workflow never hardcodes account-specific Apple identity data.

```sh
gh secret set APPLE_NOTARY_KEY_ID --repo douglasjarquin/pinchos
gh secret set APPLE_NOTARY_ISSUER_ID --repo douglasjarquin/pinchos
```

Keep the original `.p8` only in the maintainer's approved encrypted credential store, and remove temporary copies after the GitHub secret is verified.

## Repository protection checklist

Enable GitHub immutable releases for the repository when that setting is available.
Protect `refs/tags/v*` with a tag ruleset that forbids tag updates and deletion after creation.
Keep workflow permissions limited to the existing `contents: write` permission needed to create the release.
Do not broaden token permissions or add deployment credentials to this repository.

## Pre-release checklist

Use the commit intended for release, normally the current reviewed `main` commit.

```sh
git status --short --branch
git log -1 --format=%H
mise run verify
```

Confirm that the tree is clean and that `Package.resolved` is committed.
Confirm that all five secrets exist without printing them.

```sh
gh secret list --repo douglasjarquin/pinchos
```

Confirm that the intended tag and release do not already exist.
The release view command should report that no release was found.

```sh
git ls-remote --tags origin refs/tags/v0.1.0
gh release view v0.1.0 --repo douglasjarquin/pinchos
```

For the first release, leave `Casks/pinchos.rb` at its deliberate all-zero placeholder SHA until the real artifact is published.
Do not publish a cask checksum before the release bytes exist.

## Publish a release

Create an annotated tag on the exact reviewed commit, then push only that tag.
Substitute the reviewed full commit SHA for `<commit-sha>`.

```sh
git tag -a v0.1.0 -m "Pinchos v0.1.0" <commit-sha>
git push origin refs/tags/v0.1.0
```

Watch the release workflow.

```sh
gh run list --repo douglasjarquin/pinchos --workflow release.yml
run_id="$(gh run list --repo douglasjarquin/pinchos --workflow release.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
gh run watch "$run_id" --repo douglasjarquin/pinchos --exit-status
```

The workflow checks out the immutable pushed commit, validates the strict tag, checks secret presence without printing values, verifies the remote tag target, runs debug tests and a release build while verifying that `Package.resolved` remains unchanged, packages the app, imports credentials into an ephemeral keychain, signs with hardened runtime and secure timestamps, notarizes with `notarytool`, staples and validates the ticket, verifies signature and Gatekeeper policy, creates the final zip and checksum, revalidates the final bytes and remote tag target, and then publishes both assets.
The cleanup step deletes the ephemeral keychain and signing material even when a prior step fails.
If any step fails, do not retag or hand-edit the release.
Fix the cause and either re-run the same tag only while no release exists or use the next patch version when a release or asset already exists.

## Post-release verification

Perform these checks before announcing the release or updating Homebrew.
Use a new empty directory for downloads.

```sh
tag=v0.1.0
version=0.1.0
artifact="Pinchos-${version}-macos-arm64.zip"
download_dir="$(mktemp -d)"
gh release view "$tag" --repo douglasjarquin/pinchos --json tagName,targetCommitish,assets
gh release download "$tag" --repo douglasjarquin/pinchos --pattern "$artifact*" --dir "$download_dir"
```

Confirm that the release targets the intended commit and contains exactly the zip and `.sha256` sidecar.
Verify the sidecar byte-for-byte rather than trusting a checksum command to interpret it.

```sh
digest_output="$(shasum -a 256 "$download_dir/$artifact")"
digest="${digest_output%% *}"
printf '%s  %s\n' "$digest" "$artifact" | cmp - "$download_dir/$artifact.sha256"
```

Extract the downloaded zip and repeat the trust checks on those exact public bytes.

```sh
mkdir "$download_dir/extract"
ditto -x -k "$download_dir/$artifact" "$download_dir/extract"
codesign --verify --deep --strict "$download_dir/extract/Pinchos.app"
codesign -dvv "$download_dir/extract/Pinchos.app" 2>&1 | grep 'Authority=Developer ID Application:'
xcrun stapler validate "$download_dir/extract/Pinchos.app"
spctl --assess --type execute -vv "$download_dir/extract/Pinchos.app"
scripts/smoke-app-bundle.sh "$download_dir/extract/Pinchos.app" "$version"
```

Verify that both public asset URLs download successfully without authentication.

```sh
curl -fI "https://github.com/douglasjarquin/pinchos/releases/download/$tag/$artifact"
curl -fI "https://github.com/douglasjarquin/pinchos/releases/download/$tag/$artifact.sha256"
```

On a clean Mac or clean macOS user account, verify the direct installer path.

```sh
curl -fsSL https://douglasjarquin.github.io/pinchos/install.sh | bash
open -a Pinchos
pinchos doctor
```

Confirm that the installed app launches, renders menu items, reloads configuration, and quits cleanly.

## Update the Homebrew cask

Only after the post-release checks pass, update `Casks/pinchos.rb` in a separate normal change.
Use the digest from the published sidecar or from the verified downloaded zip.
For `v0.1.0`, update `sha256` to the real digest while leaving `version` at `0.1.0`.
For later releases, update both `version` and `sha256`.
Never use a guessed, placeholder, or pre-publication digest.

Validate the cask through a real tap and install path.

```sh
brew tap douglasjarquin/pinchos https://github.com/douglasjarquin/pinchos
brew trust douglasjarquin/pinchos
brew update
brew audit --cask pinchos
brew style --cask pinchos
brew install --cask pinchos
pinchos doctor
```

If the cask change is not yet merged, tap a local `file://` checkout for validation instead of treating the published tap as updated.
After the merged cask is visible to Homebrew, repeat the install or upgrade on the clean Mac.

## Patch releases

A defect in a published release is fixed by a new semver tag, never by editing or replacing the old release.
Prepare and review the fix, run `mise run verify`, tag the fixed commit as the next patch version such as `v0.1.1`, and follow this same runbook.
Update the cask to the new version and digest only after the new release passes post-release verification.

## Rollback procedure

Do not silently delete, overwrite, or retag a release.
If a release is dangerous or broken, first publish the fixed patch release whenever possible.
When an immediate rollback is required before a patch is ready, mark the bad release as not latest and mark the previous known-good release as latest.

```sh
gh release edit v0.1.1 --repo douglasjarquin/pinchos --latest=false
gh release edit v0.1.0 --repo douglasjarquin/pinchos --latest
```

If there is no known-good previous release, mark only the bad release as not latest so the installer fails closed instead of installing it.
Revert the cask `version` and `sha256` to the previous known-good pair in a normal reviewed change, or remove the bad cask version by reverting its cask update.
Communicate the affected versions in the release notes and issue tracker.
Investigate the failed release artifact as evidence before deleting anything, and obtain explicit maintainer approval before any destructive release or tag operation.

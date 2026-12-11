# Development

```
swift build
swift test                    # 150+ tests; a few start short-lived child processes
Support/release.sh            # release build, optional signing and notarisation, tarball in dist/
Support/homebrew.sh           # Homebrew formula and bottle for a release (see Releasing)
Support/tests/releases_test.sh  # tests of the release scripts' version arithmetic
```

GitHub Actions runs the build and the tests on every push to `master` and every pull request (`.github/workflows/ci.yml`), and attaches the packaged tarball to the run.

## Releasing

Releases are made by `.github/workflows/release.yml`; nothing needs to run on a Mac.

1. Run `make release` to release the next patch version, `make release BUMP=minor` (or `major`) for a bigger step, or `make release VERSION=0.2.0` for an exact one (`0.2.0-rc.1` makes a pre-release). It checks that `master` is pushed, that the version is not tagged or released yet and that CI passed for the commit, asks for confirmation, starts the workflow and follows the run to the end; then it pulls the version commit into your local `master` and verifies the published release (step 5). `WATCH=0` returns at once, `DRY_RUN=1` only runs the checks, `YES=1` skips the question (needed where there is no terminal to ask on; otherwise it refuses), `CI=0` releases a commit without a green CI run. The same can be started in GitHub: **Actions › Release › Run workflow**.
2. The workflow takes the commit it was started on, sets `PmonVersion` (`Support/version.sh`), builds, runs the tests, signs, and notarises when it can.
3. Only then does it commit `Release v0.2.0` to `master`, tag `v0.2.0`, and publish a GitHub release with the tarball, its SHA-256, install instructions and notes generated from the merged changes.
4. Last, for a release that is not a pre-release, it updates Homebrew: `Support/homebrew.sh` writes `Support/homebrew/pmon.rb` with the new url and SHA-256 into the tap, builds a bottle, installs and tests it, the bottle is attached to the release, and the formula is pushed to [kKEo/homebrew-tap](https://github.com/kKEo/homebrew-tap). This step needs the `HOMEBREW_TAP_TOKEN` secret below; without it the step is skipped and the run carries a warning.
5. `make verify-release` (`Support/verify_release.py`, run by `make release` at the end) checks what was published rather than the colour of the run: the release files and checksums, the formula and bottle in the tap, and that the Homebrew job really published.

### When a release fails

| What happened | State | What to do |
|---|---|---|
| The run failed while building, testing or signing | No commit, no tag: the version is still free | Fix the cause, push, `make release` again |
| The version commit could not be pushed (`master` moved during the run) | Nothing released | `make release` again |
| The run failed after tagging (publishing, or the Homebrew job) | `make releases` shows "tag only, no release", or the release lacks its bottle | Fix the cause (usually a secret) and re-run the failed jobs: `gh run rerun <run-id> --failed`. A re-run recognises its own tag and finishes the release |
| A release is published but broken | Users can install it | Release a fixed patch version; do not move or delete a published tag, since Homebrew and the update check have already seen it |

The project's release settings are in `.release.toml`: the release branch, where the version sits in the code, the workflows, what a release must contain, and the tap. `Support/releases.sh`, `Support/version.sh` and `Support/verify_release.py` read it and hold nothing specific to pmon; they come from the `release-kit` plugin.

`make` alone lists the targets. The other release targets:

| Target | What it does |
|---|---|
| `make releases` | Every version tagged on GitHub, newest first, with its release date, or a note when the tag has no release |
| `make last-release` | The latest release, and a newer pre-release if there is one |
| `make next-version [BUMP=minor]` | The version `make release` would pick: the latest tag bumped by one step (a pre-release such as `0.3.0-rc.1` steps to `0.3.0`); the version in the code when nothing is tagged yet or when it is already ahead |
| `make check VERSION=0.2.0` | Whether that version is free: not tagged on GitHub, not released, no stale local tag |
| `make verify-release [VERSION=0.2.0]` | Checks a published release end to end (the latest by default); reads only |

Pushing a tag by hand (`git tag v0.2.0 && git push origin v0.2.0`) builds and publishes that tag without a version commit. The binaries then take their version from the tag; if `PmonVersion` in the code differs, the run warns and the code is not changed, so prefer the workflow.

Signing and notarisation switch on when these repository secrets exist (Settings › Secrets and variables › Actions):

| Secret | What it is |
|---|---|
| `MACOS_CERTIFICATE` | A Developer ID Application certificate with its private key, exported as `.p12`, then `base64 -i cert.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | The `.p12` password |
| `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` | An Apple ID, its team, and an app-specific password, for `notarytool` |

Without them the binaries are ad-hoc signed and the release notes tell users how to clear the quarantine flag. `Support/release.sh` takes the same settings as environment variables (`SIGN_IDENTITY`, `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`) for a local release.

For Homebrew (step 4):

| Secret | What it is |
|---|---|
| `HOMEBREW_TAP_TOKEN` | A fine-grained personal access token for `kKEo/homebrew-tap` only, with **Contents: read and write** |

### The Homebrew formula

The formula's source is `Support/homebrew/pmon.rb`; change it there, never in the tap, which the next release overwrites. It installs the release archive's prebuilt binaries (Apple Silicon, macOS 14 or later) and defines the `brew services` service that runs `pmond`.

The bottle only repackages those binaries. It is there because Homebrew insists on current Command Line Tools before installing any formula without a bottle, even one that compiles nothing. `brew bottle` labels a bottle with the build machine's macOS; the workflow relabels it `arm64_sonoma`, and Homebrew pours a bottle on its own macOS version and every newer one.

To try a formula change locally, without pushing anything:

```
brew tap-new pmontest/tap --no-git
SKIP_TESTS=1 Support/release.sh
sha=$(shasum -a 256 dist/pmon-<version>.tar.gz | cut -d' ' -f1)
BOTTLE_TAG=arm64_sonoma Support/homebrew.sh <version> "$sha" pmontest/tap "file://$PWD/dist/bottles" dist/bottles "file://$PWD/dist/pmon-<version>.tar.gz"
brew uninstall pmon && brew untap pmontest/tap        # afterwards
```

## Recording and replay

`pmond --record <file>` writes every raw reading to a file; `pmon replay <file> --db <scratch.db>` runs it through the same pipeline and produces identical rows. Most tests work this way. `pmon-stress` generates known CPU, memory, disk and process-churn loads.

## Documentation

This book is built with [mdBook](https://rust-lang.github.io/mdBook/) from `docs/` (the chapter list is `docs/SUMMARY.md`; the Design chapter includes `DESIGN.md`). To preview it locally:

```
mdbook serve --open
```

`.github/workflows/docs.yml` builds it on every pull request and publishes it to GitHub Pages on every push to `master`.

#!/bin/bash
# Releases on GitHub: list them, work out the next version, start one and verify it. Used by the Makefile.
#
#   releases.sh list                     every version tagged on GitHub, newest first
#   releases.sh last                     the latest published release
#   releases.sh next [patch|minor|major] the version the next release would get
#   releases.sh check <version>          is the version free? (exit 1 if taken)
#   releases.sh start [version]          start the Release workflow, follow it and verify the result
#                                        (no version: the next one, by BUMP, default patch)
#   releases.sh verify [version]         check a published release end to end (default: the latest)
# Environment: BUMP=patch|minor|major, WATCH=0 (do not wait), DRY_RUN=1 (checks only), YES=1 (no prompt),
# CI=0 (release although the commit has no green CI run).
#
# The Release workflow builds and tests the commit on GitHub's release branch, and only then commits
# the version, tags and publishes. Local commits must be pushed first. When the run ends, `start`
# pulls the version commit, so the local code carries the released version as well.
#
# Settings (.release.toml at the repository root, top-level keys; see version.sh for the version's):
#   branch            the branch releases are made from (default "main")
#   tag_prefix        what stands before the version in a tag (default "v")
#   release_workflow  the workflow file that releases; it takes an input named `version` (default "release.yml")
#   ci_workflow       the workflow whose green run a commit needs before a release ("" for none; default "ci.yml")
set -euo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# VERSION_RE, VERSION_FILE, conf, version_get, version_valid: settings, and the version's place in the code.
# shellcheck source=version.sh
. "$SCRIPTS/version.sh"
cd "$RELEASE_ROOT"

BRANCH="$(conf branch main)"
TAG_PREFIX="$(conf tag_prefix v)"
CI_WORKFLOW="$(conf ci_workflow ci.yml)"
RELEASE_WORKFLOW="$(conf release_workflow release.yml)"
# The check of a published release: next to this script in a project, in the sibling skill in the plugin.
VERIFY="$SCRIPTS/verify_release.py"
[ -f "$VERIFY" ] || VERIFY="$SCRIPTS/../../release-verify/scripts/verify_release.py"

die() { echo "$*" >&2; exit 1; }

need_gh() {
    command -v gh >/dev/null || die "the GitHub CLI (gh) is needed: brew install gh"
    gh auth status >/dev/null 2>&1 || die "gh is not signed in: run gh auth login"
}

# A key that sorts like semantic versions: numbers numerically, and 1.0.0-rc.1 before 1.0.0.
sort_key() {
    local v="$1" core pre=""
    core="${v%%-*}"
    [[ "$v" == *-* ]] && pre="${v#*-}"
    IFS=. read -r ma mi pa <<<"$core"
    if [ -z "$pre" ]; then printf '%06d.%06d.%06d.1.\n' "$ma" "$mi" "$pa"; else printf '%06d.%06d.%06d.0.%s\n' "$ma" "$mi" "$pa" "$pre"; fi
}

# Versions from stdin, newest first.
sort_versions() {
    while read -r v; do [ -n "$v" ] && printf '%s %s\n' "$(sort_key "$v")" "$v"; done | sort -r | cut -d' ' -f2
}

# Every version tagged on GitHub (a tag exists even when its release failed).
remote_versions() {
    git ls-remote --tags --refs origin "$TAG_PREFIX*" | sed "s#.*refs/tags/$TAG_PREFIX##" | grep -E "$VERSION_RE" | sort_versions || true
}

# tag<TAB>date<TAB>kind for every release on GitHub.
releases_json() {
    gh release list --limit 200 --json tagName,publishedAt,isPrerelease,isDraft \
        --jq '.[] | [.tagName, (.publishedAt // "" | .[0:10]), (if .isDraft then "draft" elif .isPrerelease then "pre-release" else "release" end)] | @tsv'
}

# Empty when the code holds no version (the tag is the version then).
code_version() { version_get "${1:-HEAD}" 2>/dev/null || true; }

cmd_list() {
    need_gh
    local versions releases
    versions="$(remote_versions)"
    releases="$(releases_json)"
    if [ -z "$versions" ]; then echo "No versions released yet."; return; fi
    printf '%-16s %-12s %s\n' "VERSION" "DATE" "STATUS"
    while read -r v; do
        local row
        row="$(awk -F'\t' -v t="$TAG_PREFIX$v" '$1 == t' <<<"$releases")"
        if [ -n "$row" ]; then
            printf '%-16s %-12s %s\n' "$v" "$(cut -f2 <<<"$row")" "$(cut -f3 <<<"$row")"
        else
            printf '%-16s %-12s %s\n' "$v" "-" "tag only, no release (the run failed or is still going)"
        fi
    done <<<"$versions"
}

# The newest published release of a kind ("release" or "pre-release"); empty when there is none.
last_release() {
    releases_json | awk -F'\t' -v k="${1:-release}" '$3 == k {print $1}' | sed "s/^$TAG_PREFIX//" | grep -E "$VERSION_RE" | sort_versions | head -1 || true
}

cmd_last() {
    need_gh
    local v pre
    v="$(last_release release)"
    pre="$(last_release pre-release)"
    if [ -n "$v" ]; then
        gh release view "$TAG_PREFIX$v" --json tagName,name,publishedAt,url --jq '"\(.tagName)  \(.publishedAt[0:10])  \(.name)\n\(.url)"'
    else
        echo "No release published yet."
    fi
    if [ -n "$pre" ] && { [ -z "$v" ] || [ "$(printf '%s\n%s\n' "$pre" "$v" | sort_versions | head -1)" = "$pre" ]; }; then
        echo "Newer pre-release: $TAG_PREFIX$pre"
    fi
}

# The next version: the latest tag bumped by `patch`, `minor` or `major`. A pre-release bumps to its
# own final version (0.3.0-rc.1 -> 0.3.0). With no tags yet, the version in the code is released as is,
# and when the code is already ahead of the latest tag (bumped by hand) its version is used.
next_version() {
    local bump="${1:-patch}" latest code ma mi pa
    case "$bump" in patch|minor|major) ;; *) die "BUMP must be patch, minor or major, not '$bump'" ;; esac
    git fetch --quiet origin "$BRANCH"
    latest="$(remote_versions | head -1)"
    code="$(code_version "origin/$BRANCH")"
    if [ -z "$latest" ]; then echo "${code:-0.1.0}"; return; fi
    if version_valid "$code" && [ "$(printf '%s\n%s\n' "$code" "$latest" | sort_versions | head -1)" = "$code" ] && [ "$code" != "$latest" ]; then
        echo "$code"; return
    fi
    IFS=. read -r ma mi pa <<<"${latest%%-*}"
    if [[ "$latest" == *-* ]]; then
        # A pre-release: its final version is next, unless a bigger step was asked for.
        case "$bump" in
            patch) ;;
            minor) [ "$pa" = 0 ] || { mi=$((mi + 1)); pa=0; } ;;
            major) [ "$mi" = 0 ] && [ "$pa" = 0 ] || { ma=$((ma + 1)); mi=0; pa=0; } ;;
        esac
    else
        case "$bump" in
            patch) pa=$((pa + 1)) ;;
            minor) mi=$((mi + 1)); pa=0 ;;
            major) ma=$((ma + 1)); mi=0; pa=0 ;;
        esac
    fi
    echo "$ma.$mi.$pa"
}

cmd_next() {
    need_gh
    local latest next
    next="$(next_version "${1:-patch}")"
    latest="$(remote_versions | head -1)"
    echo "latest tag: ${latest:-none}; code on $BRANCH: $(code_version "origin/$BRANCH")"
    echo "next (${1:-patch}): $next"
}

# 0 when the version is free; 1, with the reason, when it is taken.
check_version() {
    local v="${1#"$TAG_PREFIX"}" taken=0 tag
    version_valid "$v" || die "'$v' is not a version such as 0.2.1 or 0.3.0-rc.1"
    tag="$TAG_PREFIX$v"
    if git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then echo "$tag is already tagged on GitHub"; taken=1; fi
    if gh release view "$tag" >/dev/null 2>&1; then echo "$tag is already released: $(gh release view "$tag" --json url --jq .url)"; taken=1; fi
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then echo "$tag exists as a local tag (git tag -d $tag if it is stale)"; taken=1; fi
    return $taken
}

cmd_check() {
    need_gh
    [ -n "${1:-}" ] || die "usage: make check VERSION=x.y.z"
    if check_version "$1"; then echo "$TAG_PREFIX${1#"$TAG_PREFIX"} is free"; else return 1; fi
}

# The CI run of a commit must have passed: the Release workflow runs the tests again, but only after
# minutes of building, and a red or missing CI run usually means the commit was not meant to ship.
check_ci() {
    local sha="$1" runs state
    # A version commit is pushed by the workflow, which starts no CI run, and changes nothing but the
    # version (and lock files that repeat it): the commit before it is the one CI judged.
    while [[ "$(git log -1 --format='%an %s' "$sha")" == "github-actions[bot] Release $TAG_PREFIX"* ]]; do
        sha="$(git rev-parse "$sha^")"
    done
    runs="$(gh run list --workflow "$CI_WORKFLOW" --commit "$sha" --limit 5 --json status,conclusion --jq '.[] | "\(.status) \(.conclusion)"')"
    if grep -q '^completed success$' <<<"$runs"; then echo "CI passed for $(git rev-parse --short "$sha")"; return 0; fi
    state="$(head -1 <<<"$runs")"
    case "$state" in
        "") echo "no CI run for $(git rev-parse --short "$sha")" ;;
        completed*) echo "CI did not pass for $(git rev-parse --short "$sha"): ${state#completed }" ;;
        *) echo "CI is still running for $(git rev-parse --short "$sha") (${state%% *})" ;;
    esac
    return 1
}

# The workflow commits "Release <tag>" to the release branch and tags it once the build and tests have
# passed. Fast-forward the local branch, so the code here carries the new version too.
pull_bump() {
    local v="$1"
    if [ "$(git rev-parse --abbrev-ref HEAD)" != "$BRANCH" ]; then
        echo "$TAG_PREFIX$v is tagged; not on $BRANCH here, so run 'git pull' on $BRANCH to get the version commit"
    elif git pull --quiet --ff-only origin "$BRANCH"; then
        echo "local $BRANCH is at $(git rev-parse --short HEAD), code version $(code_version HEAD)"
    else
        echo "could not fast-forward $BRANCH (local changes in the way?); run 'git pull' to get the version commit"
    fi
}

cmd_verify() {
    need_gh
    local v="${1:-}"
    [ -f "$VERIFY" ] || die "no $VERIFY: copy verify_release.py next to this script"
    python3 "$VERIFY" ${v:+"${v#"$TAG_PREFIX"}"}
}

cmd_start() {
    need_gh
    local v="${1:-}"
    v="${v#"$TAG_PREFIX"}"
    echo "== checking"
    git fetch --quiet --tags origin "$BRANCH"
    local ahead
    ahead="$(git rev-list --count "origin/$BRANCH..$BRANCH")"
    [ "$ahead" = 0 ] || die "$BRANCH has $ahead commit(s) not on GitHub; push them first (git push origin $BRANCH)"
    if [ -z "$v" ]; then
        v="$(next_version "${BUMP:-patch}")"
        echo "next version (${BUMP:-patch}): $v"
    fi
    version_valid "$v" || die "usage: make release [VERSION=x.y.z | BUMP=patch|minor|major]"
    check_version "$v" >&2 || die "pick another version"
    if [ "${CI:-1}" = 0 ] || [ -z "$CI_WORKFLOW" ]; then
        echo "CI check skipped"
    else
        check_ci "$(git rev-parse "origin/$BRANCH")" >&2 || die "wait for CI or fix it; CI=0 releases anyway"
    fi
    echo "releasing $v from origin/$BRANCH $(git rev-parse --short "origin/$BRANCH") (code is at $(code_version "origin/$BRANCH"); latest tag $(remote_versions | head -1 | sed 's/^$/none/'))"

    if [ "${DRY_RUN:-0}" = 1 ]; then echo "dry run: not starting the workflow"; return; fi
    if [ "${YES:-0}" != 1 ]; then
        # Without a terminal nobody can answer, and a release must not start by default.
        [ -t 0 ] || die "not released: no terminal to ask on; YES=1 releases without the question"
        read -r -p "Release $v? [y/N] " answer
        [[ "$answer" =~ ^[Yy] ]] || die "not released"
    fi

    echo "== starting the Release workflow"
    local out run_id
    out="$(gh workflow run "$RELEASE_WORKFLOW" --ref "$BRANCH" -f "version=$v" 2>&1)"
    echo "$out"
    run_id="$(grep -oE 'actions/runs/[0-9]+' <<<"$out" | head -1 | cut -d/ -f3 || true)"
    if [ -z "$run_id" ]; then
        # An older gh prints no link to the run: take the newest manual run, once GitHub has listed it.
        local tries=0
        while [ -z "$run_id" ] && [ "$tries" -lt 6 ]; do
            sleep 5; tries=$((tries + 1))
            run_id="$(gh run list --workflow "$RELEASE_WORKFLOW" --event workflow_dispatch --limit 1 --json databaseId,status --jq '.[] | select(.status != "completed") | .databaseId' 2>/dev/null || true)"
        done
    fi
    if [ "${WATCH:-1}" = 0 ] || [ -z "$run_id" ]; then
        [ -n "$run_id" ] || echo "could not find the run: gh run list --workflow $RELEASE_WORKFLOW"
        echo "== started, NOT followed and NOT verified. When it has finished: git pull, then make verify-release"
        return
    fi
    if ! gh run watch "$run_id" --exit-status; then
        echo "== the run failed: gh run view $run_id --log-failed" >&2
        if git ls-remote --exit-code --tags origin "refs/tags/$TAG_PREFIX$v" >/dev/null 2>&1; then
            pull_bump "$v" >&2
            die "$TAG_PREFIX$v is tagged, so it failed while publishing: fix the cause and re-run the failed jobs (gh run rerun $run_id --failed)"
        fi
        die "$TAG_PREFIX$v was not tagged: nothing was released and the version is still free"
    fi
    pull_bump "$v"
    echo "== released: $(gh release view "$TAG_PREFIX$v" --json url --jq .url)"
    echo "== verifying"
    cmd_verify "$v"
}

# Sourcing the file (for tests) defines the functions without running a command.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

case "${1:-}" in
    list) cmd_list ;;
    last) cmd_last ;;
    next) cmd_next "${2:-${BUMP:-patch}}" ;;
    check) cmd_check "${2:-}" ;;
    start) cmd_start "${2:-}" ;;
    verify) cmd_verify "${2:-}" ;;
    *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

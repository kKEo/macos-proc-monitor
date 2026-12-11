#!/bin/bash
# Tests for the version arithmetic in Support/releases.sh and Support/version.sh. No network: the
# functions that ask GitHub are replaced. Run by CI (.github/workflows/ci.yml): Support/tests/releases_test.sh
set -uo pipefail
# shellcheck source=../releases.sh
. "$(dirname "$0")/../releases.sh"
set +e

failed=0
expect() {
    local name="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then echo "ok   $name"; else echo "FAIL $name: expected '$want', got '$got'"; failed=1; fi
}

# What GitHub would say: the tags, and the version in the code on the release branch.
TAGS="" CODE=""
remote_versions() { printf '%s\n' $TAGS | sort_versions; }
code_version() { echo "$CODE"; }
git() { :; }

expect "sort: numeric, not alphabetic" "0.10.0 0.9.1 0.9.0" "$(printf '0.9.0\n0.10.0\n0.9.1\n' | sort_versions | xargs)"
expect "sort: a pre-release comes before its release" "1.0.0 1.0.0-rc.2 1.0.0-rc.1 0.9.0" "$(printf '1.0.0-rc.1\n0.9.0\n1.0.0\n1.0.0-rc.2\n' | sort_versions | xargs)"

TAGS="0.2.6 0.2.7" CODE="0.2.7"
expect "next: patch" "0.2.8" "$(next_version patch)"
expect "next: minor" "0.3.0" "$(next_version minor)"
expect "next: major" "1.0.0" "$(next_version major)"
expect "next: default is patch" "0.2.8" "$(next_version)"
(next_version huge) >/dev/null 2>&1
expect "next: unknown bump fails" "1" "$?"

TAGS="" CODE="0.1.0"
expect "next: no tags yet, the code's version" "0.1.0" "$(next_version)"

TAGS="0.2.7" CODE="0.4.0"
expect "next: code already ahead of the tags" "0.4.0" "$(next_version)"

TAGS="0.2.7 0.3.0-rc.1" CODE="0.3.0-rc.1"
expect "next: a pre-release steps to its final version" "0.3.0" "$(next_version patch)"
expect "next: minor after a x.y.0 pre-release is that release" "0.3.0" "$(next_version minor)"
expect "next: major after a pre-release" "1.0.0" "$(next_version major)"

expect "valid: 1.2.3" "0" "$(version_valid 1.2.3; echo $?)"
expect "valid: 1.2.3-rc.1" "0" "$(version_valid 1.2.3-rc.1; echo $?)"
expect "valid: v1.2.3 is not" "1" "$(version_valid v1.2.3; echo $?)"
expect "valid: 1.2 is not" "1" "$(version_valid 1.2; echo $?)"
unset -f git
expect "get: the version in the code is valid" "0" "$(version_valid "$(version_get)"; echo $?)"

exit $failed

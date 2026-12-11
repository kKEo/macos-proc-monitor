#!/bin/bash
# The project's version: where it lives in the code and what a valid one looks like. The one place
# that knows both; releases.sh sources this file and the Release workflow calls it.
#
#   version.sh get [git-ref]     the version in the code (in the working tree, or at a ref)
#   version.sh set <version>     write the version into the code
#   version.sh valid <version>   exit 0 when it is a version such as 0.2.1 or 0.3.0-rc.1
#   version.sh file              the file that holds the version
#   version.sh conf <key>        a top-level setting from .release.toml
#
# Settings (.release.toml at the repository root, top-level keys):
#   version_file      the file that holds the version, e.g. "Cargo.toml" or "VERSION"
#   version_pattern   the text around it on its line, with {version} in its place, e.g.
#                     'version = "{version}"'. Default "{version}": a line that is only the version.
#                     The first line that fits and whose {version} starts with a digit is the one.
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'

RELEASE_ROOT="${RELEASE_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
RELEASE_CONF="${RELEASE_CONF:-$RELEASE_ROOT/.release.toml}"

# conf <key> [default]: a top-level string from .release.toml, written "like this" or 'like this'.
# The default stands in for a key that is absent, not for one set to "".
# Only what stands before the first [section] is read; values hold no quote of their own kind.
conf() {
    local value=""
    if [ -f "$RELEASE_CONF" ]; then
        value="$(CONF_KEY="$1" awk '
            BEGIN { key = ENVIRON["CONF_KEY"] }
            /^[ \t]*\[/ { exit }
            {
                line = $0; sub(/^[ \t]+/, "", line)
                if (index(line, key) != 1) next
                rest = substr(line, length(key) + 1)
                if (rest !~ /^[ \t]*=/) next
                sub(/^[ \t]*=[ \t]*/, "", rest)
                q = substr(rest, 1, 1)
                if (q != "\"" && q != "\047") next
                rest = substr(rest, 2); end = index(rest, q)
                if (!end) next
                print "=" substr(rest, 1, end - 1); exit
            }' "$RELEASE_CONF")"
    fi
    # A key that is set keeps its value, also an empty one; the default is for a key that is absent.
    if [ -n "$value" ]; then echo "${value#=}"; else echo "${2:-}"; fi
}

VERSION_FILE="$(conf version_file VERSION)"
VERSION_PATTERN="$(conf version_pattern '{version}')"

version_valid() { [[ "${1:-}" =~ $VERSION_RE ]]; }

# The awk programs below find the version by plain text around it, not by a regular expression, so a
# pattern may hold any character. V_PRE and V_SUF are the parts of the pattern around {version}.
version_get() {
    local source
    if [ -n "${1:-}" ]; then source="$(git -C "$RELEASE_ROOT" show "$1:$VERSION_FILE")" || return 1; else source="$(cat "$RELEASE_ROOT/$VERSION_FILE")" || return 1; fi
    V_PRE="${VERSION_PATTERN%%\{version\}*}" V_SUF="${VERSION_PATTERN#*\{version\}}" awk '
        BEGIN { pre = ENVIRON["V_PRE"]; suf = ENVIRON["V_SUF"] }
        {
            if (pre == "") { rest = $0 } else { i = index($0, pre); if (!i) next; rest = substr($0, i + length(pre)) }
            if (suf == "") { v = rest } else { j = index(rest, suf); if (!j) next; v = substr(rest, 1, j - 1) }
            if (v ~ /^[0-9]/) { print v; exit }
        }' <<<"$source"
}

version_set() {
    local v="${1:-}" tmp
    version_valid "$v" || { echo "'$v' is not a version such as 0.2.1 or 0.3.0-rc.1" >&2; return 1; }
    # Through a temporary file: `sed -i` takes different arguments on macOS and Linux.
    tmp="$(mktemp)"
    V_PRE="${VERSION_PATTERN%%\{version\}*}" V_SUF="${VERSION_PATTERN#*\{version\}}" V_NEW="$v" awk '
        BEGIN { pre = ENVIRON["V_PRE"]; suf = ENVIRON["V_SUF"]; new = ENVIRON["V_NEW"] }
        done { print; next }
        {
            if (pre == "") { i = 1; rest = $0 } else { i = index($0, pre); if (!i) { print; next }; rest = substr($0, i + length(pre)) }
            if (suf == "") { v = rest; after = "" } else { j = index(rest, suf); if (!j) { print; next }; v = substr(rest, 1, j - 1); after = substr(rest, j) }
            if (v !~ /^[0-9]/) { print; next }
            print substr($0, 1, i - 1) pre new after; done = 1
        }' "$RELEASE_ROOT/$VERSION_FILE" > "$tmp" && cat "$tmp" > "$RELEASE_ROOT/$VERSION_FILE"
    rm -f "$tmp"
    [ "$(version_get)" = "$v" ] || { echo "could not set the version in $VERSION_FILE (version_pattern: $VERSION_PATTERN)" >&2; return 1; }
}

# Sourcing the file defines the functions without running a command.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

set -euo pipefail
case "${1:-}" in
    get) version_get "${2:-}" ;;
    set) version_set "${2:-}" ;;
    valid) version_valid "${2:-}" ;;
    file) echo "$VERSION_FILE" ;;
    conf) conf "${2:-}" ;;
    *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

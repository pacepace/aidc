#!/usr/bin/env bash
# release-lib.sh -- the decisions .github/workflows/release.yml makes about a tag, as functions
# tests/unit/test-release-lib.sh can pin without GitHub or a tap: is the tag a pre-release (a
# beta), does that agree with the release's prerelease flag, which branches may it be cut from,
# which tap formulae does it move, and what version does the MCP server report for it.
#
# A pre-release is published as a GitHub prerelease, may be cut from develop, and never becomes
# what `brew install aidc` gets (docs/release-process.md section 7). Which of two tags is newer
# is decided by aidc_semver_cmp (scripts/lib/update.sh), the same rule `aidc update` uses, so the
# workflow and the CLI cannot disagree about where a beta sorts.
#
# Pure functions: no network, no git. Each reports its own failure on stderr and returns
# non-zero. Bash 3.2 compatible, like the CLI.

# shellcheck source=../scripts/lib/update.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/lib/update.sh"

# Succeed when $1 (vX.Y.Z[-pre][+build]) is a pre-release: anything after X.Y.Z, joined by a
# hyphen or a dot, before any build metadata. v2.0.0.rc1 counts, so a dot-joined tag can never
# slip through as a full release and move aidc.rb.
release_is_prerelease() { # tag
    local core="${1#v}"
    core="${core%%+*}"
    case "$core" in
        *-*) return 0 ;;
        *.*.*.*) return 0 ;;
    esac
    return 1
}

# Check a tag against the GitHub release's prerelease flag ("true", "false", or empty on a
# dry-run dispatch, which has no release). A pre-release ships only as a GitHub prerelease, and a
# prerelease only as a pre-release tag.
release_check_prerelease_flag() { # tag flag
    [ -n "$2" ] || return 0
    if release_is_prerelease "$1" && [ "$2" != true ]; then
        echo "tag $1 is a pre-release; publish it as a GitHub prerelease" >&2
        return 1
    fi
    if ! release_is_prerelease "$1" && [ "$2" = true ]; then
        echo "release $1 is marked prerelease but its tag has no pre-release suffix" >&2
        return 1
    fi
    return 0
}

# Print the branches tag $1 may be cut from, one per line, in the order to check them: a release
# only from main; a pre-release from main or develop (merged, reviewed work not yet released,
# which is what a beta is).
release_allowed_branches() { # tag
    echo main
    if release_is_prerelease "$1"; then echo develop; fi
}

# Print the tag a tap formula pins (its url line), or nothing when the file is absent.
release_formula_tag() { # formula-file
    [ -f "$1" ] || return 0
    grep -E '^[[:space:]]+url[[:space:]]+' "$1" | head -n1 \
        | sed -E 's/.*archive\/refs\/tags\/([^"]+)\.tar\.gz.*/\1/'
}

# Decide which formulae tag $1 moves, given the tag the unversioned aidc.rb pins now ($2, empty
# when there is none), the tag aidc@X.Y pins now ($3, likewise) and the SKIP_UNVERSIONED override
# ($4, "1" to hold aidc.rb). Prints `unversioned=0|1 versioned=0|1`.
#   aidc.rb moves only for a release at least as new as the one it pins (a hotfix to an older
#     line never downgrades it) and never for a pre-release.
#   aidc@X.Y moves for every release; a pre-release moves it only while it pins no release.
release_formula_plan() { # tag current-unversioned current-line skip-unversioned
    local unversioned=1 versioned=1
    if release_is_prerelease "$1"; then
        unversioned=0
        if [ -n "$3" ] && ! release_is_prerelease "$3"; then versioned=0; fi
    elif [ -n "$2" ] && [ "$(aidc_semver_cmp "$1" "$2")" = "-1" ]; then
        unversioned=0
    fi
    [ "${4:-0}" = 1 ] && unversioned=0
    echo "unversioned=${unversioned} versioned=${versioned}"
}

# Print the version the MCP server reports for tag $1: the Python package's own version, which
# PEP 440 spells differently for a pre-release (v2.0.0-beta.1 -> 2.0.0b1, v2.0.0-rc.2 -> 2.0.0rc2,
# v2.0.0-alpha3 -> 2.0.0a3). Build metadata becomes a PEP 440 local version (+sha.abc). A
# pre-release label PEP 440 has no form for (anything but alpha, beta, rc and their short forms)
# is refused, so a tag the Python version cannot follow is caught before it is cut.
release_python_version() { # tag
    local v="${1#v}" build="" core pre label num
    case "$v" in *+*) build="+${v#*+}"; v="${v%%+*}" ;; esac
    core="$(printf '%s' "$v" | cut -d. -f1-3 | sed 's/-.*//')"
    pre="${v#"$core"}"; pre="${pre#[-.]}"
    if [ -z "$pre" ]; then echo "${core}${build}"; return 0; fi
    label="$(printf '%s' "$pre" | sed -E 's/^([A-Za-z]+).*/\1/')"
    num="$(printf '%s' "$pre" | sed -E 's/^[A-Za-z]+\.?//')"
    case "$num" in ''|*[!0-9]*)
        [ -z "$num" ] || { echo "pre-release '$pre' of $1 has no PEP 440 form" >&2; return 1; }
        num=0 ;;
    esac
    case "$label" in
        alpha|a) label=a ;;
        beta|b) label=b ;;
        rc|c) label=rc ;;
        *) echo "pre-release '$pre' of $1 has no PEP 440 form (use alpha, beta or rc)" >&2; return 1 ;;
    esac
    echo "${core}${label}${num}${build}"
}

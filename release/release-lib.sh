#!/usr/bin/env bash
# release-lib.sh -- the decisions .github/workflows/release.yml makes about a tag, as functions
# tests/unit/test-release-lib.sh can pin without GitHub or a tap: is the tag a pre-release (a
# beta), does that agree with the release's prerelease flag, which branches may it be cut from,
# which tap formulae does it move (and which older lines' formulae it re-renders, each keeping
# the tag it pins), how a formula is rendered, and what version does the MCP server report for it.
#
# A pre-release is published as a GitHub prerelease, may be cut from develop, and never becomes
# what `brew install aidc` gets (docs/release-process.md section 7). Which of two tags is newer
# is decided by aidc_semver_cmp (scripts/lib/update.sh), the same rule `aidc update` uses, so the
# workflow and the CLI cannot disagree about where a beta sorts.
#
# No network, no git; release_formula_render writes the one file it is given. Each reports its own failure on stderr and returns
# non-zero. Bash 3.2 compatible, like the CLI.

# shellcheck source=../scripts/lib/update.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/lib/update.sh"

# Succeed when $1 (vX.Y.Z[-pre][+build]) is a pre-release: anything after X.Y.Z, joined by a
# hyphen or a dot, before any build metadata. v2.0.0.rc1 counts, so a dot-joined tag can never
# slip through as a full release and move aidc.rb.
release_is_prerelease() { # tag
    aidc_is_prerelease "$1"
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

# Print the sha256 a tap formula pins (its sha256 line), or nothing when the file is absent.
release_formula_sha() { # formula-file
    [ -f "$1" ] || return 0
    grep -E '^[[:space:]]+sha256[[:space:]]+' "$1" | head -n1 \
        | sed -E 's/^[[:space:]]+sha256[[:space:]]+"([^"]*)".*/\1/'
}

# Succeed when $1 may be substituted into a formula template: letters, digits, dot, underscore
# and hyphen only, and not empty (the characters the workflow has always allowed).
release_check_value() { # value
    case "$1" in
        *[!a-zA-Z0-9._-]*|"") echo "substitution value contains forbidden characters: '$1'" >&2; return 1 ;;
    esac
    return 0
}

# Print MAJOR.MINOR of tag $1 (v2.0.0-beta.3 -> 2.0), or fail saying why.
release_major_minor() { # tag
    local mm
    mm="$(printf '%s\n' "$1" | sed -E 's/^v([0-9]+\.[0-9]+).*/\1/')"
    if printf '%s' "$mm" | grep -Ex '[0-9]+\.[0-9]+' >/dev/null; then echo "$mm"; return 0; fi
    echo "could not derive MAJOR_MINOR from $1" >&2
    return 1
}

# Render formula template $1 to $2 for tag $3 with tarball checksum $4. Every substitution value
# is checked first (release_check_value); nothing is written when one fails. Homebrew derives
# the class name of aidc@X.Y by deleting the dot (aidc@1.9 -> AidcAT19), so the safe form drops it.
release_formula_render() { # template dest tag sha256
    local mm safe v
    mm="$(release_major_minor "$3")" || return 1
    safe="$(printf '%s' "$mm" | tr -d .)"
    for v in "$3" "$4" "$mm" "$safe"; do release_check_value "$v" || return 1; done
    sed -e "s/__VERSION__/${3}/g" \
        -e "s/__SHA256__/${4}/g" \
        -e "s/__VERSION_TAG__/${mm}/g" \
        -e "s/__VERSION_TAG_SAFE__/${safe}/g" \
        "$1" > "$2"
}

# Print, one a line as `<file> <tag> <sha256>`, every versioned formula in tap formula folder $1
# other than this release's line's (aidc@$2.rb), each with the tag and checksum it pins now, so
# the workflow re-renders each from the current template without changing what it pins: an
# older line's formula made from an older template (aidc@1.9 was keg-only, with no aidc command)
# then installs the aidc command too. Each value is checked: the line in the file's name, a
# canonical tag of that same line, a 64-hex sha256; one that fails is named on stderr, nothing
# is printed and it returns 1, so a formula that cannot be read is never rendered half right.
release_formula_others() { # tap-formula-dir this-major-minor
    local f name line tag sha out="" bad=0
    for f in "$1"/aidc@*.rb; do
        [ -f "$f" ] || continue
        name="${f##*/}"; line="${name#aidc@}"; line="${line%.rb}"
        [ "$line" != "$2" ] || continue
        tag="$(release_formula_tag "$f")"
        sha="$(release_formula_sha "$f")"
        if ! printf '%s' "$line" | grep -Ex '[0-9]+\.[0-9]+' >/dev/null; then
            echo "${name}: not a formula of a major.minor line" >&2; bad=1; continue
        fi
        if ! printf '%s' "$tag" | grep -Ex 'v[0-9]+\.[0-9]+\.[0-9]+([.-][a-zA-Z0-9]([a-zA-Z0-9.]*[a-zA-Z0-9])?)?(\+[a-zA-Z0-9]([a-zA-Z0-9.]*[a-zA-Z0-9])?)?' >/dev/null; then
            echo "${name}: the tag it pins cannot be read (got '${tag}')" >&2; bad=1; continue
        fi
        if [ "$(release_major_minor "$tag")" != "$line" ]; then
            echo "${name}: pins ${tag}, which is not of the ${line} line" >&2; bad=1; continue
        fi
        if ! printf '%s' "$sha" | grep -Ex '[0-9a-f]{64}' >/dev/null; then
            echo "${name}: the sha256 it pins cannot be read (got '${sha}')" >&2; bad=1; continue
        fi
        out="${out}${f} ${tag} ${sha}
"
    done
    [ "$bad" = 0 ] || return 1
    printf '%s' "$out"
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

#!/usr/bin/env bash
# Library for `aidc update`: how was this CLI installed, and is a newer
# release out? Pure functions apart from the two GitHub release lookups
# (curl, which tests/unit stubs) -- no docker -- so tests/unit can pin them
# without a daemon. Bash 3.2 compatible (no sort -V: BSD sort on
# macOS has no such flag).

# Print how the aidc tree rooted at $1 was installed:
#   git        a clone/checkout (.git present; a worktree's .git is a file)
#   brew       a Homebrew keg (…/Cellar/aidc/<ver>/libexec or aidc@X.Y)
#   installer  install.sh layout (~/.local/share/aidc/aidc-<version>)
#   unknown    anything else (copied by hand, vendored, …)
aidc_install_kind() { # root
    local root="$1"
    if [ -d "${root}/.git" ] || [ -f "${root}/.git" ]; then
        printf 'git\n'; return 0
    fi
    case "$root" in
        */Cellar/aidc/*|*/Cellar/aidc@*/*) printf 'brew\n'; return 0 ;;
    esac
    case "$(basename "$root")" in
        aidc-[0-9]*)
            case "$(basename "$(dirname "$root")")" in
                aidc) printf 'installer\n'; return 0 ;;
            esac ;;
    esac
    printf 'unknown\n'
}

# Print the Homebrew formula name a keg path was installed from: `aidc` for
# …/Cellar/aidc/<ver>/libexec, `aidc@1.3` for the versioned line. The tap
# publishes both, and `brew upgrade` must name the one that is installed.
aidc_brew_formula() { # root
    local rest="${1##*/Cellar/}"
    printf '%s\n' "${rest%%/*}"
}

# Compare two release tags (vX.Y.Z with an optional -pre-release and +build
# suffix) by semver precedence. Prints -1, 0 or 1 for a<b, a=b, a>b. Build
# metadata is ignored; a pre-release ranks below its release (v2.0.0-beta.1 <
# v2.0.0), so someone on a beta is offered the release when it ships; two
# pre-releases compare identifier by identifier, numbers as numbers (beta.2 <
# beta.11) and below words (1 < rc), a shorter list first when all else is
# equal (beta < beta.1).
aidc_semver_cmp() { # a b
    local a="${1#v}" b="${2#v}"
    a="${a%%+*}"; b="${b%%+*}"
    # The pre-release follows a hyphen, or a dot after X.Y.Z (v2.0.0.rc1), as aidc_is_prerelease.
    local ac bc ap="" bp=""
    case "$a" in
        *-*) ac="${a%%-*}"; ap="${a#*-}" ;;
        *) ac="$(printf '%s' "$a" | cut -d. -f1-3)"; [ "$ac" = "$a" ] || ap="${a#"$ac".}" ;;
    esac
    case "$b" in
        *-*) bc="${b%%-*}"; bp="${b#*-}" ;;
        *) bc="$(printf '%s' "$b" | cut -d. -f1-3)"; [ "$bc" = "$b" ] || bp="${b#"$bc".}" ;;
    esac
    local i x y
    for i in 1 2 3; do
        x="$(printf '%s' "$ac" | cut -d. -f"$i")"
        y="$(printf '%s' "$bc" | cut -d. -f"$i")"
        x="${x:-0}"; y="${y:-0}"
        if [ "$x" -lt "$y" ]; then printf -- '-1\n'; return 0; fi
        if [ "$x" -gt "$y" ]; then printf '1\n'; return 0; fi
    done
    if [ -z "$ap" ] && [ -z "$bp" ]; then printf '0\n'; return 0; fi
    if [ -z "$ap" ]; then printf '1\n'; return 0; fi
    if [ -z "$bp" ]; then printf -- '-1\n'; return 0; fi
    local n=1 xn yn first
    while :; do
        x="$(printf '%s' "$ap" | cut -d. -f"$n")"
        y="$(printf '%s' "$bp" | cut -d. -f"$n")"
        # cut prints the whole line when there is no dot; past the end is empty.
        case "$ap" in *.*) : ;; *) [ "$n" -gt 1 ] && x="" ;; esac
        case "$bp" in *.*) : ;; *) [ "$n" -gt 1 ] && y="" ;; esac
        if [ -z "$x" ] && [ -z "$y" ]; then printf '0\n'; return 0; fi
        if [ -z "$x" ]; then printf -- '-1\n'; return 0; fi
        if [ -z "$y" ]; then printf '1\n'; return 0; fi
        xn=0; yn=0
        case "$x" in *[!0-9]*) : ;; *) xn=1 ;; esac
        case "$y" in *[!0-9]*) : ;; *) yn=1 ;; esac
        if [ "$xn" = 1 ] && [ "$yn" = 1 ]; then
            if [ "$x" -lt "$y" ]; then printf -- '-1\n'; return 0; fi
            if [ "$x" -gt "$y" ]; then printf '1\n'; return 0; fi
        elif [ "$xn" = 1 ]; then printf -- '-1\n'; return 0
        elif [ "$yn" = 1 ]; then printf '1\n'; return 0
        elif [ "$x" != "$y" ]; then
            first="$(printf '%s\n%s\n' "$x" "$y" | LC_ALL=C sort | head -n1)"
            if [ "$first" = "$x" ]; then printf -- '-1\n'; else printf '1\n'; fi
            return 0
        fi
        n=$((n + 1))
    done
}

# Succeed when tag $1 is a release version (vX.Y.Z, any suffix) newer than this aidc's
# ($AIDC_VERSION_TAG, compared as aidc_semver_cmp does). A tag that is not a version is never
# newer. `aidc images prune` keeps such images: an older CLI must not remove a newer release's.
aidc_newer_version_tag() { # tag
    printf '%s' "$1" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+([.+_-].*)?$' >/dev/null || return 1
    [ "$(aidc_semver_cmp "${1//_/+}" "${AIDC_VERSION_TAG//_/+}")" = 1 ]
}

# Succeed when tag $1 is a pre-release: anything after X.Y.Z, joined by a hyphen or a dot,
# before any build metadata (v2.0.0-beta.1, v2.0.0.rc1). release/release-lib.sh asks the same.
aidc_is_prerelease() { # tag
    local core="${1#v}"
    core="${core%%+*}"
    case "$core" in *-*|*.*.*.*) return 0 ;; esac
    return 1
}

# Print the newest release tag of $1 (owner/repo), pre-releases included, by aidc_semver_cmp;
# nothing when the API call fails. GitHub's "latest" never names a pre-release, so an install of
# one follows this instead: it is offered the next beta, then the release.
aidc_newest_release_tag() { # repo
    local json tags t best=""
    json=$(curl -fsSL "https://api.github.com/repos/${1}/releases?per_page=50" 2>/dev/null) || return 0
    # Every "tag_name": "..." pair, whether the JSON is one line or pretty-printed.
    tags=$(printf '%s' "$json" | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | sed 's/.*"\([^"]*\)"$/\1/')
    for t in $tags; do
        printf '%s' "$t" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+' >/dev/null || continue
        if [ -z "$best" ] || [ "$(aidc_semver_cmp "$t" "$best")" = 1 ]; then best="$t"; fi
    done
    [ -z "$best" ] || printf '%s\n' "$best"
}

# Print the Homebrew formula that carries tag $1: aidc@MAJOR.MINOR, the tap's versioned line.
aidc_brew_line_formula() { # tag
    printf 'aidc@%s\n' "$(printf '%s' "${1#v}" | cut -d. -f1-2)"
}

# Print the tag of the latest GitHub release for $1 (owner/repo), or nothing
# if the API call fails. Same parse as install.sh's latest_tag: the first match by a filter that
# reads all its input, so the pipe is never closed on curl while it writes.
aidc_latest_release_tag() { # repo
    curl -fsSL "https://api.github.com/repos/${1}/releases/latest" 2>/dev/null \
        | awk '/"tag_name"/ && !seen++' | sed 's/.*"tag_name"[^"]*"\([^"]*\)".*/\1/'
}

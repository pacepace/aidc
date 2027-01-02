#!/usr/bin/env bash
# aidc user creds <name> [--out FILE] [--duration D] [--token] [--revoke]: a kubeconfig for the
# user's ServiceAccount (aidc-user in <prefix>-u-<name>), holding a token from the TokenRequest
# API and the cluster's server and CA from the credentials in use (one replaced where it is keeps its own). The admin runs it (aidc user
# add does), and so may the user, with their own kubeconfig, to renew it before it expires.
#
# The token goes only into the file (mode 0600, never inside a git work tree), or to stdout with
# --token; never into a log line. --revoke replaces the ServiceAccount, which invalidates every
# token issued for it before, then issues a new one (admin only).
#
# --for <person> (K8S-29): that person's own login to the same area instead, a ServiceAccount
# aidc-user-<person> of its own (an admin makes it); --revoke then replaces only theirs, --remove
# ends it, and --list says who has one. A person renews theirs with no --for: the login says whose
# it is.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

USAGE="aidc user creds <name> [--for PERSON] [--out FILE] [--duration D] [--token] [--revoke] | <name> --for PERSON --remove | <name> --list"
USER_NAME="" OUT="" DURATION="" PRINT_TOKEN="" REVOKE="" PERSON="" REMOVE="" LIST=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) exec bash "$AIDC_SCRIPTS/cmd-user.sh" --help ;;
        --out|--duration|--for)
            [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
            case "$1" in --out) OUT="$2" ;; --duration) DURATION="$2" ;; --for) PERSON="$2" ;; esac
            shift 2 ;;
        --token) PRINT_TOKEN=1; shift ;;
        --revoke) REVOKE=1; shift ;;
        --remove) REMOVE=1; shift ;;
        --list) LIST=1; shift ;;
        -*) die "unknown option: $1 (${USAGE})" ;;
        *)
            [ -z "$USER_NAME" ] || die "aidc user creds takes one name (got: ${USER_NAME} $1)"
            USER_NAME="$1"; shift ;;
    esac
done
[ -n "$USER_NAME" ] || die "usage: ${USAGE}"
k8s_valid_label "$USER_NAME" || die "user name '${USER_NAME}' must be lowercase letters, digits and dashes (a DNS label)"
[ -z "$PRINT_TOKEN" ] || [ -z "$OUT" ] || die "--token prints the token instead of writing a file: not with --out"
[ -z "$PERSON" ] || k8s_valid_label "$PERSON" || die "person '${PERSON}' must be lowercase letters, digits and dashes (a DNS label)"
[ -z "$REMOVE" ] || [ -n "$PERSON" ] || die "--remove ends one person's login: say whose with --for (aidc user remove ${USER_NAME} removes the user)"
[ -z "$REMOVE$LIST" ] || [ -z "$OUT$DURATION$PRINT_TOKEN$REVOKE" ] || die "--list and --remove issue no login: not with --out, --duration, --token or --revoke"
[ -z "$LIST" ] || [ -z "$PERSON" ] || die "--list says everyone who has a login: not with --for"
export AIDC_K8S_LOGIN_QUIET=1   # this renews: the login in use is not renewed, or spoken of, first
k8s_as_admin
k8s_require || exit 1
PEOPLE="$AIDC_SCRIPTS/k8s/person-login.sh"
[ -z "$LIST" ] || exec bash "$PEOPLE" list "$USER_NAME"
[ -z "$REMOVE" ] || exec bash "$PEOPLE" remove "$USER_NAME" "$PERSON"
# No credentials where the admission policies cannot exist (lib.sh, K8S_NO_VAP_WHY).
k8s_has_vap || die "$K8S_NO_VAP_WHY"
DURATION="${DURATION:-$AIDC_K8S_USER_TOKEN_TTL}"
if [ -z "$DURATION" ] || ! printf '%s' "$DURATION" | grep -Ex '([0-9]+h)?([0-9]+m)?([0-9]+s)?' >/dev/null; then
    die "token lifetime '${DURATION}' is not a duration such as 720h or 90m"
fi

ns=$(k8s_user_ns "$USER_NAME")
ctx="${ns}"

# Whose login is in use. A person renews their own with no --for; one whose machine is set up for
# another aidc user renews with the login it keeps for this one.
sa_prefix="system:serviceaccount:${AIDC_K8S_PREFIX}-u-"
whoami() { k8s_kubectl auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null || true; }
me=$(whoami)
kept=$(k8s_user_kubeconfig "$USER_NAME")
case "$me" in
    "${sa_prefix}${USER_NAME}:"*) ;;
    "$sa_prefix"*)
        [ -f "$kept" ] || die "you are ${me#system:serviceaccount:} here, and this machine keeps no login for ${USER_NAME} (${kept}): an admin makes one with aidc user creds ${USER_NAME}"
        AIDC_K8S_KUBECONFIG="$kept"
        # shellcheck disable=SC2034  # k8s_kubectl reads it
        AIDC_K8S_CONTEXT="$ctx"
        me=$(whoami) ;;
esac
OWN=""   # the person whose own login is in use
# With the admin's login (K8S-32), the login this machine keeps for that user is the one asked for: it is
# replaced where it is, as it would renew itself, ended or not, and a person's stays that person's.
MINE="" HERE=""
if [ -n "${AIDC_K8S_AS_ADMIN:-}" ] && [ -n "$K8S_ADMIN_LOGIN" ] && HERE=$(k8s_login_for "$USER_NAME"); then
    MINE="${HERE#*$'\t'}" HERE="${HERE%%$'\t'*}"
fi
case "${MINE:-$me}" in "${sa_prefix}${USER_NAME}:${K8S_USER_SA}-"*) OWN="${MINE:-$me}" OWN="${OWN#"${sa_prefix}${USER_NAME}:${K8S_USER_SA}-"}" ;; esac
ASKED="$PERSON"
[ -n "$PERSON" ] || [ -n "$REVOKE" ] || PERSON="$OWN"
SA="$K8S_USER_SA"
WHO="$USER_NAME"
if [ -n "$PERSON" ]; then SA=$(k8s_person_sa "$PERSON") WHO="${PERSON} (in ${USER_NAME}'s area)"; fi

# Where the file goes: --out; else the kubeconfig aidc is configured with when it is this
# login's own (renewing in place, never another person's over it); else
# ~/.config/aidc/users/<name>.kubeconfig, or <name>.<person>.kubeconfig for a person's.
if [ -z "$OUT" ] && [ -z "$PRINT_TOKEN" ]; then
    if [ "$PERSON" = "$OWN" ] && [ -n "$MINE" ]; then
        OUT="$HERE"
    elif [ "$PERSON" = "$OWN" ] && [ -n "$AIDC_K8S_KUBECONFIG" ] && [ -f "$AIDC_K8S_KUBECONFIG" ] \
            && [ "$(k8s_kubectl config current-context 2>/dev/null || true)" = "$ctx" ]; then
        OUT="$AIDC_K8S_KUBECONFIG"
    else
        OUT=$(k8s_user_kubeconfig "${USER_NAME}${PERSON:+.${PERSON}}")
    fi
fi
if [ -n "$OUT" ]; then
    case "$OUT" in /*) ;; *) OUT="${PWD%/}/${OUT}" ;; esac
    # A file kept elsewhere behind a link (on an encrypted disk, say) is renewed there: the link stays.
    NAMED="$OUT"
    if [ -L "$OUT" ]; then OUT=$(readlink -f "$OUT") && [ -n "$OUT" ] || die "cannot follow the link ${NAMED}"; fi
    # Never over a login that is someone else's, however the file was chosen: it would leave their machine in
    # after they are removed. Asked here, before anything is revoked or made.
    held=$( [ ! -f "$OUT" ] || k8s_login_whose "$OUT" "$ctx" || true)
    case "$held" in
        ""|"${sa_prefix}${USER_NAME}:${SA}") ;;
        "${sa_prefix}${USER_NAME}:"*) die "${NAMED} holds another login to ${USER_NAME}'s area (${held##*:}), not ${SA}'s: nothing was written or revoked; write this one to another file with --out FILE" ;;
    esac
    # The cluster as the credentials in use reach it: its server and CA. A login replaced where it is keeps its own:
    # the admin's may reach the cluster another way. Read from the files alone, before anything is revoked or made.
    view=$(k8s_kubectl config view --minify --raw -o json 2>/dev/null) || die "cannot read the current kubeconfig context"
    if [ -n "$HERE" ] && [ "$NAMED" = "$HERE" ]; then
        # shellcheck disable=SC2030,SC2034  # k8s_kubectl's, in this subshell alone
        theirs=$(AIDC_K8S_KUBECONFIG="$HERE" AIDC_K8S_CONTEXT="$ctx"; k8s_kubectl config view --minify --raw -o json 2>/dev/null) \
            && [ -n "$(printf '%s' "$theirs" | jq -r '.clusters[0].cluster.server // empty')" ] || theirs="$view"
        ca_of() { printf '%s' "$1" | jq -r '.clusters[0].cluster["certificate-authority-data"] // empty'; }
        [ -z "$(ca_of "$view")" ] || [ -z "$(ca_of "$theirs")" ] || [ "$(ca_of "$view")" = "$(ca_of "$theirs")" ] \
            || die "the admin's login and ${HERE} are for two different clusters (their CAs differ): nothing was written or revoked"
        view="$theirs"
    fi
    # Never into a repo: a kubeconfig committed by mistake is a credential on GitHub. The nearest
    # folder that exists is asked, before anything is made; a path the repo ignores is allowed.
    probe=$(dirname "$OUT")
    while [ ! -d "$probe" ]; do probe=$(dirname "$probe"); done
    if [ "$(git -C "$probe" rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ] \
            && ! git -C "$probe" check-ignore -q -- "$OUT" 2>/dev/null; then
        die "${OUT} is inside a git work tree ($(git -C "$probe" rev-parse --show-toplevel)) and not ignored there: a kubeconfig holds a token; write it outside any repo (--out)"
    fi
fi

if [ -n "$PERSON" ]; then
    # Theirs already, and only a new token asked for: nothing is made, which they may not. With the admin's
    # login, one asked for by name is made if it is gone; one only found here is not: it was removed.
    if [ "$PERSON" != "$OWN" ] || [ -n "$REVOKE" ] || { [ -n "$MINE" ] && [ -n "$ASKED" ]; }; then bash "$PEOPLE" "${REVOKE:+re}make" "$USER_NAME" "$PERSON" || exit 1; fi
elif [ -n "$REVOKE" ]; then
    info "revoking every token of ${K8S_USER_SA} in ${ns}: replacing the ServiceAccount"
    k8s_kubectl -n "$ns" delete serviceaccount "$K8S_USER_SA" --ignore-not-found --wait=true >&2 \
        || die "could not delete ServiceAccount ${K8S_USER_SA} in ${ns} (revoking takes an admin)"
    k8s_render_user_access "$USER_NAME" | k8s_kubectl apply -f - >/dev/null \
        || die "could not apply ${USER_NAME}'s credentials again in ${ns}"
fi

# The token. Its error, if any, may name the ServiceAccount but never holds a token.
errf=$(mktemp)
trap 'rm -f "$errf"' EXIT
token=$(k8s_kubectl -n "$ns" create token "$SA" --duration "$DURATION" 2>"$errf") \
    || die "could not issue a token for ${SA} in ${ns}: $(tail -n1 "$errf") ($(if [ -n "$MINE" ] && [ -n "$OWN" ] && [ -z "$ASKED" ]; then
        printf "was %s's login removed? aidc user creds %s --for %s gives them a new one" "$OWN" "$USER_NAME" "$OWN"; else printf 'is %s added? aidc user add %s' "$USER_NAME" "$USER_NAME"; fi))"
printf '%s' "$token" | grep -Ex '[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*' >/dev/null \
    || die "the cluster's answer to the token request is not a token"

# When it really expires: the API server may give less than was asked.
exp=$(k8s_token_times "$token" | cut -d' ' -f2 || true)
until=""
if [ -n "$exp" ]; then
    until=$(date -u -d "@${exp}" +%FT%TZ 2>/dev/null || date -u -r "$exp" +%FT%TZ 2>/dev/null || true)
fi

if [ -n "$PRINT_TOKEN" ]; then
    printf '%s\n' "$token"
    info "token for ${SA} in ${ns}${until:+, valid until ${until}}"
    exit 0
fi

server=$(printf '%s' "$view" | jq -r '.clusters[0].cluster.server // empty')
[ -n "$server" ] || die "the current kubeconfig context names no cluster server"
ca=$(printf '%s' "$view" | jq -r '.clusters[0].cluster["certificate-authority-data"] // empty')
if [ -z "$ca" ]; then
    cafile=$(printf '%s' "$view" | jq -r '.clusters[0].cluster["certificate-authority"] // empty')
    if [ -n "$cafile" ]; then
        [ -r "$cafile" ] || die "cannot read the cluster's CA file ${cafile}"
        ca=$(base64 < "$cafile" | tr -d '\n')
    fi
fi
insecure=$(printf '%s' "$view" | jq -r '.clusters[0].cluster["insecure-skip-tls-verify"] // false')
tlsname=$(printf '%s' "$view" | jq -r '.clusters[0].cluster["tls-server-name"] // empty')
[ -n "$ca" ] || [ "$insecure" = true ] || info "the current context has no CA: the kubeconfig trusts the system's CAs"

# The folder: one this makes is the admin's alone (0700, with any parents it makes); aidc's own
# folder of kubeconfigs is kept so; any other folder that exists is left as it is (--out may
# name $HOME or /tmp). The file itself is 0600.
outdir=$(dirname "$OUT")
if [ ! -d "$outdir" ]; then
    (umask 077 && mkdir -p "$outdir") || die "cannot make ${outdir}"
elif [ "$outdir" = "$(dirname "$(k8s_user_kubeconfig x)")" ]; then
    chmod 0700 "$outdir" 2>/dev/null || true
fi
tmp=$(umask 077 && mktemp "$(dirname "$OUT")/.aidc-kubeconfig.XXXXXX")
old=$(umask 077 && mktemp "$(dirname "$OUT")/.aidc-kubeconfig-old.XXXXXX")
trap 'rm -f "$errf" "$tmp" "$old"' EXIT
# A file that is there already may hold other clusters' contexts and credentials (a kubeconfig
# merged into ~/.kube/config, say): only this user's entries change and every other one is kept.
# The context named <prefix>-u-<name> is updated, with the user and cluster entries it names (or
# added, named after it); a file that is not a kubeconfig is refused, never replaced. A file
# holding only this user's context comes out as a new one would. The existing file is read
# through a 0600 file beside it, never the command line, as the new token is (stdin).
others=0
if [ -s "$OUT" ]; then
    { yq -o=json '.' "$OUT" > "$old" 2>/dev/null \
        && jq -e 'type == "object" and ((.kind // "Config") == "Config")' "$old" >/dev/null 2>&1; } \
        || die "${OUT} is there and is not a kubeconfig: nothing written (move it, or write elsewhere with --out)"
    others=$(jq --arg ctx "$ctx" '[(.contexts // [])[] | select(.name != $ctx)] | length' "$old")
else
    echo '{}' > "$old"
fi
jq --arg ctx "$ctx" --arg ns "$ns" --arg server "$server" --arg ca "$ca" \
    --arg tlsname "$tlsname" --argjson insecure "$insecure" --rawfile token /dev/stdin '
    def upsert($name; $key; $val):
        if any(.[]; .name == $name) then map(if .name == $name then .[$key] = $val else . end)
        else . + [{name: $name, ($key): $val}] end;
    # A cluster entry keeps what else it says (a proxy-url, extensions): only the server and
    # the trust settings are set: a CA file it named gives way to the CA data written, and an
    # insecure flag the credentials in use do not have is dropped.
    def cluster_of($cl; $new):
        (first(.[] | select(.name == $cl) | .cluster) // {}) + $new
        | if has("certificate-authority-data") then del(.["certificate-authority"]) else . end
        | if ($new | has("insecure-skip-tls-verify")) then . else del(.["insecure-skip-tls-verify"]) end;
    (first((.contexts // [])[] | select(.name == $ctx)) // {}) as $c
    | ($c.context.cluster // $ctx) as $cl | ($c.context.user // $ctx) as $u
    | .apiVersion = "v1" | .kind = "Config" | .preferences = (.preferences // {})
    | .clusters = ((.clusters // []) | upsert($cl; "cluster"; cluster_of($cl; {server: $server}
        + (if $ca != "" then {"certificate-authority-data": $ca} else {} end)
        + (if $insecure then {"insecure-skip-tls-verify": true} else {} end)
        + (if $tlsname != "" then {"tls-server-name": $tlsname} else {} end))))
    | .users = ((.users // []) | upsert($u; "user"; {token: ($token | rtrimstr("\n"))}))
    | .contexts = ((.contexts // []) | upsert($ctx; "context"; ($c.context // {}) + {cluster: $cl, user: $u, namespace: $ns}))
    | .["current-context"] = (if (.["current-context"] // "") == "" then $ctx else .["current-context"] end)
    ' "$old" <<<"$token" | yq -P '.' > "$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" "$OUT"
rm -f "$old"
if [ "$others" -gt 0 ]; then
    info "${OUT} holds ${others} other context(s): only ${ctx}'s entries were changed, the others are as they were"
    cur=$(yq -r '.["current-context"] // ""' "$OUT")
    [ "$cur" = "$ctx" ] || info "its current context stays ${cur}: use ${ctx} with kubectl --context ${ctx}"
fi

info "kubeconfig for ${WHO} (ServiceAccount ${SA} in ${ns}${until:+, valid until ${until}}): ${OUT}"
if [ "$NAMED" != "$AIDC_K8S_KUBECONFIG" ] && { [ -z "$MINE" ] || [ "$NAMED" != "$HERE" ]; }; then
    if [ -n "$PERSON" ]; then
        info "hand it to ${PERSON} privately; on their machine it is $(k8s_user_kubeconfig "$USER_NAME" | sed "s|^${HOME}/|~/|") (mode 0600), and they add --user ${USER_NAME} to a command, or keep it with aidc user use ${USER_NAME}"
    else info "hand it to ${USER_NAME} privately; on their machine, once: aidc connection add <a name for this cluster> cluster --kubeconfig <that file>"; fi
fi
info "renew before it expires: aidc user creds ${USER_NAME} (${PERSON:-${USER_NAME}} with this kubeconfig, or an admin${PERSON:+ with --for ${PERSON}})"

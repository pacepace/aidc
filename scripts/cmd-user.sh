#!/usr/bin/env bash
# desc: Choose, add, credential and remove users on the Kubernetes backend (namespace, disk, kubeconfig).
#
# Usage: aidc user <use|add|creds|allow-network|move|remove> <name> [options]
#
# Users exist on the Kubernetes backend only (docs/design-12-kubernetes.md, "Users and
# credentials"): each has a namespace and one disk shared by their sessions, and their own
# namespace-scoped credentials. Each subcommand is scripts/k8s/user-<name>.sh.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"

usage() {
    cat <<'USAGE'
aidc user <use|add|creds|allow-network|move|remove> <name> [options]

  use [<name>|--own]
           Work as the aidc user <name> from now on, on this machine: every command about
           sessions, repos, git, Claude accounts or the MCP server in the cluster is then
           about theirs, with their settings, and says so. --own goes back to your own user;
           with no name, says which one is in use. For one command, add --user <name> to it.
           What is about this machine or the whole cluster (sync, rebuild, user, k8s, and
           storage but for its cluster commands: unlock, lock, keys, setup --cluster) stays
           yours. Their settings are kept on the cluster, for everyone who works
           as them: aidc config global [edit] --user <name>.
  add <name> [--encrypted] [--out FILE] [--duration D]
           (admin) Create <name>'s area in the cluster of the `kubernetes:` config: a
           namespace (Pod Security "baseline") and a disk (on kubernetes.storage_class)
           that all of <name>'s sessions share, and <name>'s credentials: a ServiceAccount
           that may do what aidc does in that namespace and nothing in any other, one for
           their MCP server, and a kubeconfig for <name> (see creds). The new user then
           adds their own GitHub login and Claude accounts; the admin never handles them
           (they run `aidc git start`, log in to GitHub with `aidc git login` and to Claude
           through `aidc git attach`). Safe to run again. Needs a cluster with
           ValidatingAdmissionPolicy (Kubernetes 1.30 or later); add and creds refuse
           without it. --encrypted: storage of their own under a key only they have
           (a self-run cluster with ZFS; they then run aidc storage setup --cluster).
           Pages are held to kubernetes.ingress.domain as configured here.
  creds <name> [--for PERSON] [--out FILE] [--duration D] [--token] [--revoke]
           Issue <name>'s kubeconfig again: a new token (kubernetes.user_token_ttl, default
           720h, or --duration) and the cluster's server and CA from the credentials in
           use (a login replaced where it is keeps its own). Written mode 0600 to ~/.config/aidc/users/<name>.kubeconfig (or --out;
           renewed in place when aidc is configured with <name>'s own kubeconfig); never
           inside a git work tree. A file there already keeps its other contexts: only
           <name>'s context, user and cluster entries change. The token is printed only with --token (then no file).
           An admin or <name> may renew; --revoke (admin) invalidates every earlier token.
           --for PERSON (admin) makes a login of that person's own to <name>'s area, for
           several people who work in one: it may do what <name>'s may, it renews only itself,
           and --revoke or --remove touches no one else's. They keep the file as
           ~/.config/aidc/users/<name>.kubeconfig, work with --user <name>, and renew it with
           aidc user creds <name>.
  creds <name> --list | creds <name> --for PERSON --remove
           (admin) Who has a login of their own to <name>'s area; end one person's.
  allow-network <name> [<namespace>] [--remove]
           (admin) Let <name> give their sessions another namespace (aidc create
           --network, aidc network add): a RoleBinding in <namespace> that lets <name>
           and their MCP server list its Services (the session resolves them by name),
           nothing else, never cluster-wide. aidc's own namespaces and the system ones
           are refused. --remove takes it back; with no namespace, lists the granted ones.
  move <name> [--yes] | move <name> --delete-old
           (admin) Move what <name> already has onto their encrypted storage (add --encrypted,
           then their aidc storage setup --cluster). Their sessions and services stop while
           it copies and compares, and start again after. The old volumes are kept,
           unencrypted, until --delete-old. Stopped half way, it loses nothing: run it again.
  remove <name> [--yes]
           (admin) Remove <name> and everything aidc made for them: namespace, disk, kept
           audit trails (their volumes and data too, whatever the class retains),
           credentials and bindings. Refuses while <name> has sessions; asks first (type
           the name) unless --yes.
USAGE
}

case "${1:-}" in
    ""|-h|--help|help) usage; exit 0 ;;
esac
SUB="$1"
shift
SCRIPT="$AIDC_SCRIPTS/k8s/user-${SUB}.sh"
if [ ! -f "$SCRIPT" ]; then
    printf '[aidc] error: unknown user subcommand: %s\n' "$SUB" >&2
    usage >&2
    exit 2
fi
exec bash "$SCRIPT" "$@"

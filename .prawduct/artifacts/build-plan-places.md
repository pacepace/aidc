# Build plan: places (several clusters, and Docker on other machines)

Status: proposed 2027-01-02. The owner agrees the shape before chunk 1.

## What it gives

A **place** is somewhere sessions run: this machine's Docker, a cluster, or another machine's Docker. Each has a name in the config.
`--on <name>` picks one for a command. `aidc list` shows them all. A command that names a session finds it wherever it is.

## The one mechanism

`aidc_on <place> <command>` runs an aidc command in a place. It is the only code that knows what kind a place is:

- **here:** the command, with the Docker backend.
- **a cluster:** the command, with the Kubernetes backend and that cluster's block as `kubernetes`. Every cluster script already reads
  that block through `k8s_load_settings`, and `AIDC_CONFIG_FILE` already swaps the settings when working as another user.
- **another machine:** the same command over ssh, run by the aidc installed there, with its Docker backend. Its folders, logins and
  settings are used. Nothing of Docker is driven from here.

Listing, finding a session, status, versions and `upgrade --all` become a loop over places that merges rows. They replace the
pairs of Docker and cluster code that do it now (`LIST_BOTH`, `STATUS_BOTH`, `parts_backends`, `aidc_session_backend`).

## Rules

- A config with no `places` works as today: this machine, and the cluster in `kubernetes`. `--backend` keeps working.
- A session name in two places is refused with both named, never guessed.
- A place that does not answer is said, and the others are still shown.
- What is kept for a cluster (MCP token, built image record, kept user, users' logins, tunnels) is kept per place.
- No command goes on to a third place: a machine is asked about its own Docker alone.

## Chunks

1. Places in the config, `aidc_on`, `--on`, and today's two places running through it with no change seen.
2. Several clusters: per-place files, login messages and renewal, admin login.
3. Another machine: ssh, a terminal for attach, quoting, versions that differ, no aidc there.
4. List, status, find, versions and upgrade over every place at once; a place that is slow or away.
5. Docs, real trial on two clusters and two machines, cumulative review.

## To settle

- Which folder `aidc create --on <machine>` uses, when run inside a repo here. Proposed: the same folder there, and a refusal that says so
  when it is missing. Nothing is copied.
- A second cluster to try it on.

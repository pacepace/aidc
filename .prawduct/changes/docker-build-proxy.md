---
schema: 1
type: fix
scope: docker-build-proxy
date: 2026-12-24
title: docker build inside a session gets the session's proxy settings
---
**Why:** a session reaches the internet through its proxy alone, and a build step inherits none of the
session's environment, so a plain `docker build` that installs a package failed on both backends.

**What:** `/usr/local/bin/docker` in the session image (`.devcontainer/docker-standin.sh`) runs Docker's own
CLI, and gives the build commands the proxy settings as build arguments, which Docker keeps out of the image,
its history and the cache key. On Docker the proxy goes in by address, since a build step has no DNS for its
name. `proxies` in Docker's config.json was not used: it also reaches every container that runs, and ones that
call each other by name would ask the proxy for each other. `docker compose up --build` and `docker buildx
bake` take no build arguments on the command line; the session's instructions say what to do instead.

**Tried (2026-12-24):** in a real Docker session: apk, apt and pip in `docker build`, `docker buildx build` and
`docker compose build`; without it the apk build failed as reported. No setting in the image, its history or a running container.
`docker run` with the proxy given by name fails there and by address works, so the instructions give the address.
On a cluster only the same build arguments, given by hand, were tried.

## Consumer note
`aidc rebuild` (on a cluster its admin's `aidc k8s build`), then `aidc upgrade` for sessions already made.

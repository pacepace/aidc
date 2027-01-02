#!/usr/bin/env bash
# What of aidc's runs, and on which version: each backend's list is parts_versions (docker/parts.sh,
# k8s/parts.sh), read by `aidc status` and `aidc upgrade --all` through lib/parts-answer.sh. Sourced.

# parts_merge: rows of the same thing (a session's containers) as one: behind when any is, else
# unknown when any is, else current. Parts first, then sessions, each by name.
parts_merge() {
    awk -F'|' '
        function rank(s) { return s == "behind" ? 3 : (s == "current" ? 1 : 2) }
        { k = $1 "|" $2; if (!(k in st) || rank($4) > rank(st[k])) { st[k] = $4; v[k] = $3 } }
        END { for (k in st) print k "|" v[k] "|" st[k] }' | sort
}

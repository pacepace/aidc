"""Kubernetes kubeconfig files: the login in one, and putting a new one in.

A login here is a cluster's address, how it is trusted, and a token. Nothing else of a kubeconfig is
ever taken from somewhere else: one can name a program to run (`exec:`) or files to read, so a file
that came from another machine is read for those values only, and never used as it is.

Knows nothing of who uses it. Standard library only (and yamlfile, for `yq`); Python 3.9.
"""

from __future__ import annotations

import base64
import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import yamlfile

_SERVER = re.compile(r"https?://[A-Za-z0-9.\-\[\]:]+(/[A-Za-z0-9._~/\-]*)?")
_TOKEN = re.compile(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*")
_BASE64 = re.compile(r"[A-Za-z0-9+/=\s]*")
_NAME = re.compile(r"[A-Za-z0-9.\-]*")


class KubeconfigError(Exception):
    """A kubeconfig without what was asked of it, or that must not be used or changed."""


@dataclass(frozen=True)
class Login:
    """One context's cluster and token. `token` is "" for any other kind of login."""

    context: str
    namespace: str
    server: str
    ca_data: str
    tls_server_name: str
    insecure: bool
    token: str


def valid_server(value: object) -> bool:
    """Whether a value is an API server's address, and nothing more."""
    return isinstance(value, str) and len(value) <= 512 and bool(_SERVER.fullmatch(value))


def login(config: dict[str, Any], context: str = "") -> Login:
    """The login of a context, or of the current one.

    :raises KubeconfigError: when the context, its cluster or a proper address is not there
    """
    name = context or _text(config.get("current-context"))
    if not name:
        raise KubeconfigError("it has no current context: name one")
    entry = _entry(config, "contexts", name).get("context")
    if not isinstance(entry, dict):
        raise KubeconfigError(f"it has no context named {name}")
    cluster = _entry(config, "clusters", _text(entry.get("cluster"))).get("cluster")
    if not isinstance(cluster, dict) or not valid_server(cluster.get("server")):
        raise KubeconfigError(f"its context {name} names no cluster with an address")
    user = _entry(config, "users", _text(entry.get("user"))).get("user")
    return Login(
        context=name,
        namespace=_text(entry.get("namespace")),
        server=cluster["server"],
        ca_data=_text(cluster.get("certificate-authority-data")),
        tls_server_name=_text(cluster.get("tls-server-name")),
        insecure=cluster.get("insecure-skip-tls-verify") is True,
        token=_text(user.get("token")) if isinstance(user, dict) else "",
    )


def token_claims(token: str) -> dict[str, Any]:
    """What a token says of itself; {} for one that says nothing. Not proof of anything."""
    parts = token.split(".")
    if len(parts) != 3:
        return {}
    try:
        said = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
    except ValueError:
        return {}
    return said if isinstance(said, dict) else {}


def check_received(new: Login) -> None:
    """Refuses a login from another machine that holds anything but plain values.

    :raises KubeconfigError: saying which is not
    """
    for what, value, pattern in (
        ("token", new.token, _TOKEN),
        ("certificate", new.ca_data, _BASE64),
        ("server name", new.tls_server_name, _NAME),
    ):
        if not pattern.fullmatch(value):
            raise KubeconfigError(f"its {what} is not one")
    if not valid_server(new.server):
        raise KubeconfigError("its address is not one")
    if new.insecure:
        raise KubeconfigError("it does not check the cluster's certificate")


def put(path: Path, new: Login) -> None:
    """Puts a login in a file, under its context's name. Every other entry there stays.

    A context that is there already keeps the address it had, which this machine may reach the
    cluster by when the other does not; only its token changes.

    :raises KubeconfigError: when the file is no kubeconfig, or that context is another cluster's
        (their certificates differ)
    :raises yamlfile.YamlFileError: when it cannot be read or written
    """
    target = path.resolve()  # a file kept elsewhere behind a link stays there
    config = yamlfile.read_mapping(target) if target.exists() else {}
    if config.get("kind", "Config") != "Config":
        raise KubeconfigError(f"{path} is not a kubeconfig")
    cluster_name = user_name = new.context
    cluster: dict[str, Any] = {"server": new.server}
    if new.ca_data:
        cluster["certificate-authority-data"] = new.ca_data
    if new.tls_server_name:
        cluster["tls-server-name"] = new.tls_server_name
    context: dict[str, Any] = {}
    have = _entry(config, "contexts", new.context).get("context")
    if isinstance(have, dict):
        context = dict(have)
        cluster_name = _text(have.get("cluster")) or cluster_name
        user_name = _text(have.get("user")) or user_name
        old = _entry(config, "clusters", cluster_name).get("cluster")
        if isinstance(old, dict) and valid_server(old.get("server")):
            old_ca = _text(old.get("certificate-authority-data"))
            if old_ca and new.ca_data and old_ca.split() != new.ca_data.split():
                raise KubeconfigError(
                    f"{path} names another cluster as {new.context}: nothing was changed"
                )
            cluster = old
    context.update({"cluster": cluster_name, "user": user_name, "namespace": new.namespace})
    config.setdefault("apiVersion", "v1")
    config["kind"] = "Config"
    _upsert(config, "clusters", cluster_name, "cluster", cluster)
    _upsert(config, "users", user_name, "user", {"token": new.token})
    _upsert(config, "contexts", new.context, "context", context)
    config["current-context"] = config.get("current-context") or new.context
    yamlfile.write(target, yamlfile.dump(config))


def _text(value: object) -> str:
    return value if isinstance(value, str) else ""


def _entry(config: dict[str, Any], kind: str, name: str) -> dict[str, Any]:
    entries = config.get(kind)
    for entry in entries if isinstance(entries, list) else []:
        if isinstance(entry, dict) and name and entry.get("name") == name:
            return entry
    return {}


def _upsert(config: dict[str, Any], kind: str, name: str, key: str, value: dict[str, Any]) -> None:
    entries = config.get(kind)
    kept = (
        [e for e in entries if isinstance(e, dict) and e.get("name") != name]
        if isinstance(entries, list)
        else []
    )
    config[kind] = [*kept, {"name": name, key: value}]

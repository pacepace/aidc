# aidc-zfs-keys (aidc/storage): makes, opens and locks users' encrypted ZFS datasets on a cluster's
# storage node (docs/design-14-encrypted-storage.md). It runs privileged, so it carries only what
# zfs-keys.sh uses; zfs itself is the node's own.
#
# Same Ubuntu base as the dev and git images, so the node caches one base.
FROM ubuntu:26.04

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        bash ca-certificates curl jq openssl tini \
    && rm -rf /var/lib/apt/lists/*

COPY zfs-keys.sh /usr/local/bin/aidc-zfs-keys
RUN chown root:root /usr/local/bin/aidc-zfs-keys && chmod 0755 /usr/local/bin/aidc-zfs-keys

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/aidc-zfs-keys"]

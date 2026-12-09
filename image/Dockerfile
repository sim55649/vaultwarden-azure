# Vaultwarden + Litestream in a single container.
#
# Litestream runs as the parent process: it restores the SQLite database from
# Azure Blob Storage at startup (see entrypoint.sh), replicates every change
# continuously, and on shutdown stops Vaultwarden first and then performs a
# final sync. Base images are pinned by digest; Dependabot proposes updates.

FROM docker.io/litestream/litestream:0.5.19-scratch@sha256:13ad722125cd60391a24fc762fca52edcfe5b57330f4f16e94af0ea1f8b071fe AS litestream

FROM docker.io/tailscale/tailscale:v1.106.4@sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c AS tailscale

FROM docker.io/vaultwarden/server:1.37.5@sha256:4fe17f415f90087377d37c755e0ea3cf189dcc6794e49cdd2a9adbb4937d9e1f

# Unprivileged user that runs Litestream and Vaultwarden (entrypoint drops to it).
RUN groupadd --system --gid 10001 vaultwarden \
 && useradd --system --uid 10001 --gid 10001 --no-create-home \
      --home-dir /data --shell /usr/sbin/nologin vaultwarden

COPY --from=litestream /usr/local/bin/litestream /usr/local/bin/litestream
# Optional private access: Vaultwarden published only inside a Tailscale tailnet.
COPY --from=tailscale /usr/local/bin/tailscale /usr/local/bin/tailscaled /usr/local/bin/
COPY litestream.yml /etc/litestream.yml
COPY --chmod=0755 entrypoint.sh backup.sh /usr/local/bin/

# Port 8080 so that Vaultwarden can run without root.
# /data is deliberately ephemeral: the database is persisted by Litestream, the
# attachments by Azure Files, so Vaultwarden's "no persistent volume" check is
# acknowledged here.
ENV ROCKET_PORT=8080 \
    I_REALLY_WANT_VOLATILE_STORAGE=true \
    DATA_FOLDER=/data \
    RSA_KEY_FILENAME=/data/rsa_key \
    ENABLE_DB_WAL=true \
    HOME=/tmp

EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

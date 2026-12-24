# dov: the headless Dover collection runner, for CI pipelines. The release workflow builds the
# static linux-musl binary and the license notices (scripts/notices.txt, staged as notices/) into the
# build context; this wraps them in a minimal image with the CA certificates the TLS client reads from
# the system store.
# Pinned by digest, so a moved tag can't change what is published.
FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
LABEL org.opencontainers.image.source="https://github.com/qoinly/dover" \
      org.opencontainers.image.description="dov, the Dover collection runner for CI" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
RUN apk add --no-cache ca-certificates
COPY dov /usr/local/bin/dov
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY notices/ /usr/share/doc/dov/
RUN chmod +x /usr/local/bin/dov /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

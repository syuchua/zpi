# Multi-arch container image for Zpi (linux/amd64 and linux/arm64)
FROM alpine:3.24@sha256:be2656061b536c1883c4034790e21d0a09c5aaaf51968b89368a3c0371ea2c9a

ARG TARGETARCH
ARG ZPI_VERSION=dev

LABEL org.opencontainers.image.title="Zpi" \
      org.opencontainers.image.description="Native Zig terminal coding agent" \
      org.opencontainers.image.url="https://zpi.yuchu.me" \
      org.opencontainers.image.source="https://github.com/syuchua/zpi" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${ZPI_VERSION}"

RUN apk add --no-cache ca-certificates git ripgrep fd && \
    adduser -D -h /home/zpi zpi && \
    mkdir -p /workspace && chown zpi:zpi /workspace

COPY dist/zpi-linux-${TARGETARCH}-musl.tar.gz /tmp/zpi.tar.gz
RUN tar -xzf /tmp/zpi.tar.gz --strip-components=1 -C /usr/local && \
    rm -f /tmp/zpi.tar.gz && \
    /usr/local/bin/zpi --version

USER zpi
WORKDIR /workspace

ENTRYPOINT ["zpi"]

# Kothar Agent Docker Image
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
ARG COSIGN_VERSION=v3.1.6
# Update these release asset digests together with COSIGN_VERSION.
ARG COSIGN_SHA256_AMD64=318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6
ARG COSIGN_SHA256_ARM64=bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334
ARG TARGETARCH

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get upgrade -y --no-install-recommends && \
    apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    jq \
    unzip && \
    rm -rf /var/lib/apt/lists/*

RUN case "$TARGETARCH" in \
      amd64) checksum="$COSIGN_SHA256_AMD64" ;; \
      arm64) checksum="$COSIGN_SHA256_ARM64" ;; \
      *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    curl -fsSL --retry 5 "https://github.com/sigstore/cosign/releases/download/${COSIGN_VERSION}/cosign-linux-${TARGETARCH}" -o /usr/local/bin/cosign && \
    echo "${checksum}  /usr/local/bin/cosign" | sha256sum -c - && \
    chmod +x /usr/local/bin/cosign

RUN useradd -m kothar
RUN mkdir -p /opt/runtimes && chown kothar /opt/runtimes
RUN mkdir -p /opt/agents && chown kothar /opt/agents
COPY --chown=kothar entrypoint.sh /bin/entrypoint
RUN chmod +x /bin/entrypoint

ARG KOTHAR_AGENT_DOCKER_IMAGE_VERSION=dev
ARG OCI_IMAGE_DESCRIPTION="Kothar Agent image that can be used to execute scripts in the Workshop app - https://kotharcomputing.com."
LABEL org.opencontainers.image.description="${OCI_IMAGE_DESCRIPTION}"
LABEL org.opencontainers.image.version="${KOTHAR_AGENT_DOCKER_IMAGE_VERSION}"
LABEL org.opencontainers.image.source="https://github.com/KotharComputing/agent"

USER kothar
ENV KOTHAR_AGENT_DOCKER_IMAGE_VERSION=${KOTHAR_AGENT_DOCKER_IMAGE_VERSION}
ENV SIGSTORE_TRUSTED_ROOT=/home/kothar/.sigstore/trusted_root.json

# Seed Sigstore trust material; rebuild regularly to pick up trust rotations.
RUN cosign initialize && \
    cp /home/kothar/.sigstore/root/tuf-repo-cdn.sigstore.dev/targets/trusted_root.json "$SIGSTORE_TRUSTED_ROOT"

ENTRYPOINT ["/bin/entrypoint"]

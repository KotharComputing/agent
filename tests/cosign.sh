#!/usr/bin/env bash
set -euo pipefail

image="${1:-kothar-agent:test}"
arch="${2:-amd64}"
version=$(sed -n 's/^ARG COSIGN_VERSION=//p' Dockerfile)
fixture_dir=$(mktemp -d)
trap 'rm -rf "$fixture_dir"' EXIT
chmod 755 "$fixture_dir"
curl -fsSL --retry 5 \
  "https://github.com/sigstore/cosign/releases/download/${version}/cosign-linux-${arch}.sigstore.json" \
  -o "$fixture_dir/cosign.bundle"

# The public release provides a real keyless signature without Kothar credentials.
# Verification runs with networking disabled, using the image's explicit trusted-root snapshot.
docker run --rm -i --platform "linux/${arch}" --network none \
  --mount "type=bind,src=${fixture_dir},dst=/fixtures,readonly" \
  --entrypoint bash "$image" -s <<'TEST'
set -euo pipefail
cosign verify-blob /usr/local/bin/cosign \
  --bundle /fixtures/cosign.bundle \
  --trusted-root "$SIGSTORE_TRUSTED_ROOT" \
  --certificate-identity keyless@projectsigstore.iam.gserviceaccount.com \
  --certificate-oidc-issuer https://accounts.google.com

cp /usr/local/bin/cosign /tmp/tampered
printf 'tampered' >> /tmp/tampered
if cosign verify-blob /tmp/tampered \
  --bundle /fixtures/cosign.bundle \
  --trusted-root "$SIGSTORE_TRUSTED_ROOT" \
  --certificate-identity keyless@projectsigstore.iam.gserviceaccount.com \
  --certificate-oidc-issuer https://accounts.google.com; then
  echo 'ERROR: accepted a tampered binary' >&2
  exit 1
fi

if cosign verify-blob /usr/local/bin/cosign \
  --bundle /fixtures/cosign.bundle \
  --trusted-root "$SIGSTORE_TRUSTED_ROOT" \
  --certificate-identity wrong-signer@example.invalid \
  --certificate-oidc-issuer https://accounts.google.com; then
  echo 'ERROR: accepted the wrong signer' >&2
  exit 1
fi

if cosign verify-blob /usr/local/bin/cosign \
  --bundle /fixtures/cosign.bundle \
  --trusted-root "$SIGSTORE_TRUSTED_ROOT" \
  --certificate-identity keyless@projectsigstore.iam.gserviceaccount.com \
  --certificate-oidc-issuer https://gitlab.com; then
  echo 'ERROR: accepted the wrong issuer' >&2
  exit 1
fi

if cosign verify-blob /usr/local/bin/cosign \
  --bundle /fixtures/cosign.bundle \
  --trusted-root "$SIGSTORE_TRUSTED_ROOT" \
  --certificate-identity-regexp '^https://gitlab.com/kothardev/.+' \
  --certificate-oidc-issuer https://gitlab.com; then
  echo 'ERROR: Kothar policy accepted a foreign release' >&2
  exit 1
fi
echo 'Real Cosign verification checks passed.'
TEST

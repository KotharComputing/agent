#!/usr/bin/env bash
set -euo pipefail

image=${1:-kothar-agent:test}
arch=${2:-amd64}
expected_image_version=${3:-dev}
fixtures=$(mktemp -d)
trap 'rm -rf "$fixtures"' EXIT

# Build real ZIP fixtures on the host. The production image only needs unzip.
(
  cd "$fixtures"
  mkdir release
  cat > release/agent <<'AGENT'
#!/bin/bash
echo 'updated agent'
printf 'arg: %s\n' "$@"
AGENT
  zip -qj unsigned.zip release/agent
  echo '{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","testSignature":"valid"}' > release/agent.bundle
  zip -qj signed.zip release/agent release/agent.bundle
  zip -qr nested.zip release
  echo legacy > release/agent.bundle
  zip -qj legacy.zip release/agent release/agent.bundle
  echo '{}' > release/agent.bundle
  zip -qj invalid.zip release/agent release/agent.bundle
  echo broken > corrupt.zip
)
chmod 755 "$fixtures"
chmod 644 "$fixtures"/*.zip

docker run --rm -i --platform "linux/$arch" --network none \
  --env "EXPECTED_IMAGE_VERSION=$expected_image_version" \
  --mount "type=bind,src=$fixtures,dst=/fixtures,readonly" \
  --entrypoint bash "$image" -s <<'TEST'
set -euo pipefail
cd /tmp
mkdir mocks
export PATH="/tmp/mocks:$PATH"
cat > mocks/curl <<'MOCK'
#!/bin/bash
printf '%s\n' "$@" > /tmp/curl-args
cp "/fixtures/${archive}.zip" "${@: -1}"
MOCK
cat > mocks/cosign <<'MOCK'
#!/bin/bash
set -euo pipefail
[[ "$1" == verify-blob && "$3" == --bundle ]]
[[ "$5" == --certificate-identity-regexp && "$6" == '^https://gitlab.com/kothardev/.+' ]]
[[ "$7" == --certificate-oidc-issuer=https://gitlab.com ]]
if [[ $(cat "$4") == legacy ]]; then
  [[ $# == 7 ]]
else
  jq -e '.testSignature == "valid"' "$4" >/dev/null
  [[ "$8" == --trusted-root && "$9" == "$SIGSTORE_TRUSTED_ROOT" && -s "$9" ]]
fi
touch /tmp/verified
MOCK
chmod +x mocks/*
current=/opt/agents/current
export archive
trap 'echo "Test failed on line $LINENO" >&2; cat /tmp/run.log >&2' ERR

reset_case() {
  echo "Testing $1"
  rm -rf -- /opt/agents/current* /tmp/curl-args /tmp/verified
  archive=signed
}

run_agent() {
  local expected=$1 status=0
  shift
  timeout 30 /bin/entrypoint "$@" > /tmp/run.log 2>&1 || status=$?
  [[ $status == "$expected" ]]
}

stage_old_agent() {
  mkdir -p "$current"
  printf '#!/bin/bash\necho "old agent"\nexit 75\n' > "$current/agent"
  chmod +x "$current/agent"
}

for layout in signed nested legacy; do
  reset_case "$layout download and argument forwarding"
  archive=$layout
  run_agent 0 --token=test-token --kothar-api-url=https://example.invalid/ --name 'two words'
  grep -Fxq 'arg: two words' run.log
  grep -Fxq "https://example.invalid/v1/agents/\$dl?arch=$(uname -m)&imageVersion=$EXPECTED_IMAGE_VERSION" curl-args
  [[ -x "$current/agent" && -f verified ]]
done

for fixture in unsigned invalid corrupt; do
  reset_case "$fixture download"
  archive=$fixture
  run_agent 1 --token test-token
  [[ ! -e "$current" ]]
done

for value in true 1 YES; do
  reset_case "explicit verification bypass ($value)"
  archive=unsigned
  DISABLE_AGENT_SIGNATURE_VERIFICATION=$value run_agent 0 --token test-token
  grep -Fq 'WARNING: agent signature verification is disabled' run.log
  [[ ! -e verified ]]
done

for layout in directory zip; do
  reset_case "$layout update"
  stage_old_agent
  if [[ $layout == directory ]]; then
    unzip -q /fixtures/signed.zip -d "$current.tmp"
  else
    cp /fixtures/signed.zip "$current.tmp.zip"
  fi
  run_agent 0 --token test-token
  grep -Fxq 'old agent' run.log
  grep -Fxq 'updated agent' run.log
  [[ -f verified && -x "$current.previous/agent" && ! -e curl-args ]]
  [[ ! -e "$current.tmp" && ! -e "$current.tmp.zip" ]]
done

reset_case 'successive directory updates with read-only assets'
stage_old_agent
mkdir "$current/assets"
echo original > "$current/assets/version"
chmod 0555 "$current/assets"
previous=original
for version in first second; do
  unzip -q /fixtures/signed.zip -d "$current.tmp"
  mkdir "$current.tmp/assets"
  echo "$version" > "$current.tmp/assets/version"
  chmod 0555 "$current.tmp/assets"
  cat >> "$current.tmp/agent" <<'AGENT'
cat /opt/agents/current/assets/version
if [[ -d /opt/agents/current.tmp ]]; then exit 75; fi
AGENT
  run_agent 0 --token test-token
  grep -Fxq "$version" run.log
  grep -Fxq "$previous" "$current.previous/assets/version"
  [[ ! -e "$current.tmp" && ! -e curl-args ]]
  previous=$version
done
chmod u+w "$current/assets" "$current.previous/assets"

reset_case 'unsigned directory triggers fresh download'
stage_old_agent
mkdir "$current.tmp"
printf '#!/bin/bash\nexit 42\n' > "$current.tmp/agent"
run_agent 0 --token test-token
grep -Fq "missing expected regular 'agent.bundle'" run.log
[[ -s curl-args && -f verified ]]

reset_case 'symlink binary is rejected'
stage_old_agent
mkdir "$current.tmp"
ln -s "$current/agent" "$current.tmp/agent"
archive=unavailable
run_agent 1 --token test-token
grep -Fq "missing expected regular 'agent'" run.log

reset_case 'failed activation restores previous agent'
stage_old_agent
cp "$current/agent" original
unzip -q /fixtures/signed.zip -d "$current.tmp"
cat > mocks/mv <<'MOCK'
#!/bin/bash
if [[ "$3" == /opt/agents/current.staging.* ]]; then exit 1; fi
exec /bin/mv "$@"
MOCK
chmod +x mocks/mv
archive=unavailable
run_agent 1 --token test-token
grep -Fq 'Failed to activate agent update' run.log
cmp original "$current/agent"
rm mocks/mv

for installed in "$current" "$current.previous"; do
  reset_case "interrupted update with agent in $installed"
  orphan=$(mktemp -d "$current.staging.XXXXXX")
  unzip -q /fixtures/signed.zip -d "$orphan/assets"
  chmod 0555 "$orphan/assets" "$orphan"
  unzip -q /fixtures/signed.zip -d "$installed"
  chmod +x "$installed/agent"
  run_agent 0 --token test-token
  [[ -x "$current/agent" && ! -e "$current.previous" && ! -e curl-args && ! -e "$orphan" ]]
done

reset_case 'cleanup failure allows the installed agent to run'
unzip -q /fixtures/signed.zip -d "$current"
chmod +x "$current/agent"
orphan=$(mktemp -d "$current.staging.XXXXXX")
chmod u-w /opt/agents
run_agent 0 --token test-token
chmod u+w /opt/agents
grep -Fq "WARNING: could not remove staging directory $orphan" run.log
grep -Fxq 'updated agent' run.log
[[ -d "$orphan" && ! -e curl-args ]]

reset_case 'token required'
run_agent 1
grep -Fq 'Missing required --token' run.log
TEST

# Exercise the same metadata script called by the release workflow.
while read -r event prerelease push latest; do
  metadata=$(EVENT_NAME="$event" RELEASE_ACTION=published RELEASE_TAG_NAME=v1.2.3 \
    RELEASE_PRERELEASE="$prerelease" GITHUB_SHA=abcdef123456 GITHUB_OUTPUT=/dev/stdout \
    bash .github/scripts/build-metadata.sh)
  grep -Fxq "push=$push" <<< "$metadata"
  grep -Fxq "latest=$latest" <<< "$metadata"
done <<'EVENTS'
release false true true
release true true false
push false false false
pull_request false false false
workflow_dispatch false false false
EVENTS
echo "Entrypoint and release metadata checks passed ($arch)."

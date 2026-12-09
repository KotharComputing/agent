#!/usr/bin/env bash
set -euo pipefail
DEFAULT_API_BASE="https://api.kotharcomputing.com"
AGENT_DIR=/opt/agents/current
BIN="${AGENT_DIR}/agent"

API_BASE="$DEFAULT_API_BASE"
TOKEN=""
orig_args=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --kothar-api-url)
      if [[ $# -lt 2 ]]; then
        echo "Missing value for --kothar-api-url" >&2
        exit 1
      fi
      API_BASE="$2"
      shift 2
      ;;
    --kothar-api-url=*)
      API_BASE="${1#--kothar-api-url=}"
      shift
      ;;
    --token)
      if [[ $# -lt 2 ]]; then
        echo "Missing value for --token" >&2
        exit 1
      fi
      TOKEN="$2"
      shift 2
      ;;
    --token=*)
      TOKEN="${1#--token=}"
      shift
      ;;
    *)
      shift
      ;;
  esac
done
API_BASE="${API_BASE%/}"
if [[ -z "$TOKEN" ]]; then
  echo "Missing required --token argument" >&2
  exit 1
fi
set -- "${orig_args[@]}"

arch=$(uname -m)

DL_URL="${API_BASE}/v1/agents/\$dl?arch=${arch}&imageVersion=${KOTHAR_AGENT_DOCKER_IMAGE_VERSION}"

remove_agent_tree() {
  local tree="$1"
  if [[ -d "$tree" && ! -L "$tree" ]]; then
    # Updates can contain read-only directories. Change only directories we own.
    find "$tree" -type d -uid "$EUID" ! -perm -0700 -exec chmod u+rwx -- {} \; || true
  fi
  rm -rf -- "$tree"
}

install_agent_tree() {
  local extracted_root="$1"
  local staging_dir="$extracted_root"
  local top_entries=()
  mapfile -d '' -t top_entries < <(find "$extracted_root" -mindepth 1 -maxdepth 1 -print0)
  if [[ ${#top_entries[@]} -eq 1 && -d "${top_entries[0]}" && ! -L "${top_entries[0]}" ]]; then
    staging_dir="${top_entries[0]}"
  fi

  if [[ ! -f "${staging_dir}/agent" || -L "${staging_dir}/agent" ]]; then
    echo "Agent update missing expected regular 'agent' binary" >&2
    return 1
  fi

  # Copy onto the installation filesystem before verifying and renaming.
  local next_dir
  mkdir -p "$(dirname "$AGENT_DIR")" || return 1
  next_dir=$(mktemp -d "${AGENT_DIR}.staging.XXXXXX") || return 1
  if ! cp -a -- "${staging_dir}/." "$next_dir/" || ! chmod +x "${next_dir}/agent"; then
    remove_agent_tree "$next_dir"
    return 1
  fi

  local disable_sig="${DISABLE_AGENT_SIGNATURE_VERIFICATION:-}"
  case "${disable_sig,,}" in
    true|1|yes)
      echo "WARNING: agent signature verification is disabled." >&2
      ;;
    *)
      if [[ ! -f "${next_dir}/agent.bundle" || -L "${next_dir}/agent.bundle" ]]; then
        echo "Agent update missing expected regular 'agent.bundle' signature bundle" >&2
        remove_agent_tree "$next_dir"
        return 1
      fi
      # Explicit trust material avoids TUF network refreshes for standardized bundles.
      # Legacy bundles still use Cosign's compatible verification path.
      local trust_args=()
      if jq -e '.mediaType | strings | startswith("application/vnd.dev.sigstore.bundle")' "${next_dir}/agent.bundle" >/dev/null 2>&1; then
        trust_args=(--trusted-root "$SIGSTORE_TRUSTED_ROOT")
      fi
      if ! cosign verify-blob "${next_dir}/agent" \
        --bundle "${next_dir}/agent.bundle" \
        --certificate-identity-regexp '^https://gitlab.com/kothardev/.+' \
        --certificate-oidc-issuer=https://gitlab.com "${trust_args[@]}" >/dev/null; then
        echo "Agent signature verification failed; keeping the current agent." >&2
        remove_agent_tree "$next_dir"
        return 1
      fi
      ;;
  esac

  local previous_dir="${AGENT_DIR}.previous"
  if [[ -e "$AGENT_DIR" ]]; then
    if ! remove_agent_tree "$previous_dir" || ! mv -T -- "$AGENT_DIR" "$previous_dir"; then
      remove_agent_tree "$next_dir"
      return 1
    fi
  fi
  if ! mv -T -- "$next_dir" "$AGENT_DIR"; then
    echo "Failed to activate agent update; restoring previous installation." >&2
    if [[ -d "$previous_dir" ]] && ! mv -T -- "$previous_dir" "$AGENT_DIR"; then
      echo "Could not restore previous agent; it remains at ${previous_dir}." >&2
    fi
    remove_agent_tree "$next_dir"
    return 1
  fi
  return 0
}

download_bin() {
  local archive_tmp
  archive_tmp=$(mktemp)
  local extract_dir
  extract_dir=$(mktemp -d)
  echo "Downloading agent..."
  if ! curl -fsSL \
    --retry 5 \
    --retry-delay 2 \
    --retry-max-time 60 \
    -H "Authorization: Bearer ${TOKEN}" \
    "$DL_URL" \
    -o "$archive_tmp"; then
    rm -f "$archive_tmp"
    remove_agent_tree "$extract_dir"
    exit 1
  fi

  if ! unzip -q "$archive_tmp" -d "$extract_dir"; then
    rm -f "$archive_tmp"
    remove_agent_tree "$extract_dir"
    exit 1
  fi

  rm -f "$archive_tmp"
  if ! install_agent_tree "$extract_dir"; then
    remove_agent_tree "$extract_dir"
    exit 1
  fi
  remove_agent_tree "$extract_dir"
  echo "Installed agent."
}

# Recover if the container stopped between moving the old tree and activating the new one.
if [[ ! -e "$AGENT_DIR" && -d "${AGENT_DIR}.previous" ]]; then
  mv -T -- "${AGENT_DIR}.previous" "$AGENT_DIR"
fi
for orphan in "${AGENT_DIR}.staging."??????; do
  [[ -d "$orphan" && ! -L "$orphan" ]] || continue
  if ! remove_agent_tree "$orphan"; then
    echo "WARNING: could not remove staging directory $orphan; continuing startup." >&2
  fi
done

# Seed once if missing
if [[ ! -x "$BIN" ]]; then
  download_bin
fi

# Forward TERM/INT to the child so Docker/K8s signals work properly
child_pid=""
forward_signal() {
  local sig="$1"
  if [[ -n "$child_pid" ]]; then
    kill "-$sig" "$child_pid" 2>/dev/null || true
    local exit_status=0
    if wait "$child_pid"; then
      exit_status=0
    else
      exit_status=$?
    fi
    exit "$exit_status"
  fi
  exit 0
}
trap 'forward_signal TERM' TERM
trap 'forward_signal INT' INT

while true; do
  # Run the agent with the *original* args unchanged
  "$BIN" "$@" &
  child_pid=$!
  if wait "$child_pid"; then
    rc=0
  else
    rc=$?
  fi

  if [[ $rc -eq 75 ]]; then
    agent_tmp_dir="${AGENT_DIR}.tmp"
    agent_tmp_archive="${agent_tmp_dir}.zip"

    if [[ -d "$agent_tmp_dir" ]]; then
      echo "Applying agent update…"
      if install_agent_tree "$agent_tmp_dir"; then
        remove_agent_tree "$agent_tmp_dir"
        continue
      else
        echo "Failed to install agent update from ${agent_tmp_dir}; removing and retrying download." >&2
        remove_agent_tree "$agent_tmp_dir"
      fi
    elif [[ -f "$agent_tmp_archive" ]]; then
      echo "Applying agent update from archive…"
      tmp_extract_dir=$(mktemp -d)
      if unzip -q "$agent_tmp_archive" -d "$tmp_extract_dir" && install_agent_tree "$tmp_extract_dir"; then
        rm -f "$agent_tmp_archive"
        remove_agent_tree "$tmp_extract_dir"
        continue
      else
        echo "Failed to install agent update from ${agent_tmp_archive}; removing and retrying download." >&2
      fi
      rm -f "$agent_tmp_archive"
      remove_agent_tree "$tmp_extract_dir"
    fi

    echo "Update requested (rc=75) but no usable agent bundle found; attempting fresh download."
    download_bin
    continue
  fi

  # Any other exit code stops the container
  exit "$rc"
done

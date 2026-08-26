#!/bin/bash
# Helpers shared by the runreal-checkout hooks.
# Kept bash 3.2 compatible so the hooks can be exercised on macOS as well as the
# Git for Windows bash the build agents run.

PLUGIN_PREFIX="RUNREAL_CHECKOUT"

# Reads a single plugin config value, falling back to the supplied default.
plugin_read_config() {
  local var="BUILDKITE_PLUGIN_${PLUGIN_PREFIX}_${1}"
  local default="${2:-}"
  echo "${!var:-$default}"
}

# Reads a plugin config value that may be either a scalar or a list, emitting
# one entry per line. Buildkite flattens lists into VAR_0, VAR_1, ...
plugin_read_list() {
  local prefix="BUILDKITE_PLUGIN_${PLUGIN_PREFIX}_${1}"
  local indexed="${prefix}_0"

  if [[ -n "${!indexed:-}" ]]; then
    local i=0
    local key="${prefix}_${i}"
    while [[ -n "${!key:-}" ]]; do
      printf '%s\n' "${!key}"
      i=$((i + 1))
      key="${prefix}_${i}"
    done
  elif [[ -n "${!prefix:-}" ]]; then
    printf '%s\n' "${!prefix}"
  fi
}

die() {
  echo "🚨 runreal-checkout: $*" >&2
  exit 1
}

log() {
  echo "$*"
}

# Resolve a path to an absolute, symlink-free form. The directory must exist.
abs_path() {
  (cd "$1" >/dev/null 2>&1 && pwd) || return 1
}

# True when $1 is $2 or lives underneath it.
path_is_within() {
  local candidate="${1%/}/"
  local parent="${2%/}/"
  case "$candidate" in
    "$parent"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Strips any embedded credentials so URLs are safe to print.
redact_url() {
  printf '%s\n' "$1" | sed -E 's#(https?://)[^/@]*@#\1#'
}

buildkite_available() {
  [[ -n "${BUILDKITE_AGENT_ACCESS_TOKEN:-}" ]] && command -v buildkite-agent >/dev/null 2>&1
}

metadata_get() {
  buildkite_available || return 1
  buildkite-agent meta-data get "$1" 2>/dev/null
}

metadata_exists() {
  buildkite_available || return 1
  buildkite-agent meta-data exists "$1" >/dev/null 2>&1
}

metadata_set() {
  buildkite_available || return 1
  buildkite-agent meta-data set "$1" "$2" >/dev/null 2>&1
}

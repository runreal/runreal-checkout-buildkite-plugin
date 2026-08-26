#!/bin/bash
# Integration tests for the post-checkout hook.
#
# These reproduce the layout the game agents actually run: a long lived checkout
# directory that holds a Perforce workspace under p4/ plus the pipeline files at
# its root, with Buildkite's own git checkout replaced by another plugin.
set -uo pipefail

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="${PLUGIN_DIR}/hooks/post-checkout"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/runreal-checkout-tests.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

passed=0
failed=0

ok() { echo "  ✓ $*"; passed=$((passed + 1)); }
no() { echo "  ✗ $*"; failed=$((failed + 1)); }

check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "${desc}"; else no "${desc}"; fi
}

check_file_contains() {
  local desc="$1" file="$2" want="$3"
  if [[ -f "${file}" ]] && grep -qF "${want}" "${file}"; then ok "${desc}"; else no "${desc}"; fi
}

# Build an upstream repo standing in for a pipeline files repository.
make_upstream() {
  local dir="$1"
  mkdir -p "${dir}"
  git init -q "${dir}"
  git -C "${dir}" config user.email t@example.com
  git -C "${dir}" config user.name test
  git -C "${dir}" symbolic-ref HEAD refs/heads/main
  mkdir -p "${dir}/.runreal/scripts" "${dir}/triggers"
  echo "v1" > "${dir}/.runreal/scripts/build-artifact.ts"
  echo "stale" > "${dir}/.runreal/scripts/legacy.ts"
  echo '{"workflows":[]}' > "${dir}/runreal.config.json"
  echo '{"imports":{}}' > "${dir}/deno.jsonc"
  echo "trigger" > "${dir}/triggers/bk-trigger-1.ts"
  git -C "${dir}" add -A
  git -C "${dir}" commit -qm "initial"
}

# A checkout directory that already holds a populated Perforce workspace.
make_workspace() {
  local dir="$1"
  mkdir -p "${dir}/p4/ExampleProject/Content" "${dir}/p4/Engine"
  echo "huge depot asset" > "${dir}/p4/ExampleProject/Content/Map.uasset"
  echo "engine" > "${dir}/p4/Engine/Build.version"
  echo "p4 client config" > "${dir}/p4/p4config"
  mkdir -p "${dir}/Saved"
  echo "build output" > "${dir}/Saved/output.log"
}

run_hook() {
  env -i \
    PATH="${PATH}" HOME="${HOME}" TMPDIR="${TMPDIR:-/tmp}" \
    BUILDKITE_BUILD_CHECKOUT_PATH="$1" \
    BUILDKITE_PLUGIN_RUNREAL_CHECKOUT_REPOSITORY="$2" \
    BUILDKITE_PLUGIN_RUNREAL_CHECKOUT_CACHE_DIR="$3" \
    BUILDKITE_PLUGIN_PERFORCE_SUBDIR_ROOT="${P4_SUBDIR_OVERRIDE:-p4}" \
    ${REF_OVERRIDE:+BUILDKITE_PLUGIN_RUNREAL_CHECKOUT_REF="${REF_OVERRIDE}"} \
    ${PATHS_OVERRIDE:+BUILDKITE_PLUGIN_RUNREAL_CHECKOUT_PATHS_0="${PATHS_OVERRIDE}"} \
    bash "${HOOK}"
}

# ---------------------------------------------------------------------------
echo "case: first sync into a live Perforce workspace"
UP="${TMP_ROOT}/upstream"; WS="${TMP_ROOT}/ws1"; CACHE="${TMP_ROOT}/cache1"
make_upstream "${UP}"; make_workspace "${WS}"
REF_OVERRIDE=""; PATHS_OVERRIDE=""
run_hook "${WS}" "${UP}" "${CACHE}" >/dev/null 2>&1
check_file_contains "pipeline files land at the workspace root" "${WS}/.runreal/scripts/build-artifact.ts" "v1"
check_file_contains "runreal.config.json lands at the workspace root" "${WS}/runreal.config.json" "workflows"
check "no .git is left at the workspace root" test ! -e "${WS}/.git"
check_file_contains "perforce depot files survive" "${WS}/p4/ExampleProject/Content/Map.uasset" "huge depot asset"
check "perforce p4config survives" test -f "${WS}/p4/p4config"
check_file_contains "untracked build output survives" "${WS}/Saved/output.log" "build output"

# ---------------------------------------------------------------------------
echo "case: second sync picks up adds, edits and deletions"
echo "v2" > "${UP}/.runreal/scripts/build-artifact.ts"
rm "${UP}/.runreal/scripts/legacy.ts"
echo "new" > "${UP}/.runreal/scripts/added.ts"
git -C "${UP}" add -A && git -C "${UP}" commit -qm "second"
run_hook "${WS}" "${UP}" "${CACHE}" >/dev/null 2>&1
check_file_contains "edited file is updated" "${WS}/.runreal/scripts/build-artifact.ts" "v2"
check "file deleted upstream is removed" test ! -e "${WS}/.runreal/scripts/legacy.ts"
check "file added upstream appears" test -f "${WS}/.runreal/scripts/added.ts"
check "perforce depot files still survive" test -f "${WS}/p4/ExampleProject/Content/Map.uasset"
check "untracked build output still survives" test -f "${WS}/Saved/output.log"

# ---------------------------------------------------------------------------
echo "case: local edits to pipeline files are reset"
echo "tampered" > "${WS}/.runreal/scripts/build-artifact.ts"
run_hook "${WS}" "${UP}" "${CACHE}" >/dev/null 2>&1
check_file_contains "tampered file is restored" "${WS}/.runreal/scripts/build-artifact.ts" "v2"

# ---------------------------------------------------------------------------
echo "case: pinning to an explicit commit sha"
FIRST_SHA="$(git -C "${UP}" rev-parse HEAD~1)"
REF_OVERRIDE="${FIRST_SHA}"
run_hook "${WS}" "${UP}" "${CACHE}" >/dev/null 2>&1
check_file_contains "workspace rolls back to the pinned commit" "${WS}/.runreal/scripts/build-artifact.ts" "v1"
check "file from the newer commit is gone" test ! -e "${WS}/.runreal/scripts/added.ts"
check "perforce depot files survive a rollback" test -f "${WS}/p4/ExampleProject/Content/Map.uasset"
REF_OVERRIDE=""

# ---------------------------------------------------------------------------
echo "case: sparse paths limit what is materialised"
WS2="${TMP_ROOT}/ws2"; CACHE2="${TMP_ROOT}/cache2"
make_workspace "${WS2}"
PATHS_OVERRIDE=".runreal"
run_hook "${WS2}" "${UP}" "${CACHE2}" >/dev/null 2>&1
check "sparse path is materialised" test -f "${WS2}/.runreal/scripts/build-artifact.ts"
check "path outside the sparse set is not" test ! -e "${WS2}/triggers/bk-trigger-1.ts"
check "perforce workspace untouched under sparse checkout" test -f "${WS2}/p4/ExampleProject/Content/Map.uasset"
PATHS_OVERRIDE=""

# ---------------------------------------------------------------------------
echo "case: refuses a repo that tracks the perforce client root"
BAD="${TMP_ROOT}/bad"; WS3="${TMP_ROOT}/ws3"; CACHE3="${TMP_ROOT}/cache3"
make_upstream "${BAD}"
mkdir -p "${BAD}/p4"
echo "collision" > "${BAD}/p4/Engine.txt"
git -C "${BAD}" add -A && git -C "${BAD}" commit -qm "tracks p4"
make_workspace "${WS3}"
if run_hook "${WS3}" "${BAD}" "${CACHE3}" >/dev/null 2>&1; then
  no "hook refuses a repo tracking the perforce client root"
else
  ok "hook refuses a repo tracking the perforce client root"
fi
check_file_contains "perforce workspace untouched after refusal" "${WS3}/p4/ExampleProject/Content/Map.uasset" "huge depot asset"

# ---------------------------------------------------------------------------
echo "case: refuses a cache dir inside the workspace"
WS4="${TMP_ROOT}/ws4"
make_workspace "${WS4}"
if run_hook "${WS4}" "${UP}" "${WS4}/cache" >/dev/null 2>&1; then
  no "hook refuses a cache dir inside the workspace"
else
  ok "hook refuses a cache dir inside the workspace"
fi

# ---------------------------------------------------------------------------
echo "case: refuses an unresolvable ref"
WS5="${TMP_ROOT}/ws5"; CACHE5="${TMP_ROOT}/cache5"
make_workspace "${WS5}"
REF_OVERRIDE="no-such-branch"
if run_hook "${WS5}" "${UP}" "${CACHE5}" >/dev/null 2>&1; then
  no "hook refuses an unresolvable ref"
else
  ok "hook refuses an unresolvable ref"
fi
check "workspace is untouched when the ref cannot be resolved" test ! -e "${WS5}/.runreal"
REF_OVERRIDE=""

# ---------------------------------------------------------------------------
echo "case: adopts pipeline files already sitting in the workspace"
# This is the real first-run condition on the build agents: .runreal and
# runreal.config.json are already there, untracked by any git repo.
WS6="${TMP_ROOT}/ws6"; CACHE6="${TMP_ROOT}/cache6"
make_workspace "${WS6}"
mkdir -p "${WS6}/.runreal/scripts"
echo "ancient" > "${WS6}/.runreal/scripts/build-artifact.ts"
echo "orphan" > "${WS6}/.runreal/scripts/orphan.ts"
echo "old config" > "${WS6}/runreal.config.json"
run_hook "${WS6}" "${UP}" "${CACHE6}" >/dev/null 2>&1
check_file_contains "pre-existing untracked file is overwritten" "${WS6}/.runreal/scripts/build-artifact.ts" "v2"
check_file_contains "pre-existing config is overwritten" "${WS6}/runreal.config.json" "workflows"
check "untracked file absent upstream is left alone" test -f "${WS6}/.runreal/scripts/orphan.ts"
check "perforce workspace untouched on adoption" test -f "${WS6}/p4/ExampleProject/Content/Map.uasset"

# ---------------------------------------------------------------------------
echo "case: tolerates a pre-existing .git at the workspace root"
WS7="${TMP_ROOT}/ws7"; CACHE7="${TMP_ROOT}/cache7"
make_workspace "${WS7}"
git init -q "${WS7}"
if run_hook "${WS7}" "${UP}" "${CACHE7}" >/dev/null 2>&1; then
  ok "hook succeeds despite a stray .git at the root"
else
  no "hook succeeds despite a stray .git at the root"
fi
check "pipeline files still land" test -f "${WS7}/.runreal/scripts/build-artifact.ts"
check "stray .git is left in place, not silently deleted" test -d "${WS7}/.git"
check "perforce workspace untouched" test -f "${WS7}/p4/ExampleProject/Content/Map.uasset"

echo
echo "passed: ${passed}  failed: ${failed}"
[[ "${failed}" -eq 0 ]]

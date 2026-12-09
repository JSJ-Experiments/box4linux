#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local haystack="${1:?missing haystack}"
  local needle="${2:?missing needle}"
  local context="${3:-}"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    fail "missing '${needle}' (${context})"
  fi
}

export BOX_LIB_DIR="${ROOT_DIR}/lib"
export BOX_UNSAFE_SKIP_ROOT_CHECK=1
export BOX_RUN_DIR="${TMP_DIR}/run"
export BOX_VAR_DIR="${TMP_DIR}/var"
export BOX_LOG_DIR="${TMP_DIR}/log"
mkdir -p "${BOX_RUN_DIR}/rendered/mihomo" "${BOX_VAR_DIR}" "${BOX_LOG_DIR}"

source "${ROOT_DIR}/lib/common.sh"
source "${ROOT_DIR}/lib/config.sh"
source "${ROOT_DIR}/lib/supervisor/supervisor.sh"

COMMAND_LOG="${TMP_DIR}/commands.log"
printf '4242\n' >"${BOX_RUN_DIR}/box.pid"

load_config() {
  BOX_CORE="mihomo"
  BOX_CORE_WORKDIR="${BOX_VAR_DIR}"
  BOX_CONFIG_FILE="${TMP_DIR}/box.toml"
  BOX_NETWORK_MODE="mixed"
  BOX_DNS_HIJACK_MODE="redirect"
  BOX_DNS_ENHANCED_MODE="fake-ip"
  BOX_IPV6_ENABLED=false
}

resolve_core_bin() {
  printf '/usr/local/bin/mihomo\n'
}

render_runtime_config() {
  local rendered_path="${1:?missing rendered config path}"
  cat >"${rendered_path}" <<'CFG'
external-controller: 127.0.0.1:9090
secret: ""
CFG
}

check_core_config() {
  return 0
}

adapter_mihomo_reload() {
  printf 'reload\n' >>"${COMMAND_LOG}"
  return 0
}

resolver_runtime_apply() {
  printf 'resolver\n' >>"${COMMAND_LOG}"
  return 0
}

is_pid_alive() {
  [[ "${1:-}" == "4242" ]]
}

discover_core_pid() {
  printf '4242\n'
}

service_spawn_warmup() {
  printf 'warmup:%s\n' "${1:?missing pid}" >>"${COMMAND_LOG}"
}

printf '[1/1] mihomo reload schedules warmup for the running pid\n'
service_reload_locked

log_contents="$(cat "${COMMAND_LOG}")"
assert_contains "${log_contents}" 'reload' "mihomo api reload"
assert_contains "${log_contents}" 'resolver' "resolver re-apply"
assert_contains "${log_contents}" 'warmup:4242' "warmup for running core"

printf 'PASS: mihomo reload warmup checks completed\n'

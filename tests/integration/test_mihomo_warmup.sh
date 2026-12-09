#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BOXCTL="${ROOT_DIR}/cmd/boxctl"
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

BOX_RUN_DIR="${TMP_DIR}/run"
BOX_VAR_DIR="${TMP_DIR}/var"
BOX_LOG_DIR="${TMP_DIR}/log"
CONFIG_FILE="${TMP_DIR}/box.toml"
MOCK_DIR="${TMP_DIR}/mock"
COMMAND_LOG="${TMP_DIR}/curl.log"
mkdir -p "${BOX_RUN_DIR}/rendered/mihomo" "${BOX_VAR_DIR}" "${BOX_LOG_DIR}" "${MOCK_DIR}"

cat >"${CONFIG_FILE}" <<CFG
[core]
selected = "mihomo"
bin_dir = "/usr/local/bin"
workdir = "${BOX_VAR_DIR}"
config_source = "${TMP_DIR}/source.yaml"
CFG

cat >"${BOX_RUN_DIR}/rendered/mihomo/config.yaml" <<'CFG'
p: &p
  type: http
  health-check:
    enable: true
    url: https://cp.cloudflare.com

proxy-providers:
  proxy1:
    <<: *p
    path: ./proxy_provider/proxy1.yaml
    url: https://subs.example/proxy1

# commented provider url lines must not terminate provider parsing
#    url: https://subs.example/disabled

  proxy6:
    <<: *p
    path: ./proxy_provider/proxy6.yaml
    url: https://subs.example/proxy6

external-controller: :9090
secret: ""
CFG

printf '%s\n' "$$" >"${BOX_RUN_DIR}/box.pid"

cat >"${MOCK_DIR}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

url=""
for arg in "$@"; do
  case "${arg}" in
    http://*|https://*) url="${arg}" ;;
  esac
done

printf '%s\n' "${url}" >>"${MOCK_CURL_LOG}"

case "${url}" in
  http://127.0.0.1:9090/version)
    printf '{"version":"test"}\n'
    ;;
  http://127.0.0.1:9090/providers/proxies/proxy1)
    if [[ "${*}" == *"-X PUT"* ]]; then
      : >"${MOCK_PROXY1_UPDATED}"
      exit 0
    fi
    if [[ -f "${MOCK_PROXY1_READY}" && -f "${MOCK_PROXY1_UPDATED}" ]]; then
      printf '{"proxies":[{"alive":true},{"alive":true}]}\n'
    else
      printf '{"proxies":[{"alive":false},{"alive":false}]}\n'
    fi
    ;;
  http://127.0.0.1:9090/providers/proxies/proxy6)
    if [[ "${*}" == *"-X PUT"* ]]; then
      : >"${MOCK_PROXY6_UPDATED}"
      exit 0
    fi
    if [[ -f "${MOCK_PROXY6_READY}" && -f "${MOCK_PROXY6_UPDATED}" ]]; then
      printf '{"proxies":[{"alive":true}]}\n'
    else
      printf '{"proxies":[{"alive":false}]}\n'
    fi
    ;;
  http://127.0.0.1:9090/providers/proxies/proxy1/healthcheck)
    : >"${MOCK_PROXY1_READY}"
    printf '{}\n'
    ;;
  http://127.0.0.1:9090/providers/proxies/proxy6/healthcheck)
    : >"${MOCK_PROXY6_READY}"
    printf '{}\n'
    ;;
  *)
    printf 'unexpected curl url: %s\n' "${url}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${MOCK_DIR}/curl"

export BOX_CONFIG_FILE="${CONFIG_FILE}"
export BOX_RUN_DIR BOX_VAR_DIR BOX_LOG_DIR
export BOX_UNSAFE_SKIP_ROOT_CHECK=1
export BOX_SERVICE_MIHOMO_WARMUP_DELAY_SECONDS=0
export BOX_SERVICE_MIHOMO_WARMUP_RETRY_DELAY_SECONDS=0
export BOX_SERVICE_MIHOMO_WARMUP_REFRESH_DELAY_SECONDS=0
export BOX_SERVICE_MIHOMO_WARMUP_RETRIES=1
export BOX_SERVICE_MIHOMO_WARMUP_CONTROLLER_WAIT_SECONDS=1
export BOX_SERVICE_MIHOMO_WARMUP_CONTROLLER_RETRY_SECONDS=0
export MOCK_CURL_LOG="${COMMAND_LOG}"
export MOCK_PROXY1_READY="${TMP_DIR}/proxy1.ready"
export MOCK_PROXY6_READY="${TMP_DIR}/proxy6.ready"
export MOCK_PROXY1_UPDATED="${TMP_DIR}/proxy1.updated"
export MOCK_PROXY6_UPDATED="${TMP_DIR}/proxy6.updated"
export PATH="${MOCK_DIR}:${PATH}"

printf '[1/1] mihomo warmup triggers provider healthchecks via controller api\n'
"${BOXCTL}" service warmup "$$" >/dev/null

log_contents="$(cat "${COMMAND_LOG}")"
assert_contains "${log_contents}" 'http://127.0.0.1:9090/version' "controller readiness probe"
assert_contains "${log_contents}" 'http://127.0.0.1:9090/providers/proxies/proxy1' "proxy1 refresh"
assert_contains "${log_contents}" 'http://127.0.0.1:9090/providers/proxies/proxy6' "proxy6 refresh"
assert_contains "${log_contents}" 'http://127.0.0.1:9090/providers/proxies/proxy1/healthcheck' "proxy1 healthcheck"
assert_contains "${log_contents}" 'http://127.0.0.1:9090/providers/proxies/proxy6/healthcheck' "proxy6 healthcheck"

printf 'PASS: mihomo warmup integration checks completed\n'

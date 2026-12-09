#!/usr/bin/env bash

# shellcheck shell=bash

set -euo pipefail

adapter_mihomo_resolve_bin() {
  if [[ -x "${BOX_CORE_BIN_DIR}/mihomo" ]]; then
    printf '%s\n' "${BOX_CORE_BIN_DIR}/mihomo"
    return 0
  fi

  if command -v mihomo >/dev/null 2>&1; then
    command -v mihomo
    return 0
  fi

  return 1
}

adapter_mihomo_check_config() {
  local bin="${1:?missing mihomo binary path}"
  local rendered_config="${2:?missing rendered config path}"
  local workdir="${3:?missing workdir}"
  "${bin}" -t -d "${workdir}" -f "${rendered_config}" >/dev/null
}

adapter_mihomo_start() {
  local bin="${1:?missing mihomo binary path}"
  local rendered_config="${2:?missing rendered config path}"
  local workdir="${3:?missing workdir}"
  local service_log="${4:?missing service log path}"

  spawn_detached_process "${service_log}" "${bin}" -d "${workdir}" -f "${rendered_config}"
}

adapter_mihomo_read_value() {
  local config_file="${1:?missing config file}"
  local key_regex="${2:?missing key regex}"
  awk -F: -v wanted="${key_regex}" '
    $0 ~ "^[[:space:]]*" wanted "[[:space:]]*:" {
      value = substr($0, index($0, ":") + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      gsub(/^"|"$/, "", value)
      gsub(/^'\''|'\''$/, "", value)
      print value
      exit
    }
  ' "${config_file}"
}

adapter_mihomo_reload() {
  local rendered_config="${1:?missing rendered config path}"
  local workdir="${2:?missing workdir}"
  local bin="${3:?missing mihomo binary path}"
  local controller url

  controller="$(adapter_mihomo_controller "${rendered_config}")"
  if [[ -z "${controller}" ]]; then
    log "WARN" "service" "MIHOMO_RELOAD_UNAVAILABLE" "mihomo controller is not configured; restart is required"
    return 1
  fi

  adapter_mihomo_check_config "${bin}" "${rendered_config}" "${workdir}" >/dev/null 2>&1 || true

  url="/configs?force=true"

  if BOX_MIHOMO_API_MAX_TIME="${BOX_MIHOMO_RELOAD_MAX_TIME:-15}" adapter_mihomo_api_request "${rendered_config}" PUT "${url}" \
    -H 'Content-Type: application/json' \
    -d '{"path":"","payload":""}' >/dev/null; then
    log "INFO" "service" "MIHOMO_RELOADED" "mihomo API reload succeeded controller=${controller}"
    return 0
  fi

  log "WARN" "service" "MIHOMO_RELOAD_FAILED" "mihomo API reload failed controller=${controller}"
  return 1
}

adapter_mihomo_controller() {
  local rendered_config="${1:?missing rendered config path}"
  adapter_mihomo_read_value "${rendered_config}" 'external-controller|external_controller' || true
}

adapter_mihomo_controller_endpoint() {
  local rendered_config="${1:?missing rendered config path}"
  local controller

  controller="$(adapter_mihomo_controller "${rendered_config}")"
  [[ -n "${controller}" ]] || return 1

  case "${controller}" in
    :*) printf '127.0.0.1%s\n' "${controller}" ;;
    0.0.0.0:*) printf '127.0.0.1:%s\n' "${controller#0.0.0.0:}" ;;
    "[::]:"*) printf '127.0.0.1:%s\n' "${controller#"[::]:"}" ;;
    *) printf '%s\n' "${controller}" ;;
  esac
}

adapter_mihomo_secret() {
  local rendered_config="${1:?missing rendered config path}"
  adapter_mihomo_read_value "${rendered_config}" 'secret' || true
}

adapter_mihomo_api_request() {
  local rendered_config="${1:?missing rendered config path}"
  local method="${2:?missing http method}"
  local path="${3:?missing api path}"
  shift 3 || true

  local curl_bin controller secret url
  local -a curl_args

  controller="$(adapter_mihomo_controller_endpoint "${rendered_config}" || true)"
  secret="$(adapter_mihomo_secret "${rendered_config}")"
  if [[ -z "${controller}" ]]; then
    return 1
  fi

  curl_bin="$(command -v curl || true)"
  [[ -n "${curl_bin}" ]] || return 1

  url="http://${controller}${path}"
  curl_args=("${curl_bin}" -fsS --connect-timeout 1 --max-time "${BOX_MIHOMO_API_MAX_TIME:-3}" -X "${method}" "${url}")
  if [[ -n "${secret}" ]]; then
    curl_args+=(-H "Authorization: Bearer ${secret}")
  fi
  curl_args+=("$@")
  "${curl_args[@]}"
}

adapter_mihomo_controller_ready() {
  local rendered_config="${1:?missing rendered config path}"
  adapter_mihomo_api_request "${rendered_config}" GET "/version" >/dev/null
}

adapter_mihomo_proxy_provider_names() {
  local rendered_config="${1:?missing rendered config path}"
  awk '
    /^proxy-providers:[[:space:]]*$/ { in_section = 1; next }
    in_section && /^[[:space:]]*($|#)/ { next }
    in_section && /^[^[:space:]]/ { exit }
    in_section && /^  [^[:space:]][^:]*:[[:space:]]*$/ {
      name = $1
      sub(/:$/, "", name)
      print name
    }
  ' "${rendered_config}"
}

adapter_mihomo_proxy_provider_urls() {
  local rendered_config="${1:?missing rendered config path}"
  awk '
    /^proxy-providers:[[:space:]]*$/ { in_section = 1; next }
    in_section && /^[[:space:]]*($|#)/ { next }
    in_section && /^[^[:space:]]/ { exit }
    in_section && /^    url:[[:space:]]*/ {
      value = substr($0, index($0, ":") + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      gsub(/^"|"$/, "", value)
      print value
    }
  ' "${rendered_config}"
}

adapter_mihomo_proxy_provider_healthcheck() {
  local rendered_config="${1:?missing rendered config path}"
  local provider="${2:?missing provider name}"
  adapter_mihomo_api_request "${rendered_config}" GET "/providers/proxies/${provider}/healthcheck" >/dev/null
}

adapter_mihomo_proxy_provider_refresh() {
  local rendered_config="${1:?missing rendered config path}"
  local provider="${2:?missing provider name}"
  adapter_mihomo_api_request "${rendered_config}" PUT "/providers/proxies/${provider}" >/dev/null
}

adapter_mihomo_provider_alive_count() {
  local rendered_config="${1:?missing rendered config path}"
  local provider="${2:?missing provider name}"
  local jq_bin

  jq_bin="$(command -v jq || true)"
  [[ -n "${jq_bin}" ]] || return 1

  adapter_mihomo_api_request "${rendered_config}" GET "/providers/proxies/${provider}" | \
    "${jq_bin}" -r '[.proxies[] | select(.alive == true)] | length'
}

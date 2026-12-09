#!/usr/bin/env bash

# shellcheck shell=bash

set -euo pipefail

source "${BOX_LIB_DIR}/supervisor/adapter_mihomo.sh"
source "${BOX_LIB_DIR}/supervisor/adapter_sing_box.sh"
source "${BOX_LIB_DIR}/supervisor/mutator_mihomo.sh"
source "${BOX_LIB_DIR}/supervisor/mutator_sing_box.sh"
source "${BOX_LIB_DIR}/supervisor/resolver_runtime.sh"
source "${BOX_LIB_DIR}/firewall/firewall.sh"

service_pid_file() {
  init_runtime_paths
  printf '%s/box.pid\n' "${BOX_RUN_DIR}"
}

service_monitor_pid_file() {
  init_runtime_paths
  printf '%s/service-monitor.pid\n' "${BOX_RUN_DIR}"
}

service_warmup_pid_file() {
  init_runtime_paths
  printf '%s/service-warmup.pid\n' "${BOX_RUN_DIR}"
}

service_state_file() {
  init_runtime_paths
  printf '%s/runtime.snapshot.json\n' "${BOX_RUN_DIR}"
}

rendered_config_dir() {
  init_runtime_paths
  local core_dir="${BOX_RUN_DIR}/rendered/${BOX_CORE}"
  mkdir -p "${core_dir}"
  printf '%s\n' "${core_dir}"
}

rendered_config_path() {
  local core_dir
  core_dir="$(rendered_config_dir)"
  if [[ "${BOX_CORE}" == "sing-box" ]]; then
    printf '%s/config.json\n' "${core_dir}"
  else
    printf '%s/config.yaml\n' "${core_dir}"
  fi
}

runtime_run_dir_readonly() {
  if [[ -d "${BOX_RUN_DIR}" ]]; then
    printf '%s\n' "${BOX_RUN_DIR}"
  elif [[ -d "${BOX_DEV_RUN_DIR}" ]]; then
    printf '%s\n' "${BOX_DEV_RUN_DIR}"
  else
    printf '%s\n' "${BOX_RUN_DIR}"
  fi
}

service_pid_file_readonly() {
  local run_dir
  run_dir="$(runtime_run_dir_readonly)"
  printf '%s/box.pid\n' "${run_dir}"
}

rendered_config_expected_path() {
  local run_dir core_dir
  run_dir="$(runtime_run_dir_readonly)"
  core_dir="${run_dir}/rendered/${BOX_CORE}"
  if [[ "${BOX_CORE}" == "sing-box" ]]; then
    printf '%s/config.json\n' "${core_dir}"
  else
    printf '%s/config.yaml\n' "${core_dir}"
  fi
}

render_runtime_config() {
  local rendered_path="${1:?missing rendered config path}"
  case "${BOX_CORE}" in
    mihomo) mutator_mihomo_render_overlay "${BOX_CORE_CONFIG_SOURCE}" "${rendered_path}" ;;
    sing-box) mutator_sing_box_render_overlay "${BOX_CORE_CONFIG_SOURCE}" "${rendered_path}" ;;
    *)
      log "ERROR" "service" "E_CORE_UNSUPPORTED" "no mutator for core=${BOX_CORE}"
      return "${E_CORE_START}"
      ;;
  esac
}

service_monitor_ip_cmd() {
  printf '%s\n' "${BOX_IP_CMD:-ip}"
}

service_monitor_event_source() {
  local ip_tool

  if [[ -n "${BOX_SERVICE_EVENT_FILE:-}" ]]; then
    mkdir -p "$(dirname "${BOX_SERVICE_EVENT_FILE}")"
    touch "${BOX_SERVICE_EVENT_FILE}"
    tail -n 0 -F "${BOX_SERVICE_EVENT_FILE}"
    return 0
  fi

  ip_tool="$(service_monitor_ip_cmd)"
  exec "${ip_tool}" monitor link route address
}

service_monitor_enabled() {
  [[ "${BOX_CORE}" == "mihomo" ]] || return 1
  return 0
}

service_raw_link_signature() {
  local def_ifaces="" iface servers_csv="" links_csv=""
  local -a default_ifaces=() link_ifaces=() servers=()

  mapfile -t default_ifaces < <(box_default_route_ifaces || true)
  if [[ "${#default_ifaces[@]}" -gt 0 ]]; then
    local IFS=,
    def_ifaces="${default_ifaces[*]}"
  fi

  mapfile -t link_ifaces < <(box_dns_link_ifaces || true)
  for iface in "${link_ifaces[@]}"; do
    [[ -n "${iface}" ]] || continue
    mapfile -t servers < <(box_active_link_dns_servers "${iface}" || true)
    if [[ "${#servers[@]}" -gt 0 ]]; then
      local IFS=,
      servers_csv="${servers[*]}"
    else
      servers_csv=""
    fi
    links_csv+="${links_csv:+;}${iface}:${servers_csv}"
  done

  printf 'default=%s|links=%s\n' "${def_ifaces}" "${links_csv}"
}

service_network_signature() {
  local active_mode iface dns_csv="" raw_sig ext_state="ok"
  local -a dns_servers=()

  if ! service_monitor_enabled; then
    return 1
  fi

  raw_sig="$(service_raw_link_signature)"
  if ! box_external_dns_reachable; then
    ext_state="blocked"
  fi

  active_mode="$(box_detect_org_dns_mode)"
  if [[ "${active_mode}" == "org" ]]; then
    iface="$(box_org_dns_status_iface || true)"
    mapfile -t dns_servers < <(box_org_dns_working_servers_for_iface "${iface}" || true)
    if [[ "${#dns_servers[@]}" -gt 0 ]]; then
      local IFS=,
      dns_csv="${dns_servers[*]}"
    fi
    printf 'org|%s|%s|%s|ext=%s\n' "${iface}" "${dns_csv}" "${raw_sig}" "${ext_state}"
    return 0
  fi

  printf '%s|%s|ext=%s\n' "${active_mode}" "${raw_sig}" "${ext_state}"
}

service_org_dns_mode_configured() {
  box_org_dns_mode_configured
}

service_org_dns_mode_active() {
  box_detect_org_dns_mode
}

service_org_dns_iface() {
  box_org_dns_status_iface
}

service_org_dns_servers_csv() {
  local -a servers=()
  mapfile -t servers < <(box_org_dns_status_servers || true)
  join_by "," "${servers[@]}"
}

service_org_dns_suffixes_csv() {
  local -a suffixes=()
  mapfile -t suffixes < <(box_org_dns_status_suffixes || true)
  join_by "," "${suffixes[@]}"
}

service_org_dns_probe_hosts_csv() {
  local -a hosts=()
  mapfile -t hosts < <(box_org_dns_status_probe_hosts || true)
  join_by "," "${hosts[@]}"
}

service_systemctl_cmd() {
  if [[ "${BOX_SYSTEMCTL_CMD+x}" == "x" ]]; then
    [[ -n "${BOX_SYSTEMCTL_CMD}" ]] && printf '%s\n' "${BOX_SYSTEMCTL_CMD}"
    return 0
  fi

  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    command -v systemctl
  fi
}

service_systemd_unit_name() {
  printf '%s\n' "${BOX_SYSTEMD_UNIT_NAME:-box.service}"
}

service_request_restart() {
  local systemctl_cmd unit_name

  systemctl_cmd="$(service_systemctl_cmd || true)"
  if [[ -n "${systemctl_cmd}" ]]; then
    unit_name="$(service_systemd_unit_name)"
    "${systemctl_cmd}" restart --no-block "${unit_name}"
    return 0
  fi

  "${BOXCTL_SELF_PATH}" service restart
}

service_monitor_cleanup() {
  local pid_file current_pid
  pid_file="$(service_monitor_pid_file)"
  current_pid="$(read_pid_file "${pid_file}" || true)"
  if [[ "${current_pid}" == "$$" ]]; then
    rm -f "${pid_file}"
  fi
}

service_monitor_pids() {
  ps -eo pid=,args= | awk '
    index($0, "boxctl service monitor") > 0 {
      print $1
    }
  '
}

service_stop_monitor_processes() {
  local pid
  local -a pids=()
  while IFS= read -r pid; do
    [[ -n "${pid}" && "${pid}" != "$$" ]] || continue
    pids+=("${pid}")
  done < <(service_monitor_pids || true)

  [[ "${#pids[@]}" -gt 0 ]] || return 0
  for pid in "${pids[@]}"; do
    kill -TERM "${pid}" >/dev/null 2>&1 || true
  done
  sleep 1
  for pid in "${pids[@]}"; do
    if is_pid_alive "${pid}"; then
      kill -KILL "${pid}" >/dev/null 2>&1 || true
    fi
  done
}

service_handle_network_signature_change() {
  local previous_sig="${1:-}"
  local current_sig="${2:-}"
  local event_ts="${3:-$(timestamp_utc)}"

  if [[ "${current_sig}" == "${previous_sig}" ]]; then
    return 1
  fi

  log "INFO" "service" "SERVICE_NETWORK_CHANGE" \
    "network signature changed old=${previous_sig:-none} new=${current_sig:-none} event_ts=${event_ts}"
  "${BOXCTL_SELF_PATH}" service reload >>"${BOX_LOG_DIR}/service.log" 2>&1 || \
    log "WARN" "service" "SERVICE_NETWORK_RELOAD_FAILED" "service reload failed after network change"
  return 0
}

service_monitor_loop() {
  local pid_file line pending_ts="" next_line event_pid="" previous_sig="" current_sig="" previous_raw="" current_raw=""
  local debounce_sec="${BOX_SERVICE_MONITOR_DEBOUNCE_SECONDS:-2}"
  local poll_interval="${BOX_SERVICE_MONITOR_POLL_SECONDS:-5}"
  local idle_ticks=0

  require_root || return 1
  load_config
  init_runtime_paths

  if ! service_monitor_enabled; then
    return 0
  fi

  pid_file="$(service_monitor_pid_file)"
  printf '%s\n' "$$" >"${pid_file}"
  previous_raw="$(service_raw_link_signature || true)"
  previous_sig="$(service_network_signature || true)"

  coproc SERVICE_EVENTS { service_monitor_event_source; }
  event_pid="${SERVICE_EVENTS_PID:-}"
  trap '[[ -n "'"${event_pid}"'" ]] && kill "'"${event_pid}"'" >/dev/null 2>&1 || true; service_monitor_cleanup; exit 0' EXIT INT TERM

  while true; do
    if IFS= read -r -t "${poll_interval}" line <&"${SERVICE_EVENTS[0]}"; then
      pending_ts="$(timestamp_utc)"
      while IFS= read -r -t "${debounce_sec}" next_line <&"${SERVICE_EVENTS[0]}"; do
        pending_ts="$(timestamp_utc)"
      done

      idle_ticks=0
      previous_raw="$(service_raw_link_signature || true)"
      current_sig="$(service_network_signature || true)"
      if service_handle_network_signature_change "${previous_sig}" "${current_sig}" "${pending_ts}"; then
        previous_sig="${current_sig}"
      fi
      # Follow-up check after NM/DHCP settles link DNS asynchronously via D-Bus.
      sleep 2
      current_raw="$(service_raw_link_signature || true)"
      if [[ "${current_raw}" != "${previous_raw}" ]]; then
        previous_raw="${current_raw}"
        current_sig="$(service_network_signature || true)"
        if service_handle_network_signature_change "${previous_sig}" "${current_sig}" "$(timestamp_utc)"; then
          previous_sig="${current_sig}"
        fi
      fi
    else
      ((idle_ticks += 1))
      current_raw="$(service_raw_link_signature || true)"
      if [[ "${current_raw}" != "${previous_raw}" || "${idle_ticks}" -ge 6 ]]; then
        idle_ticks=0
        previous_raw="${current_raw}"
        current_sig="$(service_network_signature || true)"
        if service_handle_network_signature_change "${previous_sig}" "${current_sig}" "$(timestamp_utc)"; then
          previous_sig="${current_sig}"
        fi
      fi
    fi
  done
}

service_spawn_monitor() {
  local pid_file pid

  if ! service_monitor_enabled; then
    return 0
  fi

  pid_file="$(service_monitor_pid_file)"
  service_stop_monitor_processes
  sleep 1

  pid="$(spawn_detached_process "${BOX_LOG_DIR}/service.log" "${BOXCTL_SELF_PATH}" service monitor)"
  printf '%s\n' "${pid}" >"${pid_file}"
  log "INFO" "service" "SERVICE_MONITOR_STARTED" "service monitor started pid=${pid}"
}

service_stop_monitor() {
  local pid_file pid
  pid_file="$(service_monitor_pid_file)"
  pid="$(read_pid_file "${pid_file}" || true)"
  if is_pid_alive "${pid}"; then
    kill -TERM "${pid}" >/dev/null 2>&1 || true
    sleep 1
    if is_pid_alive "${pid}"; then
      kill -KILL "${pid}" >/dev/null 2>&1 || true
    fi
  fi
  service_stop_monitor_processes
  rm -f "${pid_file}"
}

service_warmup_cleanup() {
  local pid_file current_pid
  pid_file="$(service_warmup_pid_file)"
  current_pid="$(read_pid_file "${pid_file}" || true)"
  if [[ "${current_pid}" == "$$" ]]; then
    rm -f "${pid_file}"
  fi
}

service_stop_warmup() {
  local pid_file pid
  pid_file="$(service_warmup_pid_file)"
  pid="$(read_pid_file "${pid_file}" || true)"
  if is_pid_alive "${pid}"; then
    kill -TERM "${pid}" >/dev/null 2>&1 || true
    sleep 1
    if is_pid_alive "${pid}"; then
      kill -KILL "${pid}" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "${pid_file}"
}

service_spawn_warmup() {
  local target_pid="${1:?missing target pid}"
  local pid_file pid

  [[ "${BOX_CORE}" == "mihomo" ]] || return 0

  pid_file="$(service_warmup_pid_file)"
  pid="$(read_pid_file "${pid_file}" || true)"
  if is_pid_alive "${pid}"; then
    return 0
  fi

  pid="$(spawn_detached_process "${BOX_LOG_DIR}/service.log" "${BOXCTL_SELF_PATH}" service warmup "${target_pid}")"
  printf '%s\n' "${pid}" >"${pid_file}"
  log "INFO" "service" "SERVICE_WARMUP_STARTED" "service warmup started pid=${pid} target_pid=${target_pid}"
}

service_warmup_current_pid_matches() {
  local target_pid="${1:?missing target pid}"
  local current_pid

  current_pid="$(read_pid_file "$(service_pid_file)" || true)"
  [[ -n "${current_pid}" && "${current_pid}" == "${target_pid}" ]] || return 1
  is_pid_alive "${current_pid}"
}

service_warmup_wait_for_controller() {
  local rendered_path="${1:?missing rendered config path}"
  local max_wait="${BOX_SERVICE_MIHOMO_WARMUP_CONTROLLER_WAIT_SECONDS:-20}"
  local retry_delay="${BOX_SERVICE_MIHOMO_WARMUP_CONTROLLER_RETRY_SECONDS:-1}"
  local start_ts now

  start_ts="$(date +%s)"
  while true; do
    if adapter_mihomo_controller_ready "${rendered_path}" >/dev/null 2>&1; then
      return 0
    fi
    now="$(date +%s)"
    if (( now - start_ts >= max_wait )); then
      return 1
    fi
    sleep "${retry_delay}"
  done
}

service_warmup_mihomo() {
  local target_pid="${1:?missing target pid}"
  local rendered_path attempt max_attempts delay retry_delay alive_count refresh_delay
  local -a providers=() dead_providers=()

  require_root || return 1
  load_config
  init_runtime_paths

  if ! service_warmup_current_pid_matches "${target_pid}"; then
    return 0
  fi

  rendered_path="$(rendered_config_path)"
  delay="${BOX_SERVICE_MIHOMO_WARMUP_DELAY_SECONDS:-8}"
  retry_delay="${BOX_SERVICE_MIHOMO_WARMUP_RETRY_DELAY_SECONDS:-5}"
  max_attempts="${BOX_SERVICE_MIHOMO_WARMUP_RETRIES:-3}"
  refresh_delay="${BOX_SERVICE_MIHOMO_WARMUP_REFRESH_DELAY_SECONDS:-2}"

  printf '%s\n' "$$" >"$(service_warmup_pid_file)"
  trap 'service_warmup_cleanup; exit 0' EXIT INT TERM

  sleep "${delay}"
  if ! service_warmup_current_pid_matches "${target_pid}"; then
    return 0
  fi

  if ! service_warmup_wait_for_controller "${rendered_path}"; then
    log "WARN" "service" "SERVICE_WARMUP_CONTROLLER_TIMEOUT" \
      "mihomo controller did not become ready for warmup"
    return 0
  fi

  mapfile -t providers < <(adapter_mihomo_proxy_provider_names "${rendered_path}" || true)
  [[ "${#providers[@]}" -gt 0 ]] || return 0

  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    dead_providers=()
    for provider in "${providers[@]}"; do
      adapter_mihomo_proxy_provider_refresh "${rendered_path}" "${provider}" || true
    done

    sleep "${refresh_delay}"
    for provider in "${providers[@]}"; do
      adapter_mihomo_proxy_provider_healthcheck "${rendered_path}" "${provider}" || true
    done

    sleep 1
    for provider in "${providers[@]}"; do
      alive_count="$(adapter_mihomo_provider_alive_count "${rendered_path}" "${provider}" 2>/dev/null || printf '0')"
      if [[ "${alive_count}" == "0" ]]; then
        dead_providers+=("${provider}")
      fi
    done

    if [[ "${#dead_providers[@]}" -eq 0 ]]; then
      log "INFO" "service" "SERVICE_WARMUP_COMPLETE" \
        "mihomo provider warmup completed providers=$(join_by "," "${providers[@]}") attempts=${attempt}"
      return 0
    fi

    if (( attempt < max_attempts )); then
      log "WARN" "service" "SERVICE_WARMUP_RETRY" \
        "mihomo provider warmup retry=${attempt}/${max_attempts} still_dead=$(join_by "," "${dead_providers[@]}")"
      sleep "${retry_delay}"
    fi
  done

  log "WARN" "service" "SERVICE_WARMUP_INCOMPLETE" \
    "mihomo provider warmup incomplete dead=$(join_by "," "${dead_providers[@]}")"
}

resolve_core_bin() {
  case "${BOX_CORE}" in
    mihomo) adapter_mihomo_resolve_bin ;;
    sing-box) adapter_sing_box_resolve_bin ;;
    *)
      log "ERROR" "supervisor" "E_CORE_UNSUPPORTED" "unsupported core: ${BOX_CORE}"
      return "${E_CORE_START}"
      ;;
  esac
}

check_core_config() {
  local bin="${1:?missing core binary path}"
  local rendered_path="${2:?missing rendered config path}"
  local workdir="${3:?missing workdir}"

  case "${BOX_CORE}" in
    mihomo) adapter_mihomo_check_config "${bin}" "${rendered_path}" "${workdir}" ;;
    sing-box) adapter_sing_box_check_config "${bin}" "${rendered_path}" "${workdir}" ;;
    *)
      log "ERROR" "service" "E_CORE_UNSUPPORTED" "unsupported core during config check: ${BOX_CORE}"
      return "${E_CORE_START}"
      ;;
  esac
}

start_core_process() {
  local bin="${1:?missing core binary path}"
  local rendered_path="${2:?missing rendered config path}"
  local workdir="${3:?missing workdir}"
  local service_log="${BOX_LOG_DIR}/service.log"

  case "${BOX_CORE}" in
    mihomo) adapter_mihomo_start "${bin}" "${rendered_path}" "${workdir}" "${service_log}" ;;
    sing-box) adapter_sing_box_start "${bin}" "${rendered_path}" "${workdir}" "${service_log}" ;;
    *)
      return "${E_CORE_START}"
      ;;
  esac
}

discover_core_pid() {
  local rendered_path="${1:?missing rendered config path}"
  local workdir="${2:?missing workdir}"
  local discovered=""
  case "${BOX_CORE}" in
    mihomo)
      discovered="$(ps -eo pid=,args= | awk -v rendered="${rendered_path}" '
        index($0, "mihomo") > 0 && index($0, rendered) > 0 { pid=$1 }
        END { if (pid != "") print pid }
      ' | tail -n 1 || true)"
      ;;
    sing-box)
      discovered="$(ps -eo pid=,args= | awk -v rendered="${rendered_path}" '
        index($0, "sing-box") > 0 && index($0, rendered) > 0 { pid=$1 }
        END { if (pid != "") print pid }
      ' | tail -n 1 || true)"
      ;;
  esac
  printf '%s\n' "${discovered}"
}

service_core_ready() {
  local pid="${1:?missing pid}"
  local rendered_path="${2:?missing rendered config path}"

  is_pid_alive "${pid}" || return 1
  [[ -f "${rendered_path}" ]] || return 1
  case "${BOX_CORE}" in
    mihomo)
      [[ -n "$(adapter_mihomo_controller "${rendered_path}")" ]] || return 0
      adapter_mihomo_controller_ready "${rendered_path}"
      ;;
    *)
      return 0
      ;;
  esac
}

service_wait_for_core_ready() {
  local pid="${1:?missing pid}"
  local rendered_path="${2:?missing rendered config path}"
  local max_wait="${BOX_SERVICE_CORE_READY_WAIT_SECONDS:-10}"
  local retry_delay="${BOX_SERVICE_CORE_READY_RETRY_SECONDS:-1}"
  local start_ts now

  [[ "${max_wait}" =~ ^[0-9]+$ && "${max_wait}" -gt 0 ]] || max_wait="10"
  start_ts="$(date +%s)"
  while is_pid_alive "${pid}"; do
    if service_core_ready "${pid}" "${rendered_path}" >/dev/null 2>&1; then
      return 0
    fi
    now="$(date +%s)"
    if (( now - start_ts >= max_wait )); then
      return 1
    fi
    sleep "${retry_delay}"
  done
  return 1
}

write_runtime_snapshot() {
  local status="${1:?missing status}"
  local pid_raw="${2:-0}"
  local pid_num="0"
  local rendered_config="${3:-}"
  local state_file
  case "${pid_raw}" in
    ''|*[!0-9]*) pid_num="0" ;;
    *) pid_num="${pid_raw}" ;;
  esac
  state_file="$(service_state_file)"

  cat >"${state_file}" <<EOF
{
  "timestamp": "$(timestamp_utc)",
  "status": "${status}",
  "core": "${BOX_CORE}",
  "network_mode": "${BOX_NETWORK_MODE}",
  "dns_hijack_mode": "${BOX_DNS_HIJACK_MODE}",
  "pid": ${pid_num},
  "rendered_config": "$(json_escape "${rendered_config}")",
  "config_source": "$(json_escape "${BOX_CONFIG_FILE:-}")"
}
EOF
}

service_start_locked() {
  require_root || return 1
  load_config
  init_runtime_paths

  local pid_file existing_pid core_bin rendered_path new_pid
  pid_file="$(service_pid_file)"
  existing_pid="$(read_pid_file "${pid_file}" || true)"

  if is_pid_alive "${existing_pid}"; then
    rendered_path="$(rendered_config_path)"
    if service_core_ready "${existing_pid}" "${rendered_path}" >/dev/null 2>&1; then
      resolver_runtime_apply || true
      log "INFO" "service" "SERVICE_ALREADY_RUNNING" "service already running pid=${existing_pid}"
      write_runtime_snapshot "healthy" "${existing_pid}" "${rendered_path}"
      return 0
    fi

    log "WARN" "service" "SERVICE_STALE_UNREADY" \
      "existing core pid=${existing_pid} is alive but not ready; replacing it"
    kill -TERM "${existing_pid}" >/dev/null 2>&1 || true
    sleep 1
    if is_pid_alive "${existing_pid}"; then
      kill -KILL "${existing_pid}" >/dev/null 2>&1 || true
    fi
    rm -f "${pid_file}"
  fi

  core_bin="$(resolve_core_bin)" || {
    log "ERROR" "service" "E_CORE_BINARY" "core binary not found for ${BOX_CORE}"
    write_runtime_snapshot "failed" "0" ""
    return "${E_CORE_START}"
  }

  mkdir -p "${BOX_CORE_WORKDIR}"
  rendered_path="$(rendered_config_path)"
  render_runtime_config "${rendered_path}"

  if ! check_core_config "${core_bin}" "${rendered_path}" "${BOX_CORE_WORKDIR}"; then
    log "ERROR" "service" "E_CORE_CONFIG" "core configuration check failed for ${rendered_path}"
    write_runtime_snapshot "failed" "0" "${rendered_path}"
    return "${E_CORE_START}"
  fi

  if ! resolver_runtime_apply; then
    log "ERROR" "service" "E_RESOLVER_APPLY" "resolver ownership apply failed before core start"
    write_runtime_snapshot "failed" "0" "${rendered_path}"
    return "${E_CORE_START}"
  fi

  new_pid="$(start_core_process "${core_bin}" "${rendered_path}" "${BOX_CORE_WORKDIR}")"
  sleep 1
  discovered_pid="$(discover_core_pid "${rendered_path}" "${BOX_CORE_WORKDIR}" || true)"
  if [[ -n "${discovered_pid}" ]] && is_pid_alive "${discovered_pid}"; then
    new_pid="${discovered_pid}"
  elif ! is_pid_alive "${new_pid}"; then
    log "ERROR" "service" "E_CORE_START" "core process exited immediately"
    resolver_runtime_restore || true
    write_runtime_snapshot "failed" "0" "${rendered_path}"
    return "${E_CORE_START}"
  fi

  printf '%s\n' "${new_pid}" >"${pid_file}"
  write_runtime_snapshot "starting" "${new_pid}" "${rendered_path}"

  if ! service_wait_for_core_ready "${new_pid}" "${rendered_path}"; then
    log "ERROR" "service" "E_CORE_READY" "core did not become ready pid=${new_pid}"
    kill -TERM "${new_pid}" >/dev/null 2>&1 || true
    sleep 1
    if is_pid_alive "${new_pid}"; then
      kill -KILL "${new_pid}" >/dev/null 2>&1 || true
    fi
    rm -f "${pid_file}"
    resolver_runtime_restore || true
    write_runtime_snapshot "failed" "0" "${rendered_path}"
    return "${E_CORE_START}"
  fi

  if ! firewall_enable; then
    log "ERROR" "service" "E_FIREWALL_APPLY" "firewall enable failed; stopping core"
    kill -TERM "${new_pid}" >/dev/null 2>&1 || true
    rm -f "${pid_file}"
    resolver_runtime_restore || true
    write_runtime_snapshot "failed" "0" "${rendered_path}"
    return "${E_FIREWALL_APPLY}"
  fi

  write_runtime_snapshot "healthy" "${new_pid}" "${rendered_path}"
  service_spawn_monitor || true
  service_spawn_warmup "${new_pid}" || true
  log "INFO" "service" "SERVICE_STARTED" "service started core=${BOX_CORE} pid=${new_pid} overlay=${rendered_path}"
}

service_stop_locked() {
  require_root || return 1
  load_config
  init_runtime_paths

  local pid_file pid rendered_path
  pid_file="$(service_pid_file)"
  rendered_path="$(rendered_config_path)"
  pid="$(read_pid_file "${pid_file}" || true)"
  if ! is_pid_alive "${pid}"; then
    pid="$(discover_core_pid "${rendered_path}" "${BOX_CORE_WORKDIR}" || true)"
  fi

  service_stop_monitor
  service_stop_warmup
  firewall_disable || true
  resolver_runtime_restore || true

  if is_pid_alive "${pid}"; then
    kill -TERM "${pid}" >/dev/null 2>&1 || true
    sleep 1
    if is_pid_alive "${pid}"; then
      kill -KILL "${pid}" >/dev/null 2>&1 || true
    fi
  fi

  rm -f "${pid_file}"
  write_runtime_snapshot "stopped" "0" "${rendered_path}"
  log "INFO" "service" "SERVICE_STOPPED" "service stopped"
}

service_start() {
  with_lock "service" 30 service_start_locked
}

service_stop() {
  with_lock "service" 30 service_stop_locked
}

service_restart_locked() {
  service_stop_locked
  service_start_locked
}

service_restart() {
  with_lock "service" 30 service_restart_locked
}

service_reload_locked() {
  local rc=0 rendered_path core_bin current_pid
  require_root || return 1
  load_config
  init_runtime_paths
  rendered_path="$(rendered_config_path)"
  core_bin="$(resolve_core_bin)" || return "${E_CORE_START}"
  render_runtime_config "${rendered_path}"
  if ! check_core_config "${core_bin}" "${rendered_path}" "${BOX_CORE_WORKDIR}"; then
    log "ERROR" "service" "E_CORE_CONFIG" "core configuration check failed for ${rendered_path}"
    return "${E_CORE_START}"
  fi

  if firewall_refresh_dns_bypass_locked >/dev/null 2>&1; then
    log "INFO" "service" "SERVICE_FW_DNS_REFRESHED" "refreshed firewall dns bypass during reload"
  else
    log "WARN" "service" "SERVICE_FW_DNS_REFRESH_FAILED" "failed to refresh firewall dns bypass during reload"
  fi

  case "${BOX_CORE}" in
    mihomo)
      adapter_mihomo_reload "${rendered_path}" "${BOX_CORE_WORKDIR}" "${core_bin}" >/dev/null 2>&1 || rc=$?
      ;;
    sing-box)
      adapter_sing_box_reload "${rendered_path}" "${BOX_CORE_WORKDIR}" "${core_bin}" >/dev/null 2>&1 || rc=$?
      ;;
    *)
      rc="${E_CORE_START}"
      ;;
  esac

  if [[ "${rc}" -eq 0 ]]; then
    resolver_runtime_apply || true
    if [[ "${BOX_CORE}" == "mihomo" ]]; then
      current_pid="$(read_pid_file "$(service_pid_file)" || true)"
      if ! is_pid_alive "${current_pid}"; then
        current_pid="$(discover_core_pid "${rendered_path}" "${BOX_CORE_WORKDIR}" || true)"
      fi
      if is_pid_alive "${current_pid}"; then
        service_spawn_warmup "${current_pid}" || true
      fi
    fi
    log "INFO" "service" "SERVICE_RELOADED" "service reloaded core=${BOX_CORE}"
    return 0
  fi

  log "WARN" "service" "SERVICE_RELOAD_FALLBACK" "reload unsupported or failed for core=${BOX_CORE}; restarting"
  service_restart_locked
}

service_reload() {
  with_lock "service" 30 service_reload_locked
}

service_print_status_text() {
  local status="${1:?missing status}"
  local pid="${2:-0}"
  local rendered_path="${3:-}"
  local active_mode configured_mode active_iface
  local -a org_dns_servers=() org_dns_suffixes=() org_dns_probe_hosts=()
  configured_mode="$(box_org_dns_mode_configured)"
  active_mode="$(box_detect_org_dns_mode)"
  if [[ "${active_mode}" == "org" ]]; then
    active_iface="$(box_detect_org_dns_iface || true)"
    [[ -n "${active_iface}" ]] || active_iface="$(box_active_default_iface || true)"
    mapfile -t org_dns_servers < <(box_org_dns_working_servers_for_iface "${active_iface}" || true)
  elif [[ "${active_mode}" == "public" ]]; then
    active_iface="$(box_active_default_iface || true)"
    org_dns_servers=("${BOX_CAMPUS_DNS_PUBLIC_SERVERS[@]}")
  else
    active_iface="$(box_active_default_iface || true)"
  fi
  mapfile -t org_dns_suffixes < <(box_org_dns_status_suffixes || true)
  mapfile -t org_dns_probe_hosts < <(box_org_dns_status_probe_hosts || true)
  printf 'status=%s\n' "${status}"
  printf 'core=%s\n' "${BOX_CORE}"
  printf 'pid=%s\n' "${pid:-0}"
  printf 'mode=%s\n' "${BOX_NETWORK_MODE}"
  printf 'dns_hijack_mode=%s\n' "${BOX_DNS_HIJACK_MODE}"
  printf 'dns_enhanced_mode=%s\n' "${BOX_DNS_ENHANCED_MODE}"
  printf 'ipv6_enabled=%s\n' "${BOX_IPV6_ENABLED}"
  printf 'ipv6_effective_mode=%s\n' "$(firewall_ipv6_effective_mode)"
  printf 'org_dns_mode_configured=%s\n' "${configured_mode}"
  printf 'org_dns_mode_active=%s\n' "${active_mode}"
  printf 'org_dns_iface=%s\n' "${active_iface}"
  printf 'org_dns_servers=%s\n' "$(join_by "," "${org_dns_servers[@]}")"
  printf 'org_dns_suffixes=%s\n' "$(join_by "," "${org_dns_suffixes[@]}")"
  printf 'org_dns_probe_hosts=%s\n' "$(join_by "," "${org_dns_probe_hosts[@]}")"
  printf 'rendered_config=%s\n' "${rendered_path}"
  printf 'config=%s\n' "${BOX_CONFIG_FILE:-none}"
}

service_print_status_json() {
  local status="${1:?missing status}"
  local pid="${2:-0}"
  local rendered_path="${3:-}"
  local active_mode configured_mode active_iface
  local -a org_dns_servers=() org_dns_suffixes=() org_dns_probe_hosts=()
  configured_mode="$(box_org_dns_mode_configured)"
  active_mode="$(box_detect_org_dns_mode)"
  if [[ "${active_mode}" == "org" ]]; then
    active_iface="$(box_detect_org_dns_iface || true)"
    [[ -n "${active_iface}" ]] || active_iface="$(box_active_default_iface || true)"
    mapfile -t org_dns_servers < <(box_org_dns_working_servers_for_iface "${active_iface}" || true)
  elif [[ "${active_mode}" == "public" ]]; then
    active_iface="$(box_active_default_iface || true)"
    org_dns_servers=("${BOX_CAMPUS_DNS_PUBLIC_SERVERS[@]}")
  else
    active_iface="$(box_active_default_iface || true)"
  fi
  mapfile -t org_dns_suffixes < <(box_org_dns_status_suffixes || true)
  mapfile -t org_dns_probe_hosts < <(box_org_dns_status_probe_hosts || true)
  printf '{%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s}\n' \
    "$(json_pair "status" "${status}")" \
    "$(json_pair "core" "${BOX_CORE}")" \
    "$(json_num_pair "pid" "${pid:-0}")" \
    "$(json_pair "mode" "${BOX_NETWORK_MODE}")" \
    "$(json_pair "dns_hijack_mode" "${BOX_DNS_HIJACK_MODE}")" \
    "$(json_pair "dns_enhanced_mode" "${BOX_DNS_ENHANCED_MODE}")" \
    "$(json_bool_pair "ipv6_enabled" "${BOX_IPV6_ENABLED}")" \
    "$(json_pair "ipv6_effective_mode" "$(firewall_ipv6_effective_mode)")" \
    "$(json_pair "org_dns_mode_configured" "${configured_mode}")" \
    "$(json_pair "org_dns_mode_active" "${active_mode}")" \
    "$(json_pair "org_dns_iface" "${active_iface}")" \
    "$(json_array_pair "org_dns_servers" "${org_dns_servers[@]}")" \
    "$(json_array_pair "org_dns_suffixes" "${org_dns_suffixes[@]}")" \
    "$(json_array_pair "org_dns_probe_hosts" "${org_dns_probe_hosts[@]}")" \
    "$(json_pair "rendered_config" "${rendered_path}")" \
    "$(json_pair "config" "${BOX_CONFIG_FILE:-none}")"
}

service_status() {
  local previous_log_to_file="${BOX_LOG_TO_FILE:-1}"
  BOX_LOG_TO_FILE=0
  if ! load_config; then
    BOX_LOG_TO_FILE="${previous_log_to_file}"
    return "${E_CONFIG}"
  fi
  BOX_LOG_TO_FILE="${previous_log_to_file}"

  local pid_file pid status rendered_path
  pid_file="$(service_pid_file_readonly)"
  pid="$(read_pid_file "${pid_file}" || true)"
  rendered_path="$(rendered_config_expected_path)"
  if ! is_pid_alive "${pid}"; then
    pid="$(discover_core_pid "${rendered_path}" "${BOX_CORE_WORKDIR}" || true)"
  fi

  if is_pid_alive "${pid}"; then
    if service_core_ready "${pid}" "${rendered_path}" >/dev/null 2>&1; then
      status="healthy"
    else
      status="unhealthy"
    fi
  else
    status="stopped"
    pid="0"
  fi

  if [[ "${BOX_OUTPUT_FORMAT}" == "json" ]]; then
    service_print_status_json "${status}" "${pid}" "${rendered_path}"
  else
    service_print_status_text "${status}" "${pid}" "${rendered_path}"
  fi
}

supervisor_cmd() {
  local action="${1:-}"
  case "${action}" in
    start) service_start ;;
    stop) service_stop ;;
    restart) service_restart ;;
    reload) service_reload ;;
    status) service_status ;;
    monitor) service_monitor_loop ;;
    warmup) service_warmup_mihomo "${2:-}" ;;
    *)
      printf 'usage: boxctl service <start|stop|restart|reload|status> [--json]\n' >&2
      return 2
      ;;
  esac
}

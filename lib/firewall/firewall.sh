#!/usr/bin/env bash

# shellcheck shell=bash

set -euo pipefail

source "${BOX_LIB_DIR}/firewall/backend_iptables.sh"
source "${BOX_LIB_DIR}/firewall/backend_nft.sh"

firewall_org_dns_mode_configured() {
  box_org_dns_mode_configured
}

firewall_org_dns_mode_active() {
  box_detect_org_dns_mode
}

firewall_org_dns_iface() {
  box_org_dns_status_iface
}

firewall_org_dns_bypass_servers() {
  local configured_mode
  configured_mode="$(firewall_org_dns_mode_configured)"
  case "${configured_mode}" in
    auto|public)
      # Always bypass active uplink DHCP DNS servers so mihomo and probes never
      # self-loop to :1053 after DNS hijack is installed on any SSID/interface.
      box_all_link_dns_servers || true
      ;;
    org)
      box_org_dns_status_servers || true
      ;;
  esac
}

firewall_bool_enabled() {
  case "${1:-}" in
    true|1) return 0 ;;
    *) return 1 ;;
  esac
}

firewall_ipv6_effective_mode() {
  if ! firewall_bool_enabled "${BOX_IPV6_ENABLED:-false}"; then
    printf 'disabled\n'
    return 0
  fi

  if [[ "${BOX_NETWORK_MODE}" == "tun" ]]; then
    printf 'proxied\n'
  else
    printf 'direct\n'
  fi
}

firewall_private_ipv4_cidrs() {
  cat <<'EOF'
0.0.0.0/8
10.0.0.0/8
127.0.0.0/8
169.254.0.0/16
172.16.0.0/12
192.168.0.0/16
224.0.0.0/4
240.0.0.0/4
EOF
}

firewall_load_cn_ipv4_cidrs() {
  local cidr_file="${BOX_BYPASS_CN_FILE:-}"

  firewall_bool_enabled "${BOX_BYPASS_CN_IP:-false}" || return 0

  if [[ -z "${cidr_file}" || ! -f "${cidr_file}" ]]; then
    FW_LAST_ERROR="CN bypass CIDR file missing: ${cidr_file:-unset}"
    return "${E_FIREWALL_APPLY}"
  fi

  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    {
      line = $0
      sub(/[[:space:]]+#.*$/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) {
        print line
      }
    }
  ' "${cidr_file}" | sort -u
}

firewall_state_file() {
  init_runtime_paths
  printf '%s/firewall.state\n' "${BOX_RUN_DIR}"
}

firewall_write_state() {
  local mode="${1:?missing mode}"
  local status="${2:?missing status}"
  local state_file
  state_file="$(firewall_state_file)"
  cat >"${state_file}" <<EOF
mode=${mode}
status=${status}
backend=${BOX_FIREWALL_BACKEND}
dns_hijack_mode=${BOX_DNS_HIJACK_MODE}
dns_coexist_mode=${BOX_DNS_COEXIST_MODE}
route_table=${BOX_ROUTE_TABLE}
route_pref=${BOX_ROUTE_PREF}
fwmark=${BOX_FWMARK}
bypass_private_ip=${BOX_BYPASS_PRIVATE_IP}
bypass_cn_ip=${BOX_BYPASS_CN_IP}
bypass_cn_file=${BOX_BYPASS_CN_FILE}
tailscale_iface=${BOX_TAILSCALE_IFACE}
tailscale_dns_resolver=${BOX_TAILSCALE_DNS_RESOLVER}
tailscale_fwmark=${BOX_TAILSCALE_FWMARK}
tailscale_route_table=${BOX_TAILSCALE_ROUTE_TABLE}
timestamp=$(timestamp_utc)
EOF
}

firewall_read_state_value() {
  local key="${1:?missing key}"
  local state_file
  state_file="$(firewall_state_file)"
  if [[ ! -f "${state_file}" ]]; then
    return 1
  fi
  awk -F= -v k="${key}" '$1==k {print substr($0, index($0, "=")+1); exit}' "${state_file}"
}

firewall_enable_locked() {
  require_root || return 1
  load_config

  case "${BOX_FIREWALL_BACKEND}" in
    iptables)
      if ! backend_iptables_apply_mode "${BOX_NETWORK_MODE}"; then
        log "ERROR" "firewall" "E_FW_APPLY" "firewall apply failed: ${FW_LAST_ERROR:-unknown}"
        return "${E_FIREWALL_APPLY}"
      fi
      ;;
    nftables)
      if ! backend_nft_apply_mode "${BOX_NETWORK_MODE}"; then
        log "ERROR" "firewall" "E_FW_APPLY" "firewall apply failed: ${FW_LAST_ERROR:-unknown}"
        return "${E_FIREWALL_APPLY}"
      fi
      ;;
    *)
      log "ERROR" "firewall" "E_FW_BACKEND" "unsupported firewall backend: ${BOX_FIREWALL_BACKEND}"
      return "${E_FIREWALL_APPLY}"
      ;;
  esac

  firewall_write_state "${BOX_NETWORK_MODE}" "enabled"
  log "INFO" "firewall" "FW_ENABLED" \
    "firewall enabled mode=${BOX_NETWORK_MODE} dns=${BOX_DNS_HIJACK_MODE} backend=${BOX_FIREWALL_BACKEND}"
}

firewall_disable_locked() {
  require_root || return 1
  load_config

  # Disable must be rollback-safe even if the configured backend changed since
  # the last apply. Both cleanup paths are BOX-owned only, so removing both is
  # the safest way to avoid leaked interception state.
  backend_iptables_cleanup
  backend_nft_cleanup

  firewall_write_state "${BOX_NETWORK_MODE}" "disabled"
  log "INFO" "firewall" "FW_DISABLED" "firewall disabled"
}

firewall_enable() {
  with_lock "firewall" 30 firewall_enable_locked
}

firewall_disable() {
  with_lock "firewall" 30 firewall_disable_locked
}

firewall_renew_locked() {
  require_root || return 1
  firewall_disable_locked
  firewall_enable_locked
}

firewall_refresh_dns_bypass_locked() {
  require_root || return 1
  load_config

  if [[ "${BOX_FIREWALL_BACKEND}" == "nftables" ]]; then
    if backend_nft_refresh_dns_bypass; then
      log "INFO" "firewall" "FW_DNS_REFRESHED" \
        "firewall dns bypass refreshed backend=nftables dns=${BOX_DNS_HIJACK_MODE}"
      return 0
    fi
  elif [[ "${BOX_FIREWALL_BACKEND}" == "iptables" ]]; then
    if backend_iptables_refresh_dns_bypass; then
      log "INFO" "firewall" "FW_DNS_REFRESHED" \
        "firewall dns bypass refreshed backend=iptables dns=${BOX_DNS_HIJACK_MODE}"
      return 0
    fi
  fi

  firewall_renew_locked
}

firewall_refresh_dns_bypass() {
  with_lock "firewall" 30 firewall_refresh_dns_bypass_locked
}

firewall_renew() {
  with_lock "firewall" 30 firewall_renew_locked
}

firewall_dry_run() {
  local rc=0
  load_config
  export BOX_FIREWALL_DRY_RUN=1
  case "${BOX_FIREWALL_BACKEND}" in
    iptables) backend_iptables_apply_mode "${BOX_NETWORK_MODE}" || rc=$? ;;
    nftables) backend_nft_apply_mode "${BOX_NETWORK_MODE}" || rc=$? ;;
    *)
      log "ERROR" "firewall" "E_FW_BACKEND" "unsupported firewall backend: ${BOX_FIREWALL_BACKEND}"
      rc="${E_FIREWALL_APPLY}"
      ;;
  esac
  unset BOX_FIREWALL_DRY_RUN
  return "${rc}"
}

firewall_status_diag_defaults() {
  FW_BACKEND_AVAILABLE="false"
  FW_CHAIN_MANGLE="false"
  FW_CHAIN_NAT="false"
  FW_CHAIN_DNS_MANGLE="false"
  FW_CHAIN_DNS_NAT="false"
  FW_ROUTE_RULE="false"
  FW_ROUTE_TABLE_INSTALLED="false"
  FW_CAP_TPROXY="false"
  FW_TAILSCALE_MARK_RULE="false"
  FW_TAILSCALE_TABLE_PRESENT="false"
  FW_TAILSCALE_BYPASS_APPLIED="false"
  FW_CAP_IPV4="false"
  FW_CAP_IPV6="false"
  FW_DRY_RUN_SUPPORTED="true"
  FW_DNS_COEXIST_MODE_ACTIVE="${BOX_DNS_COEXIST_MODE}"
  FW_CAP_DETAILS="backend=${BOX_FIREWALL_BACKEND},available=false"
  FW_LAST_ERROR=""
}

firewall_collect_status() {
  firewall_status_diag_defaults
  case "${BOX_FIREWALL_BACKEND}" in
    iptables) backend_iptables_collect_status ;;
    nftables) backend_nft_collect_status ;;
    *)
      FW_BACKEND_AVAILABLE="false"
      FW_LAST_ERROR="unsupported backend: ${BOX_FIREWALL_BACKEND}"
      ;;
  esac
}

firewall_status_text() {
  local current_status current_mode
  local -a org_dns_servers=() org_dns_suffixes=() org_dns_probe_hosts=()
  current_status="$(firewall_read_state_value "status" || printf 'disabled')"
  current_mode="$(firewall_read_state_value "mode" || printf '%s' "${BOX_NETWORK_MODE}")"
  firewall_collect_status
  mapfile -t org_dns_servers < <(box_org_dns_status_servers || true)
  mapfile -t org_dns_suffixes < <(box_org_dns_status_suffixes || true)
  mapfile -t org_dns_probe_hosts < <(box_org_dns_status_probe_hosts || true)

  printf 'status=%s\n' "${current_status}"
  printf 'mode=%s\n' "${current_mode}"
  printf 'backend=%s\n' "${BOX_FIREWALL_BACKEND}"
  printf 'backend_selected=%s\n' "${BOX_FIREWALL_BACKEND}"
  printf 'backend_available=%s\n' "${FW_BACKEND_AVAILABLE}"
  printf 'dns_hijack_mode=%s\n' "${BOX_DNS_HIJACK_MODE}"
  printf 'dns_enhanced_mode=%s\n' "${BOX_DNS_ENHANCED_MODE}"
  printf 'dns_coexist_mode=%s\n' "${BOX_DNS_COEXIST_MODE}"
  printf 'dns_coexist_mode_active=%s\n' "${FW_DNS_COEXIST_MODE_ACTIVE}"
  printf 'ipv6_enabled=%s\n' "${BOX_IPV6_ENABLED}"
  printf 'ipv6_effective_mode=%s\n' "$(firewall_ipv6_effective_mode)"
  printf 'org_dns_mode_configured=%s\n' "$(firewall_org_dns_mode_configured)"
  printf 'org_dns_mode_active=%s\n' "$(firewall_org_dns_mode_active)"
  printf 'org_dns_iface=%s\n' "$(firewall_org_dns_iface)"
  printf 'org_dns_servers=%s\n' "$(join_by "," "${org_dns_servers[@]}")"
  printf 'org_dns_suffixes=%s\n' "$(join_by "," "${org_dns_suffixes[@]}")"
  printf 'org_dns_probe_hosts=%s\n' "$(join_by "," "${org_dns_probe_hosts[@]}")"
  printf 'bypass_private_ip=%s\n' "${BOX_BYPASS_PRIVATE_IP}"
  printf 'bypass_cn_ip=%s\n' "${BOX_BYPASS_CN_IP}"
  printf 'bypass_cn_file=%s\n' "${BOX_BYPASS_CN_FILE}"
  printf 'tailscale_iface=%s\n' "${BOX_TAILSCALE_IFACE}"
  printf 'tailscale_dns_resolver=%s\n' "${BOX_TAILSCALE_DNS_RESOLVER}"
  printf 'tailscale_fwmark=%s\n' "${BOX_TAILSCALE_FWMARK}"
  printf 'tailscale_route_table=%s\n' "${BOX_TAILSCALE_ROUTE_TABLE}"
  printf 'backend_capabilities=%s\n' "${FW_CAP_DETAILS:-unknown}"
  printf 'cap_ipv4=%s\n' "${FW_CAP_IPV4}"
  printf 'cap_ipv6=%s\n' "${FW_CAP_IPV6}"
  printf 'dry_run_supported=%s\n' "${FW_DRY_RUN_SUPPORTED}"
  printf 'tailscale_bypass_applied=%s\n' "${FW_TAILSCALE_BYPASS_APPLIED}"
  printf 'cap_tproxy=%s\n' "${FW_CAP_TPROXY}"
  printf 'tailscale_mark_rule=%s\n' "${FW_TAILSCALE_MARK_RULE}"
  printf 'tailscale_table_present=%s\n' "${FW_TAILSCALE_TABLE_PRESENT}"
  printf 'chain_mangle=%s\n' "${FW_CHAIN_MANGLE}"
  printf 'chain_nat=%s\n' "${FW_CHAIN_NAT}"
  printf 'chain_dns_mangle=%s\n' "${FW_CHAIN_DNS_MANGLE}"
  printf 'chain_dns_nat=%s\n' "${FW_CHAIN_DNS_NAT}"
  printf 'route_rule=%s\n' "${FW_ROUTE_RULE}"
  printf 'route_table_installed=%s\n' "${FW_ROUTE_TABLE_INSTALLED}"
  printf 'last_error=%s\n' "${FW_LAST_ERROR:-}"
}

firewall_status_json() {
  local current_status current_mode
  local fields
  local error_part=""
  local -a org_dns_servers=() org_dns_suffixes=() org_dns_probe_hosts=()
  current_status="$(firewall_read_state_value "status" || printf 'disabled')"
  current_mode="$(firewall_read_state_value "mode" || printf '%s' "${BOX_NETWORK_MODE}")"
  firewall_collect_status
  mapfile -t org_dns_servers < <(box_org_dns_status_servers || true)
  mapfile -t org_dns_suffixes < <(box_org_dns_status_suffixes || true)
  mapfile -t org_dns_probe_hosts < <(box_org_dns_status_probe_hosts || true)

  fields=(
    "$(json_pair "status" "${current_status}")"
    "$(json_pair "mode" "${current_mode}")"
    "$(json_pair "backend" "${BOX_FIREWALL_BACKEND}")"
    "$(json_pair "backend_selected" "${BOX_FIREWALL_BACKEND}")"
    "$(json_pair "dns_hijack_mode" "${BOX_DNS_HIJACK_MODE}")"
    "$(json_pair "dns_enhanced_mode" "${BOX_DNS_ENHANCED_MODE}")"
    "$(json_pair "dns_coexist_mode" "${BOX_DNS_COEXIST_MODE}")"
    "$(json_pair "dns_coexist_mode_active" "${FW_DNS_COEXIST_MODE_ACTIVE}")"
    "$(json_bool_pair "ipv6_enabled" "${BOX_IPV6_ENABLED}")"
    "$(json_pair "ipv6_effective_mode" "$(firewall_ipv6_effective_mode)")"
    "$(json_pair "org_dns_mode_configured" "$(firewall_org_dns_mode_configured)")"
    "$(json_pair "org_dns_mode_active" "$(firewall_org_dns_mode_active)")"
    "$(json_pair "org_dns_iface" "$(firewall_org_dns_iface)")"
    "$(json_array_pair "org_dns_servers" "${org_dns_servers[@]}")"
    "$(json_array_pair "org_dns_suffixes" "${org_dns_suffixes[@]}")"
    "$(json_array_pair "org_dns_probe_hosts" "${org_dns_probe_hosts[@]}")"
    "$(json_bool_pair "bypass_private_ip" "${BOX_BYPASS_PRIVATE_IP}")"
    "$(json_bool_pair "bypass_cn_ip" "${BOX_BYPASS_CN_IP}")"
    "$(json_pair "bypass_cn_file" "${BOX_BYPASS_CN_FILE}")"
    "$(json_pair "tailscale_iface" "${BOX_TAILSCALE_IFACE}")"
    "$(json_pair "tailscale_dns_resolver" "${BOX_TAILSCALE_DNS_RESOLVER}")"
    "$(json_pair "tailscale_fwmark" "${BOX_TAILSCALE_FWMARK}")"
    "$(json_pair "tailscale_route_table" "${BOX_TAILSCALE_ROUTE_TABLE}")"
    "$(json_pair "backend_capabilities" "${FW_CAP_DETAILS:-unknown}")"
    "$(json_pair "last_error" "${FW_LAST_ERROR:-}")"
    "$(json_bool_pair "backend_available" "${FW_BACKEND_AVAILABLE}")"
    "$(json_bool_pair "cap_tproxy" "${FW_CAP_TPROXY}")"
    "$(json_bool_pair "cap_ipv4" "${FW_CAP_IPV4}")"
    "$(json_bool_pair "cap_ipv6" "${FW_CAP_IPV6}")"
    "$(json_bool_pair "dry_run_supported" "${FW_DRY_RUN_SUPPORTED}")"
    "$(json_bool_pair "tailscale_bypass_applied" "${FW_TAILSCALE_BYPASS_APPLIED}")"
    "$(json_bool_pair "tailscale_mark_rule" "${FW_TAILSCALE_MARK_RULE}")"
    "$(json_bool_pair "tailscale_table_present" "${FW_TAILSCALE_TABLE_PRESENT}")"
    "$(json_bool_pair "chain_mangle" "${FW_CHAIN_MANGLE}")"
    "$(json_bool_pair "chain_nat" "${FW_CHAIN_NAT}")"
    "$(json_bool_pair "chain_dns_mangle" "${FW_CHAIN_DNS_MANGLE}")"
    "$(json_bool_pair "chain_dns_nat" "${FW_CHAIN_DNS_NAT}")"
    "$(json_bool_pair "route_rule" "${FW_ROUTE_RULE}")"
    "$(json_bool_pair "route_table_installed" "${FW_ROUTE_TABLE_INSTALLED}")"
  )

  if [[ -n "${FW_LAST_ERROR:-}" ]]; then
    error_part=",$(json_pair "error" "${FW_LAST_ERROR}")"
  fi

  local IFS=,
  printf '{%s%s}\n' "${fields[*]}" "${error_part}"
}

firewall_status() {
  load_config
  if [[ "${BOX_OUTPUT_FORMAT}" == "json" ]]; then
    firewall_status_json
  else
    firewall_status_text
  fi
}

firewall_cmd() {
  local action="${1:-}"
  case "${action}" in
    enable) firewall_enable ;;
    disable) firewall_disable ;;
    renew) firewall_renew ;;
    refresh-dns) firewall_refresh_dns_bypass ;;
    dry-run) firewall_dry_run ;;
    status) firewall_status ;;
    *)
      printf 'usage: boxctl firewall <enable|disable|renew|refresh-dns|status|dry-run> [--json]\n' >&2
      return 2
      ;;
  esac
}

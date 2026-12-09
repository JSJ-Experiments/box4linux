#!/usr/bin/env bash

# shellcheck shell=bash

set -euo pipefail

bool_literal() {
  case "${1:-}" in
    true|1) printf 'true\n' ;;
    *) printf 'false\n' ;;
  esac
}

yaml_set_scalar() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  local value="${3:?missing value}"

  if grep -Eq "^${key}:" "${file}"; then
    sed -i -E "s|^${key}:.*$|${key}: ${value}|" "${file}"
  else
    printf '%s: %s\n' "${key}" "${value}" >>"${file}"
  fi
}

yaml_set_scalar_if_missing() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  local value="${3:?missing value}"

  if ! grep -Eq "^${key}:" "${file}"; then
    printf '%s: %s\n' "${key}" "${value}" >>"${file}"
  fi
}

yaml_set_section_scalar() {
  local file="${1:?missing file}"
  local section="${2:?missing section}"
  local key="${3:?missing key}"
  local value="${4:?missing value}"
  local tmp_file
  tmp_file="$(mktemp)"

  awk -v section="${section}" -v key="${key}" -v value="${value}" '
    function print_key() {
      print "  " key ": " value
    }

    BEGIN {
      section_seen = 0
      in_section = 0
      key_seen = 0
    }

    {
      line = $0

      if (line ~ ("^" section ":[[:space:]]*$")) {
        if (in_section && !key_seen) {
          print_key()
          key_seen = 1
        }
        section_seen = 1
        in_section = 1
        key_seen = 0
        print line
        next
      }

      if (in_section && line ~ /^[^[:space:]#][^:]*:[[:space:]]*$/) {
        if (!key_seen) {
          print_key()
          key_seen = 1
        }
        in_section = 0
      }

      if (in_section && line ~ ("^  " key ":[[:space:]]*")) {
        print_key()
        key_seen = 1
        next
      }

      print line
    }

    END {
      if (in_section && !key_seen) {
        print_key()
      } else if (!section_seen) {
        print section ":"
        print_key()
      }
    }
  ' "${file}" >"${tmp_file}"

  mv "${tmp_file}" "${file}"
}

yaml_mihomo_ensure_dns_fake_ip_filter_item() {
  local file="${1:?missing file}"
  local item="${2:?missing item}"
  local tmp_file
  tmp_file="$(mktemp)"

  awk -v item="${item}" '
    function print_item() {
      print "    - \"" item "\""
    }

    function normalized_list_value(line, value) {
      value = line
      sub(/^[[:space:]]*-[[:space:]]*/, "", value)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      gsub(/^"/, "", value)
      gsub(/"$/, "", value)
      gsub(/^'\''/, "", value)
      gsub(/'\''$/, "", value)
      return value
    }

    BEGIN {
      saw_dns = 0
      in_dns = 0
      in_filter = 0
      have_item = 0
      inserted = 0
    }

    {
      line = $0

      if (line ~ /^dns:[[:space:]]*$/) {
        saw_dns = 1
        in_dns = 1
        in_filter = 0
        print line
        next
      }

      if (in_dns && line ~ /^[^[:space:]#][^:]*:[[:space:]]*$/) {
        if (!have_item && !inserted) {
          if (!in_filter) {
            print "  fake-ip-filter:"
          }
          print_item()
          inserted = 1
        }
        in_dns = 0
        in_filter = 0
      }

      if (in_dns && line ~ /^  fake-ip-filter:[[:space:]]*$/) {
        in_filter = 1
        print line
        next
      }

      if (in_dns && in_filter) {
        if (line ~ /^    -[[:space:]]*/) {
          if (normalized_list_value(line) == item) {
            have_item = 1
          }
          print line
          next
        }

        if (!have_item && !inserted) {
          print_item()
          inserted = 1
        }
        in_filter = 0
      }

      print line
    }

    END {
      if (in_dns && in_filter && !have_item && !inserted) {
        print_item()
        inserted = 1
      } else if (in_dns && !have_item && !inserted) {
        print "  fake-ip-filter:"
        print_item()
        inserted = 1
      } else if (!saw_dns) {
        print "dns:"
        print "  fake-ip-filter:"
        print_item()
      }
    }
  ' "${file}" >"${tmp_file}"

  mv "${tmp_file}" "${file}"
}

yaml_mihomo_set_dns_server_list() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  shift 2 || true
  local tmp_file
  tmp_file="$(mktemp)"

  awk -v key="${key}" -v servers="$*" '
    function print_block() {
      local_count = split(servers, entries, " ")
      print "  " key ":"
      for (i = 1; i <= local_count; i++) {
        if (entries[i] != "") {
          print "    - " entries[i]
        }
      }
    }

    BEGIN {
      saw_dns = 0
      in_dns = 0
      replaced = 0
      skipping = 0
    }

    {
      line = $0

      if (line ~ /^dns:[[:space:]]*$/) {
        saw_dns = 1
        in_dns = 1
        print line
        next
      }

      if (in_dns && line ~ /^[^[:space:]#][^:]*:[[:space:]]*$/) {
        if (!replaced) {
          print_block()
          replaced = 1
        }
        in_dns = 0
      }

      if (in_dns && line == ("  " key ":")) {
        if (!replaced) {
          print_block()
          replaced = 1
        }
        skipping = 1
        next
      }

      if (in_dns && skipping) {
        if (line ~ /^    - /) {
          next
        }
        skipping = 0
      }

      print line
    }

    END {
      if (in_dns && !replaced) {
        print_block()
      } else if (!saw_dns) {
        print "dns:"
        print_block()
      }
    }
  ' "${file}" >"${tmp_file}"

  mv "${tmp_file}" "${file}"
}

yaml_mihomo_set_dns_policy_servers() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  local anchor_key="${3:-}"
  shift 3 || true
  local tmp_file
  tmp_file="$(mktemp)"

  awk -v key="${key}" -v anchor_key="${anchor_key}" -v servers="$*" '
    function print_block() {
      local_count = split(servers, entries, " ")
      print "    \"" key "\":"
      for (i = 1; i <= local_count; i++) {
        if (entries[i] != "") {
          print "      - " entries[i]
        }
      }
    }

    function extract_policy_key(line, k) {
      if (line !~ /^    [^[:space:]#].*:[[:space:]]*$/) {
        return ""
      }
      k = line
      sub(/^    /, "", k)
      sub(/:[[:space:]]*$/, "", k)
      if ((k ~ /^".*"$/) || (k ~ /^'\''.*'\''$/)) {
        k = substr(k, 2, length(k) - 2)
      }
      return k
    }

    BEGIN {
      saw_dns = 0
      in_dns = 0
      in_policy = 0
      replaced = 0
      skipping = 0
      saw_policy = 0
    }

    {
      line = $0

      if (line ~ /^dns:[[:space:]]*$/) {
        saw_dns = 1
        in_dns = 1
        print line
        next
      }

      if (in_dns && line ~ /^[^[:space:]#][^:]*:[[:space:]]*$/) {
        if (!saw_policy && !replaced) {
          print "  nameserver-policy:"
          print_block()
          saw_policy = 1
          replaced = 1
        }
        in_dns = 0
      }

      if (line ~ /^  nameserver-policy:[[:space:]]*$/) {
        saw_policy = 1
        in_policy = 1
        print line
        next
      }

      if (in_policy && line ~ /^  [^[:space:]][^:]*:[[:space:]]*$/) {
        if (!replaced) {
          print_block()
          replaced = 1
        }
        in_policy = 0
      }

      if (in_policy && skipping) {
        if (line ~ /^      - /) {
          next
        }
        skipping = 0
      }

      current_key = in_policy ? extract_policy_key(line) : ""

      if (in_policy && current_key == key) {
        if (!replaced) {
          print_block()
          replaced = 1
        }
        skipping = 1
        next
      }

      if (in_policy && !replaced && anchor_key != "" && current_key == anchor_key) {
        print_block()
        replaced = 1
      }

      print line
    }

    END {
      if (in_policy && !replaced) {
        print_block()
      } else if (!saw_policy) {
        if (!saw_dns) {
          print "dns:"
        }
        print "  nameserver-policy:"
        print_block()
      }
    }
  ' "${file}" >"${tmp_file}"

  mv "${tmp_file}" "${file}"
}

yaml_mihomo_delete_dns_policy_key() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  local tmp_file
  tmp_file="$(mktemp)"

  awk -v key="${key}" '
    function extract_policy_key(line, k) {
      if (line !~ /^    [^[:space:]#].*:[[:space:]]*$/) {
        return ""
      }
      k = line
      sub(/^    /, "", k)
      sub(/:[[:space:]]*$/, "", k)
      if ((k ~ /^".*"$/) || (k ~ /^'\''.*'\''$/)) {
        k = substr(k, 2, length(k) - 2)
      }
      return k
    }

    BEGIN {
      in_policy = 0
      skipping = 0
    }

    {
      line = $0

      if (line ~ /^  nameserver-policy:[[:space:]]*$/) {
        in_policy = 1
        print line
        next
      }

      if (in_policy && line ~ /^  [^[:space:]][^:]*:[[:space:]]*$/) {
        in_policy = 0
      }

      if (in_policy && skipping) {
        if (line ~ /^      - /) {
          next
        }
        skipping = 0
      }

      if (in_policy && extract_policy_key(line) == key) {
        skipping = 1
        next
      }

      print line
    }
  ' "${file}" >"${tmp_file}"

  mv "${tmp_file}" "${file}"
}

yaml_mihomo_get_dns_policy_servers() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  awk -v key="${key}" '
    function extract_policy_key(line, k) {
      if (line !~ /^    [^[:space:]#].*:[[:space:]]*$/) return ""
      k = line
      sub(/^    /, "", k)
      sub(/:[[:space:]]*$/, "", k)
      if ((k ~ /^".*"$/) || (k ~ /^'\''.*'\''$/)) {
        k = substr(k, 2, length(k) - 2)
      }
      return k
    }
    BEGIN { in_policy = 0; in_key = 0 }
    /^  nameserver-policy:[[:space:]]*$/ { in_policy = 1; next }
    in_policy && /^  [^[:space:]][^:]*:[[:space:]]*$/ { in_policy = 0; in_key = 0 }
    in_policy {
      if ($0 ~ /^    [^[:space:]#].*:[[:space:]]*$/) {
        in_key = (extract_policy_key($0) == key)
        next
      }
      if (in_key && $0 ~ /^      -[[:space:]]*/) {
        val = $0
        sub(/^      -[[:space:]]*/, "", val)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
        print val
      }
    }
  ' "${file}"
}

yaml_mihomo_get_dns_server_list() {
  local file="${1:?missing file}"
  local key="${2:?missing key}"
  awk -v key="${key}" '
    BEGIN { in_dns = 0; in_key = 0 }
    /^dns:[[:space:]]*$/ { in_dns = 1; next }
    in_dns && /^[^[:space:]#][^:]*:[[:space:]]*$/ { in_dns = 0; in_key = 0 }
    in_dns {
      if ($0 == ("  " key ":")) { in_key = 1; next }
      if ($0 ~ /^  [^[:space:]][^:]*:[[:space:]]*$/) { in_key = 0 }
      if (in_key && $0 ~ /^    -[[:space:]]*/) {
        val = $0
        sub(/^    -[[:space:]]*/, "", val)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
        print val
      }
    }
  ' "${file}"
}

mihomo_append_unique_items() {
  local -n _target_arr="${1}"
  shift || true
  local item existing found
  for item in "$@"; do
    [[ -n "${item}" ]] || continue
    found=0
    for existing in "${_target_arr[@]}"; do
      if [[ "${existing}" == "${item}" ]]; then
        found=1
        break
      fi
    done
    if [[ "${found}" -eq 0 ]]; then
      _target_arr+=("${item}")
    fi
  done
}

mihomo_nm_connectivity_hosts() {
  local conf_file uri host
  for conf_file in /etc/NetworkManager/conf.d/*.conf /usr/lib/NetworkManager/conf.d/*.conf; do
    [[ -r "${conf_file}" ]] || continue
    while IFS= read -r uri; do
      [[ -n "${uri}" ]] || continue
      host="${uri#http://}"
      host="${host#https://}"
      host="${host%%/*}"
      host="${host%%:*}"
      [[ -n "${host}" ]] && printf '%s\n' "${host}"
    done < <(awk -F= '/^[[:space:]]*uri[[:space:]]*=/ { val=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", val); print val }' "${conf_file}" 2>/dev/null || true)
  done
}

mihomo_active_default_iface() {
  box_active_default_iface
}

mihomo_active_link_dns_servers() {
  box_active_link_dns_servers "${1:-}"
}

mihomo_probe_host_via_dns() {
  box_probe_host_via_dns "${1:-}" "${2:-}"
}

mihomo_detect_campus_dns_mode() {
  box_detect_org_dns_mode
}

mihomo_collect_org_dns_servers() {
  local primary_iface="${1:-}"
  local required_score score iface
  local -a servers=() iface_servers=() candidate_ifaces=()

  required_score="$(box_org_dns_probe_count)"
  if [[ -n "${primary_iface}" ]]; then
    mapfile -t iface_servers < <(box_org_dns_working_servers_for_iface "${primary_iface}" || true)
    mihomo_append_unique_items servers "${iface_servers[@]}"
  fi

  mapfile -t candidate_ifaces < <(box_dns_link_ifaces || true)
  for iface in "${candidate_ifaces[@]}"; do
    [[ -n "${iface}" && "${iface}" != "${primary_iface}" ]] || continue
    if [[ "${required_score}" -gt 0 ]]; then
      score="$(box_org_dns_probe_score_for_iface "${iface}")"
      [[ "${score}" -eq "${required_score}" ]] || continue
    fi
    mapfile -t iface_servers < <(box_org_dns_working_servers_for_iface "${iface}" || true)
    mihomo_append_unique_items servers "${iface_servers[@]}"
  done

  printf '%s\n' "${servers[@]}"
}

mutator_mihomo_apply_campus_dns_policy() {
  local rendered_file="${1:?missing rendered file}"
  local active_mode configured_mode suffix_policy iface external_ok="1"
  local -a suffix_dns_servers=() org_dns_servers=() working_link_dns=()
  active_mode="$(mihomo_detect_campus_dns_mode)"
  configured_mode="$(box_org_dns_mode_configured)"
  suffix_policy="$(normalize_org_dns_suffix_policy "${BOX_CAMPUS_DNS_SUFFIX_POLICY}")"

  if [[ "${#BOX_CAMPUS_DNS_SUFFIXES[@]}" -eq 0 ]]; then
    return 0
  fi

  if ! box_external_dns_reachable; then
    external_ok="0"
  fi
  mapfile -t working_link_dns < <(box_working_link_dns_servers || true)

  if [[ "${active_mode}" == "org" ]]; then
    iface="$(box_org_dns_status_iface || true)"
    mapfile -t org_dns_servers < <(mihomo_collect_org_dns_servers "${iface}" || true)
  fi

  case "${suffix_policy}" in
    org_only)
      suffix_dns_servers=("${org_dns_servers[@]}")
      ;;
    best_match)
      if [[ "${active_mode}" == "org" ]]; then
        suffix_dns_servers=("${org_dns_servers[@]}")
      elif [[ "${configured_mode}" != "public" ]]; then
        iface="$(box_best_org_dns_candidate_iface || true)"
        if [[ -n "${iface}" ]]; then
          mapfile -t suffix_dns_servers < <(box_org_dns_working_servers_for_iface "${iface}" || true)
        fi
      fi
      ;;
  esac

  local suffix
  if [[ "${#suffix_dns_servers[@]}" -gt 0 ]]; then
    for suffix in "${BOX_CAMPUS_DNS_SUFFIXES[@]}"; do
      [[ -n "${suffix}" ]] || continue
      yaml_mihomo_set_dns_policy_servers "${rendered_file}" "${suffix}" "" "${suffix_dns_servers[@]}"
    done
  else
    for suffix in "${BOX_CAMPUS_DNS_SUFFIXES[@]}"; do
      [[ -n "${suffix}" ]] || continue
      yaml_mihomo_delete_dns_policy_key "${rendered_file}" "${suffix}"
    done
  fi

  # Sanitize broader +.edu.cn profile policy only if it hardcodes unreachable private
  # RFC1918 resolvers while off-campus, or when external DoH is blocked.
  if grep -Eq '^    ["'\'']?\+\.edu\.cn["'\'']?:[[:space:]]*$' "${rendered_file}"; then
    if [[ "${external_ok}" == "0" && "${#working_link_dns[@]}" -gt 0 ]]; then
      yaml_mihomo_set_dns_policy_servers "${rendered_file}" "+.edu.cn" "" "${working_link_dns[@]}"
    elif [[ "${active_mode}" == "public" ]]; then
      local -a edu_entries=()
      local entry has_private_only=0 has_doh=0
      mapfile -t edu_entries < <(yaml_mihomo_get_dns_policy_servers "${rendered_file}" "+.edu.cn" || true)
      for entry in "${edu_entries[@]}"; do
        if box_is_private_ipv4 "${entry}"; then
          has_private_only=1
        elif [[ "${entry}" == https://* || "${entry}" == tls://* ]]; then
          has_doh=1
        fi
      done
      if [[ "${has_private_only}" -eq 1 && "${has_doh}" -eq 0 && "${#BOX_CAMPUS_DNS_PUBLIC_SERVERS[@]}" -gt 0 ]]; then
        yaml_mihomo_set_dns_policy_servers "${rendered_file}" "+.edu.cn" "" "${BOX_CAMPUS_DNS_PUBLIC_SERVERS[@]}"
      fi
    fi
  fi
}

mutator_mihomo_render_overlay() {
  local source_file="${1:?missing source file}"
  local rendered_file="${2:?missing rendered file}"
  local host external_ok="1"
  local -a working_link_dns=() default_nameservers=() proxy_ns=() merged_proxy_ns=() nm_hosts=()

  if [[ -f "${source_file}" ]]; then
    cp -f "${source_file}" "${rendered_file}"
  else
    cat >"${rendered_file}" <<EOF
# generated by boxctl
mode: rule
proxies: []
proxy-groups: []
rules:
  - MATCH,DIRECT
EOF
  fi

  yaml_set_scalar_if_missing "${rendered_file}" "mixed-port" "7890"
  yaml_set_scalar "${rendered_file}" "redir-port" "${BOX_REDIR_PORT}"
  yaml_set_scalar "${rendered_file}" "tproxy-port" "${BOX_TPROXY_PORT}"
  yaml_set_scalar "${rendered_file}" "allow-lan" "true"
  yaml_set_scalar "${rendered_file}" "ipv6" "$(bool_literal "${BOX_IPV6_ENABLED}")"
  yaml_set_scalar "${rendered_file}" "routing-mark" "${BOX_MIHOMO_ROUTING_MARK:-255}"
  yaml_set_scalar_if_missing "${rendered_file}" "external-controller" "\"127.0.0.1:9090\""
  yaml_set_scalar_if_missing "${rendered_file}" "external-ui" "\"./dashboard\""
  yaml_set_scalar_if_missing "${rendered_file}" "external-ui-url" "\"https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip\""
  yaml_set_section_scalar "${rendered_file}" "dns" "ipv6" "$(bool_literal "${BOX_IPV6_ENABLED}")"
  yaml_set_section_scalar "${rendered_file}" "dns" "enhanced-mode" "${BOX_DNS_ENHANCED_MODE}"
  if [[ "${BOX_DNS_ENHANCED_MODE}" == "fake-ip" && "$(bool_literal "${BOX_IPV6_ENABLED}")" == "true" ]]; then
    yaml_set_section_scalar "${rendered_file}" "dns" "fake-ip-range6" "\"fc00::/18\""
  fi

  if [[ "${BOX_NETWORK_MODE}" == "tun" ]]; then
    yaml_set_section_scalar "${rendered_file}" "tun" "enable" "true"
    yaml_set_section_scalar "${rendered_file}" "tun" "auto-route" "true"
    yaml_set_section_scalar "${rendered_file}" "tun" "auto-redirect" "true"
    yaml_set_section_scalar "${rendered_file}" "tun" "strict-route" "true"
  else
    yaml_set_section_scalar "${rendered_file}" "tun" "enable" "false"
    yaml_set_section_scalar "${rendered_file}" "tun" "auto-route" "false"
    yaml_set_section_scalar "${rendered_file}" "tun" "auto-redirect" "false"
    yaml_set_section_scalar "${rendered_file}" "tun" "strict-route" "false"
  fi

  if [[ "${BOX_DNS_ENHANCED_MODE}" == "fake-ip" ]]; then
    if [[ "${BOX_DNS_COEXIST_MODE}" == "preserve_tailnet" ]]; then
      yaml_mihomo_ensure_dns_fake_ip_filter_item "${rendered_file}" "+.tailscale.com"
      yaml_mihomo_ensure_dns_fake_ip_filter_item "${rendered_file}" "+.ts.net"
    fi
    if [[ "${BOX_SKIP_NM_FAKEIP_FILTER:-0}" != "1" ]]; then
      mapfile -t nm_hosts < <(mihomo_nm_connectivity_hosts || true)
      for host in "${nm_hosts[@]}"; do
        [[ -n "${host}" ]] && yaml_mihomo_ensure_dns_fake_ip_filter_item "${rendered_file}" "${host}"
      done
    fi
  fi

  mapfile -t working_link_dns < <(box_working_link_dns_servers || true)
  if ! box_external_dns_reachable; then
    external_ok="0"
  fi

  if [[ "${#working_link_dns[@]}" -gt 0 ]]; then
    if [[ "${external_ok}" == "0" ]]; then
      default_nameservers=("${working_link_dns[@]}")
      if grep -Eq '^  proxy-server-nameserver:[[:space:]]*$' "${rendered_file}"; then
        yaml_mihomo_set_dns_server_list "${rendered_file}" "proxy-server-nameserver" "${working_link_dns[@]}"
      fi
      if grep -Eq '^  nameserver:[[:space:]]*$' "${rendered_file}"; then
        yaml_mihomo_set_dns_server_list "${rendered_file}" "nameserver" "${working_link_dns[@]}"
      fi
      if grep -Eq '^    ["'\'']?rule-set:cn_domain["'\'']?:[[:space:]]*$' "${rendered_file}"; then
        yaml_mihomo_set_dns_policy_servers "${rendered_file}" "rule-set:cn_domain" "" "${working_link_dns[@]}"
      fi
    else
      mihomo_append_unique_items default_nameservers "${working_link_dns[@]}" 223.5.5.5 119.29.29.29 8.8.8.8 1.1.1.1
      if grep -Eq '^  proxy-server-nameserver:[[:space:]]*$' "${rendered_file}"; then
        mapfile -t proxy_ns < <(yaml_mihomo_get_dns_server_list "${rendered_file}" "proxy-server-nameserver" || true)
        mihomo_append_unique_items merged_proxy_ns "${proxy_ns[@]}" "${working_link_dns[@]}"
        if [[ "${#merged_proxy_ns[@]}" -gt 0 ]]; then
          yaml_mihomo_set_dns_server_list "${rendered_file}" "proxy-server-nameserver" "${merged_proxy_ns[@]}"
        fi
      fi
    fi
    yaml_mihomo_set_dns_server_list "${rendered_file}" "default-nameserver" "${default_nameservers[@]}"
  fi

  mutator_mihomo_apply_campus_dns_policy "${rendered_file}"

  {
    printf '# box overlay (runtime only)\n'
    printf '# network_mode=%s\n' "${BOX_NETWORK_MODE}"
    printf '# dns_hijack_mode=%s dns_enhanced_mode=%s dns_port=%s\n' "${BOX_DNS_HIJACK_MODE}" "${BOX_DNS_ENHANCED_MODE}" "${BOX_DNS_PORT}"
    printf '# ipv6_enabled=%s\n' "$(bool_literal "${BOX_IPV6_ENABLED}")"
  } >>"${rendered_file}"
}

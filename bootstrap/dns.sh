#!/usr/bin/env bash

require_unbound_vars() {
  local var
  for var in PROVIDER_BOX_FQDN CA_FQDN DEPOT_FQDN KEYCLOAK_FQDN NETBOX_FQDN S3_FQDN SFTP_FQDN SYSLOG_FQDN; do
    [[ -n "${!var:-}" ]] || fail "Missing required variable: $var"
  done

  validate_var_fqdn "${PROVIDER_BOX_FQDN}"
  validate_var_fqdn "${CA_FQDN}"
  validate_var_fqdn "${DEPOT_FQDN}"
  validate_var_fqdn "${KEYCLOAK_FQDN}"
  validate_var_fqdn "${NETBOX_FQDN}"
  validate_var_fqdn "${S3_FQDN}"
  validate_var_fqdn "${SFTP_FQDN}"
  validate_var_fqdn "${SYSLOG_FQDN}"
}

require_unbound_mode() {
  UNBOUND_MODE="${UNBOUND_MODE-standalone}"
  case "${UNBOUND_MODE}" in
    standalone)
      UNBOUND_PORT="${UNBOUND_PORT-53}"
      [[ "${UNBOUND_PORT}" == 53 ]] || fail "Standalone Unbound requires UNBOUND_PORT=53."
      require_allow_net_vars
      UNBOUND_INTERFACE="0.0.0.0"
      UNBOUND_ACCESS_CONTROL="    access-control: ${ALLOW_NET_1} allow
    access-control: ${ALLOW_NET_2} allow
    access-control: ${ALLOW_NET_3} allow"
      ;;
    backend)
      if [[ ! "${UNBOUND_PORT:-}" =~ ^[1-9][0-9]{0,4}$ ]] || ! validate_port "${UNBOUND_PORT}"; then
        fail "Backend Unbound requires UNBOUND_PORT between 1 and 65535."
      fi
      UNBOUND_INTERFACE="127.0.0.1"
      UNBOUND_ACCESS_CONTROL=""
      ;;
    *)
      fail "UNBOUND_MODE must be standalone or backend."
      ;;
  esac
  export UNBOUND_INTERFACE UNBOUND_PORT UNBOUND_ACCESS_CONTROL
}

check_unbound_resolvconf() (
  local RESOLVCONF=true
  # Debian's Unbound helper can register its listener with a native resolvconf.
  if [[ -x /usr/sbin/resolvconf && "$(readlink -f /usr/sbin/resolvconf)" != */resolvectl ]]; then
    if [[ -f /etc/default/unbound ]]; then
      # shellcheck disable=SC1091
      source /etc/default/unbound
    fi
    case "${RESOLVCONF}" in
      false|0|no) ;;
      *) fail "Set RESOLVCONF=false in /etc/default/unbound before deploying backend Unbound with resolvconf." ;;
    esac
  fi
)

apply_unbound_config() (
  local config_dir="$1" resolv_conf="$2"
  local staged_dir staged_resolv="" config ptr
  local config_changed=0 restart_attempted=0 unbound_active=0 resolved_stopped=0 committed=0

  # Called by the EXIT trap.
  # shellcheck disable=SC2317
  finish_unbound_config() {
    local preserve_backup=0

    if [[ "${committed}" -eq 0 ]]; then
      if [[ "${config_changed}" -eq 1 ]]; then
        rm -f -- "${config_dir}/provider-box.conf"
        for config in provider-box.conf sddc.conf; do
          if [[ -e "${staged_dir}/${config}" || -L "${staged_dir}/${config}" ]]; then
            mv -fT -- "${staged_dir}/${config}" "${config_dir}/${config}" || {
              echo "Error: could not restore ${config}; backup retained in ${staged_dir}." >&2
              preserve_backup=1
            }
          fi
        done
      fi
      if [[ "${restart_attempted}" -eq 1 ]]; then
        if [[ "${unbound_active}" -eq 1 ]]; then
          systemctl restart unbound || echo "Error: could not restart the previous Unbound configuration." >&2
        else
          systemctl stop unbound || echo "Error: could not stop Unbound during resolver recovery." >&2
        fi
      fi
      if [[ "${resolved_stopped}" -eq 1 ]]; then
        systemctl start systemd-resolved || echo "Error: could not restore systemd-resolved." >&2
      fi
    fi
    [[ -z "${staged_resolv}" ]] || rm -f -- "${staged_resolv}"
    [[ "${preserve_backup}" -eq 1 ]] || rm -rf -- "${staged_dir}"
  }

  staged_dir="$(mktemp -d "${config_dir}/.provider-box.XXXXXX")"
  trap finish_unbound_config EXIT

  render_template "${TEMPLATE_DIR}/unbound.conf.tpl" "${staged_dir}/candidate.conf"
  for config in provider-box.conf sddc.conf; do
    if [[ -e "${config_dir}/${config}" || -L "${config_dir}/${config}" ]]; then
      cp -a -- "${config_dir}/${config}" "${staged_dir}/${config}"
    fi
  done
  if [[ "${UNBOUND_MODE}" == standalone ]]; then
    staged_resolv="$(mktemp "${resolv_conf}.XXXXXX")"
    printf 'nameserver 127.0.0.1\nsearch %s\n' "${SEARCH_DOMAIN}" > "${staged_resolv}"
    chmod 0644 "${staged_resolv}"
  fi

  config_changed=1
  mv -fT -- "${staged_dir}/candidate.conf" "${config_dir}/provider-box.conf"
  rm -f -- "${config_dir}/sddc.conf"
  unbound-checkconf
  if [[ "${UNBOUND_MODE}" == backend ]]; then
    [[ "$(unbound-checkconf -o interface)" == "${UNBOUND_INTERFACE}" &&
       "$(unbound-checkconf -o port)" == "${UNBOUND_PORT}" ]] || \
      fail "Backend Unbound must listen only on ${UNBOUND_INTERFACE}:${UNBOUND_PORT}. Check other Unbound configuration files for interface or port directives."
  fi

  if systemctl is-active --quiet unbound; then
    unbound_active=1
  fi
  if [[ "${UNBOUND_MODE}" == standalone ]] && systemctl is-active --quiet systemd-resolved; then
    resolved_stopped=1
    systemctl stop systemd-resolved
  fi
  restart_attempted=1
  systemctl restart unbound
  [[ "$(dig @127.0.0.1 -p "${UNBOUND_PORT}" +short +time=2 +tries=1 "${PROVIDER_BOX_FQDN}." A)" == "${HOST_IPV4}" ]] || \
    fail "Unbound on 127.0.0.1:${UNBOUND_PORT} did not resolve ${PROVIDER_BOX_FQDN} to ${HOST_IPV4}."
  ptr="$(dig @127.0.0.1 -p "${UNBOUND_PORT}" +short +time=2 +tries=1 -x "${HOST_IPV4}")"
  [[ "${ptr,,}" == "${PROVIDER_BOX_FQDN,,}." ]] || \
    fail "Unbound did not return the canonical PTR for ${HOST_IPV4}."
  systemctl enable unbound
  if [[ "${UNBOUND_MODE}" == standalone ]]; then
    mv -fT -- "${staged_resolv}" "${resolv_conf}"
  fi
  committed=1
  if [[ "${UNBOUND_MODE}" == standalone ]] && systemctl is-enabled --quiet systemd-resolved 2>/dev/null; then
    systemctl disable systemd-resolved || echo "Warning: could not disable systemd-resolved." >&2
  fi
)

do_unbound() {
  require_unbound_vars
  validate_records_file
  if [[ "${UNBOUND_MODE}" == backend ]]; then
    check_unbound_resolvconf
  fi
  common_pkgs
  unbound_pkgs
  build_provider_box_dns_block
  build_dns_record_block
  require_command unbound-checkconf
  apply_unbound_config /etc/unbound/unbound.conf.d /etc/resolv.conf
  if [[ "${UNBOUND_MODE}" == standalone ]]; then
    ufw allow 53/tcp || true
    ufw allow 53/udp || true
  fi
}

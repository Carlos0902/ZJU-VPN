#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "${script_dir}/reconnect.sh"

credential_helper="${script_dir}/zju-credential-keychain"
credential_save_pending=false
credential_save_username=""
credential_save_password=""
loaded_username=""
loaded_password=""
default_username=""
vpn_pid=""
dns_setup_pid=""
network_watch_pid=""
event_pid=""
resolver_dir=/etc/resolver
resolver_files=()

usage() {
  cat <<'USAGE'
Usage: zju-vpn [--remember | --forget | --no-cache | --version | --help | --diagnose]

  (no option)   Use a saved macOS Keychain credential automatically when present;
                otherwise prompt for the account and password without saving it.
  --remember    Force manual account/password entry and save or replace the saved
                credential only after the gateway verifies this password in this run.
  --no-cache    Prompt manually without reading or writing saved credentials and
                without reusing any existing client session data.
  --forget      Remove only this tool's saved credential from the macOS Keychain.
  --diagnose    Show client and gateway authentication information without logging in.
  --version     Show the ZJU Connect version.
  --help        Show this help.

A rejected saved password is removed and never retried automatically; a network
failure keeps it. Windows uses the current Windows user's DPAPI encryption instead.
USAGE
}

# Quote an arbitrary value as a TOML basic string.
toml_string() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\t'/\\t}
  value=${value//$'\r'/\\r}
  value=${value//$'\n'/\\n}
  printf '"%s"' "${value}"
}

credential_helper_available() {
  [[ -x "${credential_helper}" ]]
}

# Run the Keychain helper as the logged-in desktop user, never as root.
run_credential_helper() {
  if [[ ${EUID} -eq 0 ]]; then
    local uid=${SUDO_UID:-}
    if [[ ! ${uid} =~ ^[0-9]+$ || ${uid} -eq 0 ]]; then
      echo "Saved credentials require the original logged-in user, not root." >&2
      return 2
    fi
    sudo -H -u "#${uid}" "${credential_helper}" "$@"
  else
    "${credential_helper}" "$@"
  fi
}

credential_save() {
  local username=$1 password=$2 status=0
  if ! credential_helper_available; then
    return 2
  fi
  if printf '%s\n%s' "${username}" "${password}" |
    run_credential_helper set >/dev/null; then
    return 0
  else
    status=$?
    return "${status}"
  fi
}

credential_load() {
  local payload status=0
  loaded_username=""
  loaded_password=""
  if ! credential_helper_available; then
    return 1
  fi
  if payload=$(run_credential_helper get); then
    :
  else
    status=$?
    return "${status}"
  fi
  case "${payload}" in
    *$'\n'*) ;;
    *) return 2 ;;
  esac
  loaded_username=${payload%%$'\n'*}
  loaded_password=${payload#*$'\n'}
  if [[ -z ${loaded_username} || -z ${loaded_password} ]]; then
    loaded_username=""
    loaded_password=""
    return 2
  fi
  return 0
}

credential_delete() {
  if ! credential_helper_available; then
    return 2
  fi
  run_credential_helper delete >/dev/null
}

credential_forget() {
  local status=0
  if ! credential_helper_available; then
    echo "Saved-credential helper is unavailable; the saved credential could not be removed." >&2
    return 2
  fi
  if run_credential_helper delete >/dev/null; then
    echo "Saved ZJU-VPN credential removed from the macOS Keychain (if present)."
    return 0
  else
    status=$?
    echo "Could not remove the saved ZJU-VPN credential from the macOS Keychain." >&2
    return "${status}"
  fi
}

# Called by vpn_read_events immediately when the client reports it started.
# Save only if this run actually submitted password authentication and the
# gateway did not merely report an already-logged-in session.
credential_on_vpn_started() {
  local attempted="${config_file}.credential-save-attempted"
  if [[ ${credential_save_pending} != true ]]; then
    return 0
  fi
  if [[ -e ${attempted} ]]; then
    return 0
  fi
  : >"${attempted}"
  if [[ -f "${config_file}.already-logged-in" ]]; then
    echo "Gateway reported an existing session (Already logged in); the password was not verified, so the saved credential was not updated." >&2
    return 0
  fi
  if [[ ! -f "${config_file}.auth-submitted" ]]; then
    echo "No password authentication was submitted in this run; saved credential was not updated." >&2
    return 0
  fi
  if credential_save "${credential_save_username}" "${credential_save_password}"; then
    echo "Saved ZJU-VPN credential in the macOS Keychain."
    : >"${config_file}.credential-saved"
  else
    echo "Could not save the credential to the macOS Keychain; continuing without saving." >&2
  fi
}

run_vpn_login() {
  local mode=$1
  local cached_username="" cached_password=""
  local have_cached=false save_interactive=false
  local credential_source="" username="" password="" retry="" status=0 load_status=0 attempt=0
  if [[ ${mode} == remember ]]; then
    save_interactive=true
    if ! credential_helper_available; then
      echo "Saved-credential helper is unavailable; --remember will continue without saving." >&2
    fi
  fi
  if [[ ${mode} == default ]]; then
    if credential_load; then
      cached_username=${loaded_username}
      cached_password=${loaded_password}
      loaded_username=""
      loaded_password=""
      have_cached=true
    else
      load_status=$?
      if [[ ${load_status} -eq 2 ]]; then
        echo "Saved credential is unavailable; continuing with manual login." >&2
      fi
    fi
  fi
  while true; do
    attempt=$((attempt + 1))
    credential_source=""
    if [[ ${have_cached} == true ]]; then
      username=${cached_username}
      password=${cached_password}
      cached_username=""
      cached_password=""
      have_cached=false
      credential_source=cached
      echo "Using saved ZJU-VPN credential."
    else
      if [[ -n ${default_username} ]]; then
        read -r -p "ZJU network account (full email if applicable) [${default_username}]: " username
        username=${username:-${default_username}}
      else
        read -r -p "ZJU network account (full email if applicable): " username
      fi
      if [[ -z ${username} ]]; then
        echo "Username cannot be empty." >&2
        continue
      fi
      IFS= read -r -s -p "ZJU 校园网上网账号密码: " password
      echo
      if [[ -z ${password} ]]; then
        echo "Password cannot be empty." >&2
        continue
      fi
      credential_source=manual
    fi

    local client_data_file="${run_dir}/client_data-${attempt}.json"
    {
      printf 'protocol = "atrust"\n'
      printf 'server_address = "vpn.zju.edu.cn"\n'
      printf 'username = '
      toml_string "${username}"
      printf '\npassword = '
      toml_string "${password}"
      printf '\nauth_type = "auth/psw"\n'
      printf 'login_domain = "Radius"\n'
      printf 'client_data_file = '
      toml_string "${client_data_file}"
      printf '\ntun_mode = true\n'
      printf 'add_route = true\n'
      # Preserve DNS for every network service. Only scoped campus lookups use
      # the local VPN DNS listener; normal websites keep using the network DNS.
      printf 'dns_hijack = false\n'
      printf 'dns_server_bind = "127.0.0.1:1053"\n'
    } >"${config_file}"

    credential_save_pending=false
    credential_save_username=""
    credential_save_password=""
    rm -f -- "${config_file}.credential-save-attempted" "${config_file}.credential-saved"
    if [[ ${save_interactive} == true && ${credential_source} == manual ]]; then
      credential_save_pending=true
      credential_save_username=${username}
      credential_save_password=${password}
    fi
    unset password

    if run_reconnecting_vpn; then status=0; else status=$?; fi
    credential_save_pending=false
    credential_save_username=""
    credential_save_password=""

    # Interrupts and termination requests should never cause another login try.
    if [[ ${status} -eq 130 || ${status} -eq 143 ]]; then
      exit "${status}"
    fi
    if [[ ${status} -eq 0 ]]; then
      exit 0
    fi

    if [[ -f "${config_file}.auth-failed" && ${credential_source} == cached ]]; then
      if credential_delete; then
        echo "Saved password was rejected; removed the saved ZJU-VPN credential."
      else
        echo "Saved password was rejected, but the saved credential could not be removed from the macOS Keychain." >&2
      fi
    fi

    echo "ZJU Connect exited with status ${status}." >&2
    read -r -p "Retry with another password? [y/N] " retry
    case "${retry}" in
      y|Y|yes|YES|Yes)
        default_username=${username}
        ;;
      *)
        exit "${status}"
        ;;
    esac
  done
}

stop_split_dns() {
  if [[ -n "${dns_setup_pid}" ]]; then
    kill "${dns_setup_pid}" 2>/dev/null || true
    wait "${dns_setup_pid}" 2>/dev/null || true
    dns_setup_pid=""
  fi
  local resolver_file
  for resolver_file in "${resolver_files[@]}"; do
    # Remove only files created by this script.
    if [[ -f "${resolver_file}" ]] &&
       grep -q '^# Managed by start-atrust.sh$' "${resolver_file}"; then
      rm -f -- "${resolver_file}"
    fi
  done
}

start_split_dns() {
  local child_pid=$1 domain resolver_file
  # Install scoped DNS only after login and DNS startup; vpn.zju.edu.cn must
  # remain resolvable through the normal network during authentication.
  while kill -0 "${child_pid}" 2>/dev/null; do
    if /usr/bin/dig @127.0.0.1 -p 1053 +time=1 +tries=1 +noall +comments \
         www.zju.edu.cn A 2>/dev/null | grep -q 'status: NOERROR'; then
      if ! mkdir -p "${resolver_dir}"; then
        echo "Cannot create the scoped DNS directory; system DNS is unchanged." >&2
        return 1
      fi
      for domain in zju.edu.cn cc98.org; do
        resolver_file="${resolver_dir}/zju-connect-atrust-${domain}"
        if ! {
          printf '# Managed by start-atrust.sh\n'
          printf 'domain %s\n' "${domain}"
          printf 'nameserver 127.0.0.1\nport 1053\n'
        } >"${config_file}.resolver" ||
           ! chmod 644 "${config_file}.resolver" ||
           ! mv -n "${config_file}.resolver" "${resolver_file}"; then
          echo "Cannot install scoped DNS for ${domain}; system DNS is unchanged." >&2
          return 1
        fi
      done
      echo "VPN DNS enabled for zju.edu.cn and cc98.org; system DNS is unchanged."
      : >"${config_file}.ready"
      return
    fi
    sleep 1
  done
}

cleanup() {
  stop_network_watch
  stop_split_dns
  if [[ -n "${vpn_pid}" ]]; then
    kill -TERM "${vpn_pid}" 2>/dev/null || true
    wait "${vpn_pid}" 2>/dev/null || true
  fi
  if [[ -n "${event_pid}" ]]; then
    kill "${event_pid}" 2>/dev/null || true
    wait "${event_pid}" 2>/dev/null || true
  fi
  rm -rf -- "${run_dir}"
}

main() {
  cd "${script_dir}"
  local mode=default status=0
  if [[ $# -gt 1 ]]; then
    echo "Usage: zju-vpn [--remember | --forget | --no-cache | --version | --help | --diagnose]" >&2
    exit 2
  fi
  if [[ $# -eq 1 ]]; then
    case $1 in
      --version) exec ./zju-connect -version ;;
      --help|-h) usage; exit 0 ;;
      --diagnose)
        printf 'utc=%s macos=%s arch=%s\n' "$(date -u '+%FT%TZ')" "$(sw_vers -productVersion)" "$(uname -m)"
        ./zju-connect -version
        echo 'server=vpn.zju.edu.cn protocol=atrust domain=Radius type=auth/psw'
        if [[ -s ./client_data.json ]]; then
          echo 'client_data.json=legacy_present_ignored (sessions use private temporary client_data)'
        else
          echo 'client_data.json=absent_or_empty (sessions use private temporary client_data)'
        fi
        exec ./zju-connect -protocol atrust -server vpn.zju.edu.cn -auth-info ;;
      --forget)
        if credential_forget; then status=0; else status=$?; fi
        exit "${status}" ;;
      --remember) mode=remember ;;
      --no-cache) mode=no-cache ;;
      *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
  fi

  if [[ ${EUID} -ne 0 ]]; then
    echo "Starting ZJU Connect with aTrust in TUN mode; sudo is required to create routes." >&2
    exec sudo /bin/bash "${script_dir}/start-atrust.sh" "$@"
  fi

  default_username=${ZJU_USERNAME:-}

  umask 077
  run_dir=$(mktemp -d "${TMPDIR:-/tmp}/zju-connect-atrust.XXXXXX")
  config_file="${run_dir}/config"
  vpn_pid=""
  dns_setup_pid=""
  network_watch_pid=""
  event_pid=""
  resolver_files=()
  # Use distinct filenames: ZJU Connect v1.1.1 deletes zju.edu.cn and cc98.org
  # resolver files at startup, even when DNS hijacking is disabled.
  for domain in zju.edu.cn cc98.org; do
    local resolver_file="${resolver_dir}/zju-connect-atrust-${domain}"
    if [[ -e "${resolver_file}" || -L "${resolver_file}" ]]; then
      echo "Resolver file already exists: ${resolver_file}; refusing to overwrite it." >&2
      rmdir "${run_dir}"
      exit 1
    fi
    resolver_files+=("${resolver_file}")
  done

  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if /usr/sbin/lsof -nP -iUDP:1053 >/dev/null 2>&1; then
    echo "UDP port 1053 is in use; stop the existing DNS listener before starting." >&2
    exit 1
  fi

  run_vpn_login "${mode}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

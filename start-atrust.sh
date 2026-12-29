#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
cd "${script_dir}"
source ./reconnect.sh

case "${1:-}" in
  --version) exec ./zju-connect -version ;;
  --help|-h) echo "Usage: zju-vpn [--version | --help | --diagnose]"; exit 0 ;;
  --diagnose)
    printf 'utc=%s macos=%s arch=%s\n' "$(date -u '+%FT%TZ')" "$(sw_vers -productVersion)" "$(uname -m)"
    ./zju-connect -version
    echo 'server=vpn.zju.edu.cn protocol=atrust domain=Radius type=auth/psw'
    if [[ -s ./client_data.json ]]; then
      echo 'client_data.json=present (check login output for "Already logged in")'
    else
      echo 'client_data.json=absent_or_empty'
    fi
    exec ./zju-connect -protocol atrust -server vpn.zju.edu.cn -auth-info ;;
  "") ;;
  *) echo "Unknown argument: $1" >&2; exit 2 ;;
esac

if [[ ${EUID} -ne 0 ]]; then
  echo "Starting ZJU Connect with aTrust in TUN mode; sudo is required to create routes." >&2
  exec sudo /bin/bash "${script_dir}/start-atrust.sh" "$@"
fi

default_username=${ZJU_USERNAME:-}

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

umask 077
run_dir=$(mktemp -d "${TMPDIR:-/tmp}/zju-connect-atrust.XXXXXX")
config_file="${run_dir}/config"
vpn_pid=""
dns_setup_pid=""
network_watch_pid=""
event_pid=""
resolver_dir=/etc/resolver
resolver_files=()
# Use distinct filenames: ZJU Connect v1.1.1 deletes zju.edu.cn and cc98.org
# resolver files at startup, even when DNS hijacking is disabled.
for domain in zju.edu.cn cc98.org; do
  resolver_file="${resolver_dir}/zju-connect-atrust-${domain}"
  if [[ -e "${resolver_file}" || -L "${resolver_file}" ]]; then
    echo "Resolver file already exists: ${resolver_file}; refusing to overwrite it." >&2
    rmdir "${run_dir}"
    exit 1
  fi
  resolver_files+=("${resolver_file}")
done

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
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if /usr/sbin/lsof -nP -iUDP:1053 >/dev/null 2>&1; then
  echo "UDP port 1053 is in use; stop the existing DNS listener before starting." >&2
  exit 1
fi

while true; do
  if [[ -n "${default_username}" ]]; then
    read -r -p "ZJU network account (full email if applicable) [${default_username}]: " username
    username=${username:-${default_username}}
  else
    read -r -p "ZJU network account (full email if applicable): " username
  fi

  if [[ -z "${username}" ]]; then
    echo "Username cannot be empty." >&2
    continue
  fi

  IFS= read -r -s -p "ZJU 校园网上网账号密码: " password
  echo
  if [[ -z "${password}" ]]; then
    echo "Password cannot be empty." >&2
    continue
  fi

  {
    printf 'protocol = "atrust"\n'
    printf 'server_address = "vpn.zju.edu.cn"\n'
    printf 'username = '
    toml_string "${username}"
    printf '\npassword = '
    toml_string "${password}"
    printf '\nauth_type = "auth/psw"\n'
    printf 'login_domain = "Radius"\n'
    printf 'client_data_file = "./client_data.json"\n'
    printf 'tun_mode = true\n'
    printf 'add_route = true\n'
    # Preserve DNS for every network service. Only scoped campus lookups use
    # the local VPN DNS listener; normal websites keep using the network DNS.
    printf 'dns_hijack = false\n'
    printf 'dns_server_bind = "127.0.0.1:1053"\n'
  } >"${config_file}"
  unset password

  if run_reconnecting_vpn; then status=0; else status=$?; fi

  # Interrupts and termination requests should never cause another login try.
  if [[ ${status} -eq 130 || ${status} -eq 143 ]]; then
    exit "${status}"
  fi
  if [[ ${status} -eq 0 ]]; then
    exit 0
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

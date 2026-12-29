#!/usr/bin/env bash
# Shared helpers for start-atrust.sh. No credentials are passed on command lines.

vpn_network_available() {
  local address
  # dig uses the network resolver, bypassing macOS's scoped campus DNS. The
  # latter points at the broken tunnel during an outage and cannot detect recovery.
  address=$(/usr/bin/dig +time=2 +tries=1 +short vpn.zju.edu.cn A 2>/dev/null |
    awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print; exit}')
  [[ -n "${address}" ]] || return 1
  # Probe the login endpoint directly, independently of system proxy settings.
  # Any HTTP status proves connectivity; TLS verification belongs to the client.
  /usr/bin/curl -q --noproxy '*' --insecure --silent --output /dev/null \
    --resolve "vpn.zju.edu.cn:443:${address}" \
    --connect-timeout 3 --max-time 5 https://vpn.zju.edu.cn/
}

# Tee the client's output to a private FIFO. Keep prompts (including those
# without a newline) live on the terminal and never store the log on disk.
vpn_read_events() {
  local line iface older=-61 last=-61 now
  while IFS= read -r line || [[ -n ${line} ]]; do
    case "${line}" in
      *"Interface Name: utun"*", index "*)
        iface=${line##*Interface Name: }
        iface=${iface%%,*}
        if [[ ${iface} =~ ^utun[0-9]+$ ]]; then
          printf '%s\n' "${iface}" >"${config_file}.interface"
        fi ;;
      *"password authentication failed"*|*"75500000"*)
        : >"${config_file}.auth-failed" ;;
      *"Already logged in"*)
        : >"${config_file}.already-logged-in" ;;
      *"Perform POST /passport/v1/auth/psw"*)
        : >"${config_file}.auth-submitted" ;;
      *"VPN client started"*)
        : >"${config_file}.started"
        if declare -F credential_on_vpn_started >/dev/null 2>&1; then
          credential_on_vpn_started
        fi ;;
      *"Error dialing remote TCP "*" via tunnel: tcp tunnel connection not allowed"*)
        # A single browser action often produces several parallel failures.
        now=${SECONDS}
        if (( now - last < 5 )); then continue; fi
        if (( now - older <= 60 )) && [[ ! -f ${config_file}.denied ]]; then
          : >"${config_file}.denied"
        fi
        older=${last}
        last=${now} ;;
    esac
  done
}

# A reachable login gateway or cached DNS answer alone cannot prove that
# traffic still crosses the tunnel. Require an HTTPS response via this TUN.
vpn_campus_available() {
  local iface=$1 host address
  for host in www.cc98.org www.zju.edu.cn; do
    address=$(/usr/bin/dig @127.0.0.1 -p 1053 +time=2 +tries=1 +short "${host}" A 2>/dev/null |
      awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print; exit}') || continue
    [[ -n ${address} ]] || continue
    /sbin/route -n get "${address}" 2>/dev/null |
      awk -v iface="${iface}" '/interface:/{ok=($2==iface)} END{exit !ok}' || continue
    if /usr/bin/curl -q --noproxy '*' --interface "${iface}" --head --silent \
        --output /dev/null --resolve "${host}:443:${address}" \
        --connect-timeout 3 --max-time 5 "https://${host}/"; then
      return 0
    fi
  done
  return 1
}

vpn_network_signature() {
  local route_info iface address
  route_info=$(/sbin/route -n get default 2>/dev/null) || true
  iface=$(printf '%s\n' "${route_info}" | awk '/interface:/{print $2; exit}')
  address=$(/usr/sbin/ipconfig getifaddr "${iface}" 2>/dev/null) || true
  printf '%s\n' "${route_info}" | awk '/gateway:|interface:/{print $0}'
  printf '%s\n' "${address}"
}

vpn_watch_network() {
  local child_pid=$1 marker=$2 previous current offline=false
  local iface next_probe=0 failures=0 healthy=false
  previous=$(vpn_network_signature)
  while kill -0 "${child_pid}" 2>/dev/null; do
    if ! vpn_network_available; then
      if [[ ${offline} == false ]]; then
        echo "Network unavailable; waiting for connectivity to return."
      fi
      offline=true
      sleep 5
      continue
    fi
    current=$(vpn_network_signature)
    if [[ ${offline} == true || ${current} != "${previous}" ]]; then
      echo "Network restored or changed; rebuilding the VPN tunnel."
    elif [[ ! -f ${config_file}.ready ]]; then
      sleep 5
      continue
    elif [[ -f ${config_file}.denied && ! -f ${config_file}.refreshed ]]; then
      # Campus probes may use L3 while the failing destination uses the
      # separate TCP tunnel. Allow one refresh for repeated denials alone.
      echo "Repeated TCP tunnel denials; refreshing VPN once."
      : >"${config_file}.refreshed"
    else
      if (( SECONDS >= next_probe )) && [[ -s ${config_file}.interface ]] &&
         read -r iface <"${config_file}.interface"; then
        if vpn_campus_available "${iface}"; then
          healthy=true
          failures=0
          next_probe=$((SECONDS + 60))
        elif [[ ${healthy} == false ]]; then
          # Never loop on sites that are unavailable even at startup.
          next_probe=$((SECONDS + 60))
        else
          failures=$((failures + 1))
        fi
      fi
      if (( failures < 3 )); then
        sleep 5
        continue
      fi
      echo "Campus HTTPS failed three checks; rebuilding the VPN tunnel."
    fi
    : >"${marker}"
    kill -TERM "${child_pid}" 2>/dev/null || true
    return
  done
}

stop_network_watch() {
  if [[ -n "${network_watch_pid}" ]]; then
    kill "${network_watch_pid}" 2>/dev/null || true
    wait "${network_watch_pid}" 2>/dev/null || true
    network_watch_pid=""
  fi
}

# Return an initial login error to the interactive password prompt. Once a
# session has connected, keep the protected config and retry with capped backoff.
run_reconnecting_vpn() {
  local status connected=false delay=5
  rm -f -- "${config_file}.refreshed"
  if [[ ! -p ${config_file}.events ]]; then
    mkfifo -m 600 "${config_file}.events" || return 1
  fi
  while true; do
    rm -f -- "${config_file}.ready" "${config_file}.reconnect" \
      "${config_file}.interface" "${config_file}.denied" "${config_file}.auth-failed" \
      "${config_file}.auth-submitted" "${config_file}.already-logged-in" \
      "${config_file}.started"
    vpn_read_events <"${config_file}.events" &
    event_pid=$!
    ./zju-connect -config "${config_file}" <&0 > >(/usr/bin/tee -i "${config_file}.events") 2>&1 &
    vpn_pid=$!
    start_split_dns "${vpn_pid}" &
    dns_setup_pid=$!
    vpn_watch_network "${vpn_pid}" "${config_file}.reconnect" &
    network_watch_pid=$!
    if wait "${vpn_pid}"; then status=0; else status=$?; fi
    vpn_pid=""
    stop_network_watch
    stop_split_dns
    # Drain the final login failure before deciding whether to retry.
    wait "${event_pid}" || return 1
    event_pid=""
    if [[ -f ${config_file}.auth-failed ]]; then
      echo "Password authentication rejected; stopping automatic retries." >&2
      return 1
    fi

    if [[ -f "${config_file}.ready" ]]; then
      connected=true
      delay=5
    fi
    if [[ ! -f "${config_file}.reconnect" ]]; then
      # An explicitly signalled client must stay stopped.
      if [[ ${status} -eq 130 || ${status} -eq 143 ]]; then
        return "${status}"
      fi
      if [[ ${connected} == false ]] && vpn_network_available; then
        return "${status}"
      fi
    fi
    echo "VPN disconnected (status ${status}); retrying in ${delay}s."
    sleep "${delay}"
    while ! vpn_network_available; do sleep 5; done
    delay=$((delay * 2))
    if ((delay > 60)); then delay=60; fi
  done
}

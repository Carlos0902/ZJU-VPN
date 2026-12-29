#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../reconnect.sh"
test_dir=$(mktemp -d)
trap 'rm -rf -- "${test_dir}"' EXIT
cd "${test_dir}"
export TEST_DIR=${test_dir}
cat >zju-connect <<'CLIENT'
#!/usr/bin/env bash
n=$(cat "$TEST_DIR/runs")
n=$((n + 1))
echo "$n" >"$TEST_DIR/runs"
: >"$TEST_DIR/$$.started"
/bin/sleep 0.05
case "$SCENARIO" in
  initial) exit 1 ;;
  clean) exit 0 ;;
  manual) exit 143 ;;
  auth)
    if (( n == 1 )); then exit 1; fi
    if (( n == 2 )); then
      printf 'VPN client setup error: password authentication failed with code 75500000' >&2
      exit 1
    fi ;;
  denied)
    echo 'Interface Name: utun6, index 28'
    if (( n == 1 )); then
      trap 'touch terminated; exit 0' TERM
      for stamp in 25 31 44; do
        if [[ ${stamp} != 25 ]]; then /bin/sleep 5.1; fi
        echo "${stamp}" >last_burst
        for duplicate in 1 2; do
          echo "2026/12/24 13:37:${stamp} Error dialing remote TCP 192.0.2.1:443 via tunnel: tcp tunnel connection not allowed"
        done
      done
      for i in {1..30}; do /bin/sleep 0.1; done
    elif (( n == 2 )); then
      # An unchanged gateway policy should never lead to a login loop.
      touch config.denied
      /bin/sleep 0.4
    fi ;;
  backoff) if ((n < 7)); then exit 1; fi ;;
  *) if ((n == 1)); then exit 1; fi ;;
esac
exit 143
CLIENT
chmod +x zju-connect

real_watch=$(declare -f vpn_watch_network)
vpn_network_available() {
  local n
  n=$(cat probes)
  echo $((n + 1)) >probes
  [[ ${SCENARIO} != offline || ${n} -gt 0 ]]
}
vpn_watch_network() {
  while [[ ! -f "$1.started" ]]; do /bin/sleep 0.001; done
  if [[ ${SCENARIO} == changed && $(cat runs) -eq 1 ]]; then
    : >"$2"
  fi
}
start_split_dns() {
  while [[ ! -f "$1.started" ]]; do /bin/sleep 0.001; done
  if [[ ${SCENARIO} == denied ]] ||
     { [[ ${SCENARIO} == connected || ${SCENARIO} == backoff || ${SCENARIO} == auth ]] &&
       [[ $(cat runs) -eq 1 ]]; }; then
    : >"${config_file}.ready"
  fi
}
stop_split_dns() {
  wait "${dns_setup_pid}" 2>/dev/null || true
  dns_setup_pid=""
}
sleep() { echo "$1" >>delays; }

run_case() {
  export SCENARIO=$1
  local expected_status=$2 expected_runs=$3 actual
  config_file=${test_dir}/config
  vpn_pid="" dns_setup_pid="" network_watch_pid=""
  echo 0 >runs
  echo 0 >probes
  : >delays
  if run_reconnecting_vpn; then actual=0; else actual=$?; fi
  [[ ${actual} -eq ${expected_status} && $(cat runs) -eq ${expected_runs} ]] || {
    echo "FAIL: ${SCENARIO}: status=${actual}, runs=$(cat runs)" >&2
    exit 1
  }
  echo "PASS: ${SCENARIO}"
}
run_case initial 1 1
run_case clean 0 1
run_case manual 143 1
run_case connected 143 2
run_case offline 143 2
run_case changed 143 2
run_case auth 1 2
run_case backoff 143 7
[[ $(tr '\n' ' ' <delays) == '5 10 20 40 60 60 ' ]] || exit 1
echo 'PASS: retry backoff capped at 60 seconds'

# Replay duplicate bursts through the actual output pipe and watcher.
eval "${real_watch}"
vpn_network_signature() { echo network-a; }
vpn_campus_available() { [[ $1 == utun6 ]]; }
sleep() { /bin/sleep 0.1; }
run_case denied 143 2
[[ $(cat last_burst) == 44 ]] || exit 1
[[ -f terminated && -f config.refreshed && $(cat config.interface) == utun6 ]] || exit 1

# Exercise the real watcher with a simulated clock and no real signals.
sleep() { SECONDS=$((SECONDS + $1)); }
kill() {
  if [[ $1 == -0 ]]; then return 0; fi
  echo "$*" >signal
}
rm -f config.denied config.refreshed
checks=0
vpn_campus_available() {
  checks=$((checks + 1))
  if (( checks > 10 )); then echo 'Watcher did not restart' >&2; exit 1; fi
  # No baseline, then a transient outage, then three consecutive failures.
  (( checks == 4 || checks == 7 ))
}
vpn_watch_network 123 "${test_dir}/stale"
[[ -f stale && $(cat signal) == '-TERM 123' && ${checks} -eq 10 ]] || exit 1
echo 'PASS: failed campus probes restart only after a healthy baseline and three consecutive failures'
export SCENARIO=offline
echo 0 >probes
vpn_watch_network 123 "${test_dir}/restored"
[[ -f restored && $(cat signal) == '-TERM 123' ]] || exit 1
echo 'PASS: outage recovery restarts the tunnel'
vpn_network_signature() {
  local n
  n=$(cat signatures)
  echo $((n + 1)) >signatures
  echo "network-${n}"
}
export SCENARIO=changed
echo 0 >signatures
vpn_watch_network 123 "${test_dir}/changed"
[[ -f changed && $(cat signal) == '-TERM 123' ]] || exit 1
echo 'PASS: network change restarts the tunnel'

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
  if [[ ${SCENARIO} == connected || ${SCENARIO} == backoff ]] &&
     [[ $(cat runs) -eq 1 ]]; then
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
run_case backoff 143 7
[[ $(tr '\n' ' ' <delays) == '5 10 20 40 60 60 ' ]] || exit 1
echo 'PASS: retry backoff capped at 60 seconds'

# Exercise the real watcher without signalling any actual process.
eval "${real_watch}"
kill() {
  if [[ $1 == -0 ]]; then return 0; fi
  echo "$*" >signal
}
vpn_network_signature() { echo network-a; }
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

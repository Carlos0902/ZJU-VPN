#!/usr/bin/env bash
# Credential cache tests with synthetic accounts and a mock Keychain helper.
# This script never touches the real macOS Keychain or performs network logins.
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/zju-vpn-credentials.XXXXXX")
trap 'rm -rf -- "${test_dir}"' EXIT

app_dir="${test_dir}/app"
work_dir="${test_dir}/work"
mkdir -p "${app_dir}" "${work_dir}"
cp "${repo_dir}/start-atrust.sh" "${repo_dir}/reconnect.sh" "${app_dir}/"

export MOCK_LOG="${test_dir}/helper.log"
export MOCK_STORE="${test_dir}/mock-keychain-store"
export MOCK_UNAVAILABLE=0
export MOCK_FAIL_SET=0
export MOCK_FAIL_DELETE=0

cat >"${app_dir}/zju-credential-keychain" <<'HELPER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${MOCK_LOG}"
if [[ ${MOCK_UNAVAILABLE} == 1 ]]; then
  echo 'mock keychain unavailable' >&2
  exit 2
fi
case "${1:-}" in
  get)
    [[ -f ${MOCK_STORE} ]] || exit 1
    cat "${MOCK_STORE}"
    ;;
  set)
    if [[ ${MOCK_FAIL_SET} == 1 ]]; then
      echo 'mock save failed' >&2
      exit 2
    fi
    umask 077
    cat >"${MOCK_STORE}"
    ;;
  delete)
    if [[ ${MOCK_FAIL_DELETE} == 1 ]]; then
      echo 'mock delete failed' >&2
      exit 2
    fi
    rm -f -- "${MOCK_STORE}"
    ;;
  *)
    exit 2
    ;;
esac
HELPER
chmod 755 "${app_dir}/zju-credential-keychain"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

assert_saved_exact() {
  local username=$1 password=$2 expected="${test_dir}/expected-payload"
  [[ -f ${MOCK_STORE} ]] || fail "expected a saved credential"
  printf '%s\n%s' "${username}" "${password}" >"${expected}"
  cmp -s "${expected}" "${MOCK_STORE}" || fail "saved credential did not match exactly"
}

assert_not_saved() {
  [[ ! -e ${MOCK_STORE} ]] || fail "credential should not be saved"
}

reset_helper() {
  rm -f -- "${MOCK_STORE}"
  : >"${MOCK_LOG}"
}

cd "${work_dir}"
source "${app_dir}/start-atrust.sh"

# ---------------------------------------------------------------------------
# Keychain helper wrappers: round-trip special characters and failures.
# ---------------------------------------------------------------------------
special_user='student+tag@intl.zju.edu.cn'
special_password=$'  p a"s\\s\'$(touch should-not-exist) \t tab  '
reset_helper

credential_save "${special_user}" "${special_password}" || fail "credential_save failed"
assert_saved_exact "${special_user}" "${special_password}"
[[ $(cat "${MOCK_LOG}") == set ]] || fail "helper received unexpected arguments: $(cat "${MOCK_LOG}")"

credential_load || fail "credential_load failed"
[[ ${loaded_username} == "${special_user}" ]] || fail "loaded username mismatch"
[[ ${loaded_password} == "${special_password}" ]] || fail "loaded special password mismatch"
[[ $(cat "${MOCK_LOG}") == $'set\nget' ]] || fail "unexpected helper calls: $(cat "${MOCK_LOG}")"
[[ ! -e should-not-exist ]] || fail "password was shell-evaluated"

credential_delete || fail "credential_delete failed"
[[ ! -e ${MOCK_STORE} ]] || fail "credential_delete left store"
credential_delete || fail "repeated credential_delete was not idempotent"
if credential_load; then fail "load succeeded after delete"; else
  [[ $? -eq 1 ]] || fail "load after delete should report not found"
fi
pass "special-character credential round trip, replacement and idempotent delete"

export MOCK_UNAVAILABLE=1
if credential_load; then fail "load should fail when keychain unavailable"; else
  [[ $? -eq 2 ]] || fail "unavailable load status"
fi
if credential_save user pass; then fail "save should fail when keychain unavailable"; else
  [[ $? -eq 2 ]] || fail "unavailable save status"
fi
export MOCK_UNAVAILABLE=0
export MOCK_FAIL_SET=1
if credential_save user pass; then fail "save should fail on helper error"; else
  [[ $? -eq 2 ]] || fail "failed save status"
fi
export MOCK_FAIL_SET=0

mv "${app_dir}/zju-credential-keychain" "${app_dir}/zju-credential-keychain.off"
if credential_load; then fail "load should fall back cleanly without helper"; else
  [[ $? -eq 1 ]] || fail "missing helper load status"
fi
if credential_forget >/dev/null 2>&1; then fail "forget without helper must fail"; else
  [[ $? -eq 2 ]] || fail "missing helper forget status"
fi
mv "${app_dir}/zju-credential-keychain.off" "${app_dir}/zju-credential-keychain"
pass "keychain unavailable and missing-helper error handling"

# ---------------------------------------------------------------------------
# Event reader: save only after real password authentication + client start.
# ---------------------------------------------------------------------------
event_dir="${test_dir}/events"
mkdir -p "${event_dir}"
config_file="${event_dir}/config"
reset_markers() {
  rm -f -- "${config_file}.auth-failed" "${config_file}.auth-submitted" \
    "${config_file}.already-logged-in" "${config_file}.started" \
    "${config_file}.credential-save-attempted" "${config_file}.credential-saved"
}

reset_markers
reset_helper
credential_save_pending=true
credential_save_username=${special_user}
credential_save_password=${special_password}
output=$(printf '%s\n' \
  'Perform POST /passport/v1/auth/psw' \
  'VPN client started' | vpn_read_events 2>&1)
[[ -f ${config_file}.auth-submitted && -f ${config_file}.started ]] || fail "event markers missing"
assert_saved_exact "${special_user}" "${special_password}"
[[ ${output} == *"Saved ZJU-VPN credential"* ]] || fail "missing save message"
[[ $(cat "${MOCK_LOG}") == set ]] || fail "event hook made unexpected helper calls"
printf '%s\n' 'VPN client started' | vpn_read_events >/dev/null 2>&1
[[ $(cat "${MOCK_LOG}") == set ]] || fail "event hook saved more than once"
pass "event hook saves immediately after submitted authentication and client start"

reset_markers
reset_helper
credential_save_pending=true
credential_save_username=new-user
credential_save_password=new-pass
output=$(printf '%s\n' \
  'Already logged in' \
  'VPN client started' | vpn_read_events 2>&1)
assert_not_saved
[[ ${output} == *"Already logged in"* ]] || fail "missing Already logged in warning"
[[ ! -s ${MOCK_LOG} ]] || fail "Already logged in should not call Keychain"
pass "Already logged in is not treated as password verification"

reset_markers
reset_helper
credential_save_pending=true
credential_save_username=bad-user
credential_save_password=bad-pass
printf '%s\n' \
  'Perform POST /passport/v1/auth/psw' \
  'VPN client setup error: password authentication failed with code 75500000' |
  vpn_read_events >/dev/null 2>&1
[[ -f ${config_file}.auth-failed ]] || fail "auth failure marker missing"
assert_not_saved
credential_save_pending=false
pass "rejected password does not save a credential"

# ---------------------------------------------------------------------------
# Background event reader used by the real reconnect loop sees pending state.
# ---------------------------------------------------------------------------
integration_dir="${test_dir}/integration"
mkdir -p "${integration_dir}/run" "${integration_dir}/client"
cat >"${integration_dir}/client/zju-connect" <<'CLIENT'
#!/usr/bin/env bash
printf '%s\n' 'Perform POST /passport/v1/auth/psw'
printf '%s\n' 'VPN client started'
/bin/sleep 0.05
exit 143
CLIENT
chmod 755 "${integration_dir}/client/zju-connect"
start_split_dns() { :; }
stop_split_dns() { dns_setup_pid=""; }
vpn_watch_network() {
  while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.01; done
}
reset_markers
reset_helper
config_file="${integration_dir}/run/config"
run_dir="${integration_dir}/run"
credential_save_pending=true
credential_save_username="background-user"
credential_save_password="background-pass"
cd "${integration_dir}/client"
if run_reconnecting_vpn; then status=0; else status=$?; fi
[[ ${status} -eq 143 ]] || fail "integration reconnect returned ${status}"
assert_saved_exact "background-user" "background-pass"
credential_save_pending=false
cd "${work_dir}"
pass "background event reader saves after real VPN client start"

# ---------------------------------------------------------------------------
# Login modes with a mocked reconnect function that replays auth output.
# ---------------------------------------------------------------------------
run_reconnecting_vpn() {
  local count_file="${FLOW_CAPTURE_DIR}/runs" n=0
  if [[ -f ${count_file} ]]; then n=$(cat "${count_file}"); fi
  n=$((n + 1))
  echo "${n}" >"${count_file}"
  cp "${config_file}" "${FLOW_CAPTURE_DIR}/config-${n}"
  rm -f -- "${config_file}.auth-failed" "${config_file}.auth-submitted" \
    "${config_file}.already-logged-in" "${config_file}.started"
  case "${FLOW_SCENARIO}" in
    success_auth)
      printf '%s\n' 'Perform POST /passport/v1/auth/psw' 'VPN client started' |
        vpn_read_events
      return 0 ;;
    success_no_auth)
      printf '%s\n' 'VPN client started' | vpn_read_events
      return 0 ;;
    already)
      printf '%s\n' 'Already logged in' 'VPN client started' | vpn_read_events
      return 0 ;;
    cached_reject_then_auth)
      if [[ ${n} -eq 1 ]]; then
        printf '%s\n' 'Perform POST /passport/v1/auth/psw' \
          'VPN client setup error: password authentication failed with code 75500000' |
          vpn_read_events
        : >"${config_file}.auth-failed"
        return 1
      fi
      printf '%s\n' 'Perform POST /passport/v1/auth/psw' 'VPN client started' |
        vpn_read_events
      return 0 ;;
    auth_failure)
      printf '%s\n' 'Perform POST /passport/v1/auth/psw' \
        'VPN client setup error: password authentication failed with code 75500000' |
        vpn_read_events
      : >"${config_file}.auth-failed"
      return 1 ;;
    network_failure)
      return 1 ;;
    *)
      fail "unknown flow scenario: ${FLOW_SCENARIO}" ;;
  esac
}

FLOW_OUTPUT=""
FLOW_STATUS=0
run_flow() {
  local mode=$1 input=$2
  FLOW_STATUS=0
  if FLOW_OUTPUT=$(printf '%s' "${input}" | ( run_vpn_login "${mode}" ) 2>&1); then
    FLOW_STATUS=0
  else
    FLOW_STATUS=$?
  fi
}

make_case() {
  local name=$1
  local case_dir="${test_dir}/cases/${name}"
  mkdir -p "${case_dir}/run" "${case_dir}/capture"
  run_dir="${case_dir}/run"
  config_file="${run_dir}/config"
  FLOW_CAPTURE_DIR="${case_dir}/capture"
  FLOW_OUTPUT=""
  FLOW_STATUS=0
  default_username=""
  reset_helper
}

flow_runs() {
  if [[ -f ${FLOW_CAPTURE_DIR}/runs ]]; then cat "${FLOW_CAPTURE_DIR}/runs"; else echo 0; fi
}

assert_config_field() {
  local file=$1 line=$2
  grep -Fqx -- "${line}" "${file}" || fail "missing config line '${line}' in ${file}"
}

assert_temp_client_data() {
  local file=$1 attempt=$2 expected
  expected="client_data_file = \"${run_dir}/client_data-${attempt}.json\""
  assert_config_field "${file}" "${expected}"
}

# Default without cache: prompts interactively, does not save, uses temp client_data.
make_case default_manual
legacy="${work_dir}/client_data.json"
printf 'legacy-session-data\n' >"${legacy}"
legacy_before=$(cat "${legacy}")
FLOW_SCENARIO=success_auth
input="manual-user"$'\n'"manual-pass"$'\n'
run_flow default "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "default manual login failed: ${FLOW_OUTPUT}"
assert_not_saved
[[ $(flow_runs) -eq 1 ]] || fail "default manual should run once"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'username = "manual-user"'
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'password = "manual-pass"'
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-1" 1
[[ $(cat "${legacy}") == "${legacy_before}" ]] || fail "legacy client_data.json was modified"
[[ $(cat "${MOCK_LOG}") == get ]] || fail "default manual should only check cache, not save"
pass "default without cache prompts interactively and does not save"

# Default with cached credential: automatic use, no prompt, private temp session.
make_case default_cached
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
printf 'legacy-session-data\n' >"${legacy}"
legacy_before=$(cat "${legacy}")
FLOW_SCENARIO=success_auth
run_flow default ""
[[ ${FLOW_STATUS} -eq 0 ]] || fail "cached login failed: ${FLOW_OUTPUT}"
[[ ${FLOW_OUTPUT} == *"Using saved ZJU-VPN credential"* ]] || fail "missing cache hit message"
[[ ${FLOW_OUTPUT} != *"cached-user"* ]] || fail "cache hit printed full account name"
assert_saved_exact "cached-user" "cached-pass"
[[ $(flow_runs) -eq 1 ]] || fail "cached login run count"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'username = "cached-user"'
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'password = "cached-pass"'
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-1" 1
[[ $(cat "${legacy}") == "${legacy_before}" ]] || fail "legacy client_data.json was modified"
[[ $(cat "${MOCK_LOG}") == get ]] || fail "cache hit should not rewrite cache"
pass "default with cached credential logs in automatically with isolated session data"

# --no-cache: manual input, skip helper completely, ignore old session file.
make_case no_cache
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
printf 'legacy-session-data\n' >"${legacy}"
FLOW_SCENARIO=success_auth
input="nocache-user"$'\n'"nocache-pass"$'\n'
run_flow no-cache "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "no-cache login failed: ${FLOW_OUTPUT}"
assert_saved_exact "cached-user" "cached-pass"
[[ -z $(cat "${MOCK_LOG}") ]] || fail "no-cache must not call Keychain helper"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'username = "nocache-user"'
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-1" 1
[[ $(cat "${legacy}") == 'legacy-session-data' ]] || fail "no-cache modified legacy session"
pass "--no-cache skips cache reads/writes and old sessions"

# --remember: manual input with special characters, saves/replaces only on success.
make_case remember_replace
credential_save "old-user" "old-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=success_auth
input="${special_user}"$'\n'"${special_password}"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "remember login failed: ${FLOW_OUTPUT}"
assert_saved_exact "${special_user}" "${special_password}"
[[ $(cat "${MOCK_LOG}") == set ]] || fail "remember should replace with one set call"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" "username = \"${special_user}\""
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" \
  "password = $(toml_string "${special_password}")"
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-1" 1
[[ ! -e should-not-exist ]] || fail "special password was evaluated"
pass "--remember replaces cache with special-character credentials after real auth"

# --remember: plain login without cache still prompts and saves after success.
make_case remember_fresh
FLOW_SCENARIO=success_auth
input="fresh-user"$'\n'"fresh-pass"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "fresh remember login failed"
assert_saved_exact "fresh-user" "fresh-pass"
[[ $(cat "${MOCK_LOG}") == set ]] || fail "fresh remember should call set once"
pass "--remember saves a new credential only after successful auth"

# --remember: Already logged in and failed auth never replace existing cache.
make_case remember_already
credential_save "old-user" "old-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=already
input="new-user"$'\n'"new-pass"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "already scenario should still exit success"
assert_saved_exact "old-user" "old-pass"
[[ ${FLOW_OUTPUT} == *"Already logged in"* ]] || fail "expected Already logged in warning"
[[ -z $(cat "${MOCK_LOG}") ]] || fail "Already logged in must not save"
pass "--remember does not replace cache on Already logged in"

make_case remember_failure
credential_save "old-user" "old-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=auth_failure
input="new-user"$'\n'"new-pass"$'\n'"n"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 1 ]] || fail "remember auth failure status ${FLOW_STATUS}"
assert_saved_exact "old-user" "old-pass"
[[ -z $(cat "${MOCK_LOG}") ]] || fail "failed --remember must not rewrite cache"
[[ $(flow_runs) -eq 1 ]] || fail "failed remember should not auto retry"
pass "--remember preserves old cache on authentication failure"

make_case remember_no_auth
credential_save "old-user" "old-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=success_no_auth
input="new-user"$'\n'"new-pass"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "success without auth submitted status"
assert_saved_exact "old-user" "old-pass"
[[ ${FLOW_OUTPUT} == *"No password authentication was submitted"* ]] ||
  fail "expected no-auth warning"
[[ -z $(cat "${MOCK_LOG}") ]] || fail "started without auth submission must not save"
pass "--remember does not save when password auth was not submitted"

# Helper missing: interactive login still works; remember warns and does not save.
make_case remember_no_helper
mv "${app_dir}/zju-credential-keychain" "${app_dir}/zju-credential-keychain.off"
FLOW_SCENARIO=success_auth
input="nohelper-user"$'\n'"nohelper-pass"$'\n'
run_flow remember "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "login should work without helper"
assert_not_saved
[[ ${FLOW_OUTPUT} == *"unavailable"* ]] || fail "missing helper warning expected"
[[ ${FLOW_OUTPUT} == *"Could not save the credential"* ]] || fail "save failure warning expected"
FLOW_SCENARIO=success_auth
run_flow default "plain-user"$'\n'"plain-pass"$'\n'
[[ ${FLOW_STATUS} -eq 0 ]] || fail "default login should work without helper"
assert_not_saved
mv "${app_dir}/zju-credential-keychain.off" "${app_dir}/zju-credential-keychain"
pass "missing helper falls back to interactive login without breaking connection"

# Keychain unavailable: fallback to manual login; save failure does not stop VPN.
make_case keychain_unavailable
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
export MOCK_UNAVAILABLE=1
FLOW_SCENARIO=success_auth
run_flow default "manual-user"$'\n'"manual-pass"$'\n'
[[ ${FLOW_STATUS} -eq 0 ]] || fail "default fallback failed"
[[ ${FLOW_OUTPUT} == *"Saved credential is unavailable"* ]] || fail "fallback warning expected"
assert_saved_exact "cached-user" "cached-pass"
[[ $(flow_runs) -eq 1 ]] || fail "unavailable fallback run count"
FLOW_SCENARIO=success_auth
run_flow remember "manual-user"$'\n'"manual-pass"$'\n'
[[ ${FLOW_STATUS} -eq 0 ]] || fail "remember should continue when keychain unavailable"
[[ ${FLOW_OUTPUT} == *"Could not save the credential"* ]] || fail "save failure warning expected"
assert_saved_exact "cached-user" "cached-pass"
export MOCK_UNAVAILABLE=0
pass "unavailable Keychain falls back to manual login and keeps running"

# Cached password rejected: delete cache, no automatic retry, manual retry allowed.
make_case cached_rejected
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=cached_reject_then_auth
input="y"$'\n'"manual-user"$'\n'"manual-pass"$'\n'
run_flow default "${input}"
[[ ${FLOW_STATUS} -eq 0 ]] || fail "manual retry after cached rejection failed: ${FLOW_OUTPUT}"
assert_not_saved
[[ ${FLOW_OUTPUT} == *"Saved password was rejected; removed"* ]] ||
  fail "missing cache deletion message"
[[ $(flow_runs) -eq 2 ]] || fail "expected cached attempt plus one manual retry, got $(flow_runs)"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'username = "cached-user"'
assert_config_field "${FLOW_CAPTURE_DIR}/config-2" 'username = "manual-user"'
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-1" 1
assert_temp_client_data "${FLOW_CAPTURE_DIR}/config-2" 2
[[ $(cat "${MOCK_LOG}") == $'get\ndelete' ]] ||
  fail "unexpected helper calls after cached rejection: $(cat "${MOCK_LOG}")"
pass "rejected cached password is removed and allows only manual retry"

make_case cached_rejected_stop
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=auth_failure
run_flow default "n"$'\n'
[[ ${FLOW_STATUS} -eq 1 ]] || fail "cached rejection without retry status ${FLOW_STATUS}"
assert_not_saved
[[ $(flow_runs) -eq 1 ]] || fail "rejected cache must not auto retry"
pass "rejected cached password stops without automatic retry"

# Network failure: keep cache untouched.
make_case cached_network_failure
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
FLOW_SCENARIO=network_failure
run_flow default "n"$'\n'
[[ ${FLOW_STATUS} -eq 1 ]] || fail "network failure status ${FLOW_STATUS}"
assert_saved_exact "cached-user" "cached-pass"
[[ $(cat "${MOCK_LOG}") == get ]] || fail "network failure must not delete cache"
FLOW_SCENARIO=success_auth
run_flow default ""
[[ ${FLOW_STATUS} -eq 0 ]] || fail "cache should still be usable after network failure"
assert_config_field "${FLOW_CAPTURE_DIR}/config-1" 'username = "cached-user"'
pass "network failure keeps saved credential for later auto-login"

# ---------------------------------------------------------------------------
# CLI help, argument validation and --forget (no real Keychain access).
# ---------------------------------------------------------------------------
help_output=$(/bin/bash "${app_dir}/start-atrust.sh" --help)
for option in --remember --forget --no-cache --diagnose; do
  [[ ${help_output} == *"${option}"* ]] || fail "help missing ${option}"
done
if /bin/bash "${app_dir}/start-atrust.sh" --unknown >/dev/null 2>&1; then
  fail "unknown option should fail"
else
  [[ $? -eq 2 ]] || fail "unknown option status"
fi
if /bin/bash "${app_dir}/start-atrust.sh" --remember --no-cache >/dev/null 2>&1; then
  fail "conflicting extra argument should fail"
else
  [[ $? -eq 2 ]] || fail "extra argument status"
fi
pass "help text and argument validation"

make_case forget_cli
credential_save "cached-user" "cached-pass"
: >"${MOCK_LOG}"
printf 'keep-session\n' >"${work_dir}/client_data.json"
printf 'keep-session\n' >"${app_dir}/client_data.json"
/bin/bash "${app_dir}/start-atrust.sh" --forget >/dev/null
assert_not_saved
[[ $(cat "${work_dir}/client_data.json") == 'keep-session' ]] ||
  fail "--forget deleted legacy work client_data.json"
[[ $(cat "${app_dir}/client_data.json") == 'keep-session' ]] ||
  fail "--forget deleted legacy app client_data.json"
/bin/bash "${app_dir}/start-atrust.sh" --forget >/dev/null
[[ $(tr '\n' ' ' < "${MOCK_LOG}") == 'delete delete ' ]] ||
  fail "--forget should call delete twice, got: $(cat "${MOCK_LOG}")"
pass "--forget is idempotent and does not delete other files"

mv "${app_dir}/zju-credential-keychain" "${app_dir}/zju-credential-keychain.off"
if /bin/bash "${app_dir}/start-atrust.sh" --forget >/dev/null 2>&1; then
  fail "--forget without helper must fail"
else
  [[ $? -eq 2 ]] || fail "--forget without helper status"
fi
mv "${app_dir}/zju-credential-keychain.off" "${app_dir}/zju-credential-keychain"
pass "--forget reports failure when helper is missing"

echo "All credential tests passed."

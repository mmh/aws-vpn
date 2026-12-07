#!/usr/bin/env bash
# Test runner for vpn. Runs the real script against test/stub/aws-vpn-client.
# Usage: bash test/run.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
export PATH="$here/stub:$PATH"
export VPN_CONNECT_TIMEOUT=2 VPN_POLL_INTERVAL=0.05 NO_COLOR=1
export VPN_NOW=1788937954   # 754 s after the fixture timestamp 2026-09-09T09:00:00+02:00

pass=0
fail=0
out=""
rc=0
watch_pid=""

setup() {
  VPN_STUB_DIR=$(mktemp -d)
  export VPN_STUB_DIR
  # Deliberately scrambled order; import order is dev, stage, prod, prod-us.
  cat > "$VPN_STUB_DIR/profiles.json" <<'EOF'
[
  {"profile-name": "stage",   "owned-by": "t", "auth-type": "saml", "imported-at": "2026-09-09T09:00:02+02:00"},
  {"profile-name": "dev",     "owned-by": "t", "auth-type": "saml", "imported-at": "2026-09-09T09:00:01+02:00"},
  {"profile-name": "prod-us", "owned-by": "t", "auth-type": "saml", "imported-at": "2026-09-09T09:00:04+02:00"},
  {"profile-name": "prod",    "owned-by": "t", "auth-type": "saml", "imported-at": "2026-09-09T09:00:03+02:00"}
]
EOF
  echo '[]' > "$VPN_STUB_DIR/connections.json"
  : > "$VPN_STUB_DIR/calls.log"
  export VPN_LOCK_FILE="$VPN_STUB_DIR/lock"   # never the lock of a real vpn on this machine
  local p
  for p in dev stage prod; do
    printf 'client\nremote cvpn-endpoint-0123.prod.clientvpn.eu-central-1.amazonaws.com 443\n' > "$VPN_STUB_DIR/config-$p"
  done
  printf 'client\nremote cvpn-endpoint-0456.prod.clientvpn.us-east-2.amazonaws.com 443\n' > "$VPN_STUB_DIR/config-prod-us"
}

connected() {  # mark slugs as connected in the stub
  local p
  for p in "$@"; do
    jq --arg p "$p" '. + [{"profile-name": $p, "initiated-by": "t", "connection-status": "Connected", "last-updated-at": "2026-09-09T09:00:00+02:00"}]' \
      "$VPN_STUB_DIR/connections.json" > "$VPN_STUB_DIR/c.tmp"
    mv "$VPN_STUB_DIR/c.tmp" "$VPN_STUB_DIR/connections.json"
  done
}

half_open() {  # half_open <slug> <status>: a connection the daemon holds in a state other than Connected
  jq --arg p "$1" --arg s "$2" '. + [{"profile-name": $p, "initiated-by": "t", "connection-status": $s, "last-updated-at": "2026-09-09T09:00:00+02:00"}]' \
    "$VPN_STUB_DIR/connections.json" > "$VPN_STUB_DIR/c.tmp"
  mv "$VPN_STUB_DIR/c.tmp" "$VPN_STUB_DIR/connections.json"
}

wait_for() {  # wait_for <command>...: poll for up to 10 s until the command succeeds
  local i
  for (( i = 0; i < 200; i++ )); do
    "$@" > /dev/null 2>&1 && return 0
    sleep 0.05
  done
  return 1
}

drop_line() {  # drop_line <slug> [true|false]: what the daemon logs for a tunnel it ends; true = dropped, reconnect needed
  printf '2026-09-09T07:00:00.000000Z  INFO ThreadId(29) connection: LocalNet: session ended reconnect_needed=%s profile=%s endpoint_id=cvpn-endpoint-0123\n' \
    "${2:-true}" "$1"
}

start_watch() {  # start_watch <logdir>: vpn watch in the background, output in $VPN_STUB_DIR/watch.out
  VPN_LOG_DIR="$1" VPN_WATCH_SETTLE=0.3 VPN_WATCH_IDLE=0.2 "$root/vpn" watch > "$VPN_STUB_DIR/watch.out" 2>&1 &
  watch_pid=$!
  wait_for grep -q "Watching" "$VPN_STUB_DIR/watch.out"
}

stop_watch() {
  kill "$watch_pid" 2> /dev/null
  wait "$watch_pid" 2> /dev/null
}

run_vpn() {  # runs vpn, captures combined output in $out and exit code in $rc
  out=$("$root/vpn" "$@" 2>&1)
  rc=$?
}

calls() {  # invocations of a stub subcommand, e.g. `calls connect` -> "connect --profile-name dev"
  grep "^$1 " "$VPN_STUB_DIR/calls.log" || true
}

assert_eq() {  # actual expected label
  if [[ "$1" == "$2" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: %q\n  actual:   %q\n' "$3" "$2" "$1"
  fi
}

assert_contains() {  # haystack needle label
  if [[ "$1" == *"$2"* ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected to contain: %q\n  actual: %q\n' "$3" "$2" "$1"
  fi
}

test_case() {  # label function
  echo "- $1"
  setup
  "$2"
  rm -rf "$VPN_STUB_DIR"
}

# --- cases -------------------------------------------------------------------

t_version() {
  run_vpn --version
  assert_eq "$rc" 0 "version exit code"
  assert_eq "$out" "aws-vpn 0.1.0" "version output"
}

t_help() {
  run_vpn --help
  assert_eq "$rc" 0 "help exit code"
  assert_contains "$out" "Usage: vpn" "help mentions usage"
  assert_contains "$out" "prompt" "help lists prompt"
  assert_contains "$out" "watch" "help lists watch"
}

t_list_order() {
  connected stage
  run_vpn list
  assert_eq "$rc" 0 "list exit code"
  assert_eq "$out" $'○ dev\n● stage\n○ prod\n○ prod-us' "list follows imported-at order with markers"
}

t_unknown_slug() {
  run_vpn nope
  assert_eq "$rc" 1 "unknown slug exit code"
  assert_contains "$out" "Unknown profile 'nope'" "unknown slug message"
  assert_contains "$out" "dev stage prod prod-us" "unknown slug lists valid ones"
}

t_daemon_down() {
  touch "$VPN_STUB_DIR/fail"
  run_vpn list
  assert_eq "$rc" 1 "daemon down exit code"
  assert_contains "$out" "AWS VPN Client daemon not reachable: systemctl status aws-client-vpn-daemon" "daemon down hint"
}

t_cli_error_json() {
  echo "Maximum number of connections reached" > "$VPN_STUB_DIR/error-connect"
  run_vpn dev
  assert_eq "$rc" 1 "CLI error exit code"
  assert_contains "$out" "✗ Maximum number of connections reached" "CLI error message shown verbatim"
}

t_status_none() {
  run_vpn status
  assert_eq "$rc" 0 "status exit code when idle"
  assert_eq "$out" "> Not connected" "status idle output"
}

t_status_connected() {
  connected prod-us dev
  run_vpn status
  assert_eq "$rc" 0 "status exit code"
  assert_eq "$out" $'✓ Connected to dev (eu-central-1) 12:34\n✓ Connected to prod-us (us-east-2) 12:34' "status lines in import order with region and uptime"
}

t_status_long_uptime() {
  connected dev
  VPN_NOW=1788940817 run_vpn status
  assert_eq "$out" "✓ Connected to dev (eu-central-1) 01:00:17" "uptime over an hour uses HH:MM:SS"
}

t_connect() {
  printf 'WaitingForIdentity\nConnecting\nConnected\n' > "$VPN_STUB_DIR/status-sequence"
  run_vpn dev
  assert_eq "$rc" 0 "connect exit code"
  assert_eq "$(calls connect)" "connect --profile-name dev" "connect called once for dev"
  assert_contains "$out" "==> Connecting to dev" "connect step line"
  assert_contains "$out" "> Waiting for browser SSO" "SSO wait message"
  assert_contains "$out" "> Establishing tunnel" "tunnel message"
  assert_contains "$out" "✓ Connected to dev (eu-central-1)" "connect success line"
}

t_connect_messages_once() {
  printf 'Connecting\nConnecting\nConnecting\nConnected\n' > "$VPN_STUB_DIR/status-sequence"
  run_vpn dev
  assert_eq "$(grep -c 'Establishing tunnel' <<< "$out")" 1 "repeated status printed once"
}

t_connect_timeout() {
  printf 'Connecting\n' > "$VPN_STUB_DIR/status-sequence"
  run_vpn dev
  assert_eq "$rc" 1 "timeout exit code"
  assert_contains "$out" "Timed out after 2s waiting for dev" "timeout message"
  assert_eq "$(calls disconnect)" "disconnect --profile-name dev" "timeout cancels the attempt"
}

t_connect_failure_status() {
  printf 'Connecting\nFailed\n' > "$VPN_STUB_DIR/status-sequence"
  run_vpn dev
  assert_eq "$rc" 1 "failure exit code"
  assert_contains "$out" "✗ Connection to dev failed: Failed" "failure message carries the status"
}

t_toggle_disconnect() {
  connected dev
  run_vpn dev
  assert_eq "$rc" 0 "toggle disconnect exit code"
  assert_eq "$(calls disconnect)" "disconnect --profile-name dev" "disconnect called for dev"
  assert_eq "$(calls connect)" "" "connect not called"
  assert_contains "$out" "✓ Disconnected from dev (was connected 12:34)" "disconnect message with uptime"
}

t_all() {
  connected stage
  run_vpn all
  assert_eq "$rc" 0 "all exit code"
  assert_eq "$(calls connect | awk '{print $3}' | paste -sd,)" "dev,prod,prod-us" "all connects missing profiles in import order"
  assert_contains "$out" "> Already connected to stage" "all reports already connected"
}

t_disconnect_all() {
  connected dev stage
  run_vpn disconnect all
  assert_eq "$rc" 0 "disconnect all exit code"
  assert_eq "$(calls disconnect | awk '{print $3}' | paste -sd,)" "dev,stage" "disconnect all hits every active profile"
}

t_disconnect_all_idle() {
  run_vpn down all
  assert_eq "$rc" 0 "disconnect all idle exit code"
  assert_eq "$out" "> Not connected" "disconnect all idle output"
}

t_disconnect_single_implicit() {
  connected prod
  run_vpn disconnect
  assert_eq "$(calls disconnect)" "disconnect --profile-name prod" "sole active profile disconnected without argument"
}

t_disconnect_picker() {
  connected dev stage
  out=$(printf '2\n' | VPN_NO_FZF=1 "$root/vpn" disconnect 2>&1)
  rc=$?
  assert_eq "$rc" 0 "picker disconnect exit code"
  assert_eq "$(calls disconnect)" "disconnect --profile-name stage" "picker choice 2 disconnects stage"
}

t_disconnect_named() {
  connected dev
  run_vpn disconnect dev
  assert_eq "$(calls disconnect)" "disconnect --profile-name dev" "named disconnect"
}

t_disconnect_named_idle() {
  run_vpn disconnect dev
  assert_eq "$rc" 1 "named disconnect of idle profile exit code"
  assert_contains "$out" "✗ Not connected to dev" "named disconnect of idle profile message"
}

t_prompt_none() {
  run_vpn prompt
  assert_eq "$rc" 0 "prompt idle exit code"
  assert_eq "$out" "" "prompt idle prints nothing"
}

t_prompt_some() {
  connected stage dev
  run_vpn prompt
  assert_eq "$out" "🔒dev,stage" "prompt lists active slugs in import order"
}

t_prompt_all() {
  connected dev stage prod prod-us
  run_vpn prompt
  assert_eq "$out" "🔒all" "prompt shows all"
}

t_prompt_daemon_down() {
  touch "$VPN_STUB_DIR/fail"
  run_vpn prompt
  assert_eq "$rc" 0 "prompt exit code with daemon down"
  assert_eq "$out" "" "prompt silent with daemon down"
}

t_picker_connect() {
  connected dev
  out=$(printf '2\n' | VPN_NO_FZF=1 "$root/vpn" 2>&1)
  rc=$?
  assert_eq "$rc" 0 "picker exit code"
  assert_contains "$out" "● dev 12:34" "picker marks connected with uptime"
  assert_contains "$out" "○ stage" "picker marks disconnected"
  assert_eq "$(calls connect)" "connect --profile-name stage" "picker choice 2 connects stage"
}

t_picker_disconnect() {
  connected dev
  out=$(printf '1\n' | VPN_NO_FZF=1 "$root/vpn" 2>&1)
  rc=$?
  assert_eq "$(calls disconnect)" "disconnect --profile-name dev" "picker choice 1 disconnects dev"
}

t_picker_cancel() {
  out=$(VPN_NO_FZF=1 "$root/vpn" 2>&1 < /dev/null)
  rc=$?
  assert_eq "$rc" 0 "cancelled picker exits 0"
  assert_eq "$(calls connect)$(calls disconnect)" "" "cancelled picker does nothing"
}

t_logs_filtered() {
  local logdir
  logdir=$(mktemp -d)
  printf 'x profile=dev one\ny profile=stage two\nz profile=dev three\n' > "$logdir/aws_vpn_client_daemon_20260909.log"
  out=$(VPN_LOG_DIR="$logdir" timeout 0.5 "$root/vpn" logs dev 2>&1)
  rc=$?
  rm -rf "$logdir"
  assert_eq "$rc" 124 "logs keeps tailing until killed"
  assert_contains "$out" "profile=dev one" "logs shows dev lines"
  assert_contains "$out" "profile=dev three" "logs shows later dev lines"
  assert_eq "$(grep -c 'profile=stage' <<< "$out")" 0 "logs filters other profiles"
}

t_logs_missing() {
  local logdir
  logdir=$(mktemp -d)
  out=$(VPN_LOG_DIR="$logdir" "$root/vpn" logs 2>&1)
  rc=$?
  rm -rf "$logdir"
  assert_eq "$rc" 1 "logs exit code without log file"
  assert_contains "$out" "No daemon log found in $logdir" "logs missing message"
}

t_completion_first_word() {
  # shellcheck source=/dev/null
  source "$root/vpn.bash"
  COMP_WORDS=(vpn "") COMP_CWORD=1 COMPREPLY=()
  _vpn_complete
  local joined; joined=$(printf '%s\n' "${COMPREPLY[@]}" | sort | paste -sd' ')
  assert_contains "$joined" "dev" "completion offers slugs"
  assert_contains "$joined" "status" "completion offers commands"
  assert_contains "$joined" "prompt" "completion offers prompt"
  assert_contains "$joined" "watch" "completion offers watch"
}

t_completion_disconnect_arg() {
  # shellcheck source=/dev/null
  source "$root/vpn.bash"
  COMP_WORDS=(vpn disconnect "") COMP_CWORD=2 COMPREPLY=()
  _vpn_complete
  local joined; joined=$(printf '%s\n' "${COMPREPLY[@]}" | sort | paste -sd' ')
  assert_eq "$joined" "all dev prod prod-us stage" "disconnect completes slugs and all"
}

t_completion_logs_arg() {
  # shellcheck source=/dev/null
  source "$root/vpn.bash"
  COMP_WORDS=(vpn logs p) COMP_CWORD=2 COMPREPLY=()
  _vpn_complete
  local joined; joined=$(printf '%s\n' "${COMPREPLY[@]}" | sort | paste -sd' ')
  assert_eq "$joined" "prod prod-us" "logs completes matching slugs only"
}

t_connect_no_stdin() {
  touch "$VPN_STUB_DIR/needs-stdin"
  out=$(sleep 3 | timeout 2 "$root/vpn" dev 2>&1)
  rc=$?
  assert_eq "$rc" 1 "connect does not hang on a CLI prompt"
  assert_contains "$out" "✗ Username required" "CLI prompt error surfaces as a message"
}

t_toggle_resets_half_open() {
  half_open prod WaitingForIdentity
  run_vpn prod
  assert_eq "$rc" 0 "reset and connect exit code"
  assert_eq "$(grep -E '^(connect|disconnect) ' "$VPN_STUB_DIR/calls.log" | paste -sd,)" \
    "disconnect --profile-name prod,connect --profile-name prod" "half-open profile is reset before connect"
  assert_contains "$out" "! prod is half-open (WaitingForIdentity), resetting it" "reset warning"
  assert_contains "$out" "✓ Connected to prod (eu-central-1)" "connected after reset"
}

t_reset_fails() {
  half_open prod Reconnecting
  echo "boom" > "$VPN_STUB_DIR/error-disconnect"
  run_vpn prod
  assert_eq "$rc" 1 "failed reset exit code"
  assert_contains "$out" "✗ Could not reset prod; restart the daemon: sudo systemctl restart aws-client-vpn-daemon" "failed reset hint"
  assert_eq "$(calls connect)" "" "no connect after a failed reset"
}

t_all_resets_half_open() {
  connected dev
  half_open prod WaitingForIdentity
  run_vpn all
  assert_eq "$rc" 0 "all with half-open exit code"
  assert_eq "$(calls disconnect)" "disconnect --profile-name prod" "all resets only the half-open profile"
  assert_eq "$(calls connect | awk '{print $3}' | paste -sd,)" "stage,prod,prod-us" "all connects the rest"
}

t_status_half_open() {
  connected dev
  half_open prod WaitingForIdentity
  run_vpn status
  assert_eq "$rc" 0 "status with half-open exit code"
  assert_eq "$out" $'✓ Connected to dev (eu-central-1) 12:34\n! prod is half-open (WaitingForIdentity), not connected; vpn prod resets it' "status flags half-open"
}

t_status_only_half_open() {
  half_open prod-us Reconnecting
  run_vpn status
  assert_eq "$out" $'> Not connected\n! prod-us is half-open (Reconnecting), not connected; vpn prod-us resets it' "status idle plus half-open"
}

t_list_half_open() {
  half_open prod WaitingForIdentity
  run_vpn list
  assert_eq "$out" $'○ dev\n○ stage\n○ prod\n○ prod-us' "half-open is not shown as connected"
}

t_disconnect_named_half_open() {
  half_open prod WaitingForIdentity
  run_vpn disconnect prod
  assert_eq "$rc" 0 "disconnect half-open exit code"
  assert_eq "$(calls disconnect)" "disconnect --profile-name prod" "half-open profile can be disconnected"
}

t_disconnect_all_half_open() {
  connected dev
  half_open prod Reconnecting
  run_vpn disconnect all
  assert_eq "$(calls disconnect | awk '{print $3}' | paste -sd,)" "dev,prod" "disconnect all clears half-open too"
}

t_all_half_open_later_in_order() {
  half_open prod WaitingForIdentity   # the daemon refuses dev and stage too while prod waits
  run_vpn all
  assert_eq "$rc" 0 "all with a later half-open profile exit code"
  assert_eq "$(grep -E '^(connect|disconnect) ' "$VPN_STUB_DIR/calls.log" | awk '{print $1 ":" $3}' | paste -sd,)" \
    "disconnect:prod,connect:dev,connect:stage,connect:prod,connect:prod-us" "half-open profile is reset before the first connect"
}

t_toggle_resets_other_half_open() {
  half_open prod WaitingForIdentity
  run_vpn prod-us
  assert_eq "$rc" 0 "connect next to a half-open profile exit code"
  assert_eq "$(grep -E '^(connect|disconnect) ' "$VPN_STUB_DIR/calls.log" | paste -sd,)" \
    "disconnect --profile-name prod,connect --profile-name prod-us" "the half-open profile is reset, the asked one connected"
  assert_contains "$out" "! prod is half-open (WaitingForIdentity), resetting it" "reset warning names the blocking profile"
}

t_status_half_open_stdout() {
  half_open prod WaitingForIdentity
  out=$("$root/vpn" status 2> /dev/null)
  assert_contains "$out" "! prod is half-open (WaitingForIdentity)" "half-open line survives a dropped stderr"
}

t_lock_not_inherited() {
  half_open prod WaitingForIdentity
  run_vpn all
  run_vpn disconnect all
  assert_eq "$(cat "$VPN_STUB_DIR/lock-fd-leaks" 2> /dev/null)" "" "the CLI never inherits the lock"
}

t_toggle_waits_for_lock() {
  local holder
  ( flock 9; touch "$VPN_STUB_DIR/held"; sleep 0.5; connected prod ) 9>> "$VPN_LOCK_FILE" &
  holder=$!
  wait_for test -e "$VPN_STUB_DIR/held"
  run_vpn prod   # connect is the intent: prod is down when the command starts
  wait "$holder"
  assert_eq "$rc" 0 "waiting connect exit code"
  assert_contains "$out" "> Waiting for another vpn command to finish..." "says that it waits"
  assert_contains "$out" "> Already connected to prod" "does not toggle off what came up meanwhile"
  assert_eq "$(calls connect)$(calls disconnect)" "" "no connect or disconnect after the wait"
}

t_watch_reconnects() {
  local logdir log
  logdir=$(mktemp -d)
  log="$logdir/aws_vpn_client_daemon_20260909.log"
  drop_line stage > "$log"            # older than the watcher: must not be replayed
  half_open prod WaitingForIdentity   # what a drop leaves behind: one profile waits, the others are gone
  start_watch "$logdir"
  { drop_line dev false; drop_line prod; drop_line prod-us; } >> "$log"
  wait_for grep -q "Reconnected prod prod-us" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch reports both profiles reconnected"
  stop_watch
  rm -rf "$logdir"
  assert_eq "$(grep -E '^(connect|disconnect) ' "$VPN_STUB_DIR/calls.log" | paste -sd,)" \
    "disconnect --profile-name prod,connect --profile-name prod,connect --profile-name prod-us" \
    "watch resets the waiting profile and reconnects only what the daemon dropped"
  assert_contains "$(cat "$VPN_STUB_DIR/notify.log" 2> /dev/null)" "VPN reconnected" "watch notifies"
  assert_eq "$(cat "$VPN_STUB_DIR/lock-fd-leaks" 2> /dev/null)" "" "watch keeps the lock from the CLI"
}

t_watch_skips_reconnected() {
  local logdir log
  logdir=$(mktemp -d)
  log="$logdir/aws_vpn_client_daemon_20260909.log"
  : > "$log"
  connected prod                      # reconnected by hand before the watcher got to it
  start_watch "$logdir"
  { drop_line prod; drop_line prod-us; } >> "$log"
  wait_for grep -q "Reconnected prod-us" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch reconnects the profile that is still down"
  stop_watch
  rm -rf "$logdir"
  assert_eq "$(grep -E '^(connect|disconnect) ' "$VPN_STUB_DIR/calls.log" | paste -sd,)" \
    "connect --profile-name prod-us" "watch leaves a connected profile alone"
}

t_watch_stops_at_failure() {
  local logdir log
  logdir=$(mktemp -d)
  log="$logdir/aws_vpn_client_daemon_20260909.log"
  : > "$log"
  echo "boom" > "$VPN_STUB_DIR/error-connect"
  start_watch "$logdir"
  { drop_line prod; drop_line prod-us; } >> "$log"
  wait_for grep -q "Could not reconnect prod prod-us" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch reports what it could not reconnect"
  assert_eq "$(calls connect)" "connect --profile-name prod" "watch stops at the first failure"
  assert_contains "$(cat "$VPN_STUB_DIR/notify.log" 2> /dev/null)" "VPN not reconnected" "watch notifies about the failure"
  rm -f "$VPN_STUB_DIR/error-connect"
  drop_line stage >> "$log"
  wait_for grep -q "Reconnected stage" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch keeps running after a failure"
  stop_watch
  rm -rf "$logdir"
}

t_watch_follows_new_log_files() {
  local logdir
  logdir=$(mktemp -d)
  start_watch "$logdir"               # no log file yet
  drop_line dev > "$logdir/aws_vpn_client_daemon_20260909.log"
  wait_for grep -q "Reconnected dev" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch picks up the first log file"
  drop_line stage > "$logdir/aws_vpn_client_daemon_20260910.log"
  wait_for grep -q "Reconnected stage" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch moves on to a newer log file"
  stop_watch
  rm -rf "$logdir"
}

t_watch_survives_rotation() {
  local logdir log
  logdir=$(mktemp -d)
  log="$logdir/aws_vpn_client_daemon_20260909.log"
  drop_line stage > "$log"
  start_watch "$logdir"
  mv "$log" "$log.1"                  # the daemon rotates by size under the same name
  drop_line dev > "$log"
  wait_for grep -q "Reconnected dev" "$VPN_STUB_DIR/watch.out"
  assert_eq "$?" 0 "watch reads on after the log is rotated"
  stop_watch
  rm -rf "$logdir"
  assert_eq "$(calls connect)" "connect --profile-name dev" "rotation does not replay or lose a drop"
}

test_case "prints version" t_version
test_case "prints help" t_help
test_case "list follows import order" t_list_order
test_case "rejects unknown slug" t_unknown_slug
test_case "reports daemon down" t_daemon_down
test_case "maps CLI error JSON" t_cli_error_json
test_case "status when idle" t_status_none
test_case "status with connections" t_status_connected
test_case "status uptime over an hour" t_status_long_uptime
test_case "connect polls to Connected" t_connect
test_case "connect prints each status once" t_connect_messages_once
test_case "connect times out and cancels" t_connect_timeout
test_case "connect fails on unknown status" t_connect_failure_status
test_case "toggle disconnects an active profile" t_toggle_disconnect
test_case "connect never inherits stdin" t_connect_no_stdin
test_case "all connects what is down" t_all
test_case "disconnect all" t_disconnect_all
test_case "disconnect all when idle" t_disconnect_all_idle
test_case "disconnect without argument, one active" t_disconnect_single_implicit
test_case "disconnect without argument, picker" t_disconnect_picker
test_case "disconnect named profile" t_disconnect_named
test_case "disconnect named idle profile" t_disconnect_named_idle
test_case "prompt idle" t_prompt_none
test_case "prompt some connected" t_prompt_some
test_case "prompt all connected" t_prompt_all
test_case "prompt daemon down" t_prompt_daemon_down
test_case "picker connects the chosen profile" t_picker_connect
test_case "picker disconnects the chosen profile" t_picker_disconnect
test_case "picker cancel does nothing" t_picker_cancel
test_case "logs filtered by profile" t_logs_filtered
test_case "logs without a log file" t_logs_missing
test_case "completion of first word" t_completion_first_word
test_case "completion after disconnect" t_completion_disconnect_arg
test_case "completion after logs" t_completion_logs_arg
test_case "toggle resets a half-open profile" t_toggle_resets_half_open
test_case "failed reset points at the daemon" t_reset_fails
test_case "all resets a half-open profile" t_all_resets_half_open
test_case "status flags half-open profiles" t_status_half_open
test_case "status idle with a half-open profile" t_status_only_half_open
test_case "list does not count half-open as connected" t_list_half_open
test_case "disconnect a half-open profile" t_disconnect_named_half_open
test_case "disconnect all includes half-open" t_disconnect_all_half_open
test_case "all resets a half-open profile that comes later" t_all_half_open_later_in_order
test_case "toggle resets another half-open profile" t_toggle_resets_other_half_open
test_case "status prints half-open on stdout" t_status_half_open_stdout
test_case "lock is not passed to the CLI" t_lock_not_inherited
test_case "toggle waits for the lock and keeps the intent" t_toggle_waits_for_lock
test_case "watch reconnects dropped profiles" t_watch_reconnects
test_case "watch skips a profile that is back" t_watch_skips_reconnected
test_case "watch stops at the first failure and keeps running" t_watch_stops_at_failure
test_case "watch follows new log files" t_watch_follows_new_log_files
test_case "watch survives log rotation" t_watch_survives_rotation

echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))

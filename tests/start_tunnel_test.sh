#!/usr/bin/env bash
# No real tunnel, network namespace or signal is needed.
set -euo pipefail
source "$(dirname "$0")/../start-tunnel.sh"
SCRIPT_DIR="$(mktemp -d)"
trap 'rm -f -- "$SCRIPT_DIR"/tunnel.{cloudflared,ngrok}.{pid,log}; rmdir -- "$SCRIPT_DIR"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }
kill() { fail "unexpected signal $*"; }
sudo() { fail "unexpected sudo $*"; }
pkill_by_tool() { fail "unexpected process search $*"; }
ready_tools() { echo ngrok; }
if do_start cloudflared 2>/dev/null; then fail 'ignored explicit selection'; fi
[[ "$(resolve_tools ngrok fg)" == 'ngrok fg' ]] || fail 'lost foreground selection'
echo 'PASS explicit tool selection'
# On Linux validate real /proc metadata with this script's own PID.
if [[ "$(uname -s)" == Linux ]]; then
    (
        tool_bin() { echo "$0"; }
        printf '%s %s\n' "$$" "$(process_start "$$")" > "$(tool_pid_file ngrok)"
        [[ "$(get_pid ngrok)" == "$$" ]] || fail 'valid PID was not recognized'
        tool_bin() { echo /unrelated/path/ngrok; }
        if is_running ngrok; then fail 'unexpected executable matched'; fi
    )
    rm -f -- "$(tool_pid_file ngrok)"
fi
do_stop ngrok
printf '777 41\n' > "$(tool_pid_file ngrok)"
process_start() { echo 42; }
stop_one ngrok
printf '%s\n' '-1' > "$(tool_pid_file ngrok)"
stop_one ngrok
echo 'PASS missing, reused and invalid PIDs receive no signal'
tool_bin() { echo /bin/true; }
nohup() { :; }
sleep() { :; }
get_pid() {
    local file pid stamp
    file="$(tool_pid_file "$1")"
    [[ -f "$file" ]] && read -r pid stamp < "$file" && [[ "$stamp" == 42 ]] || return 1
    echo "$pid"
}
CLOUDFLARED_TOKEN=fixture
NGROK_TOKEN=fixture
start_one cloudflared || fail 'cloudflared reported a false failure'
start_one ngrok || fail 'ngrok missing URL reported a false failure'
echo 'PASS background success without URL'
kill() {
    [[ "$1" == "$(get_pid ngrok)" ]] || fail 'wrong PID'
    rm -f -- "$(tool_pid_file ngrok)"
}
do_stop ngrok
is_running cloudflared || fail 'unselected tunnel stopped'
echo 'PASS stop targets the selected instance only'

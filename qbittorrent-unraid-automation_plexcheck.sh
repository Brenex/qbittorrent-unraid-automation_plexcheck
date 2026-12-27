#!/bin/bash
# Unraid User Scripts schedule: 0 3 * * 0,2,4
# Requires curl, flock, and the existing automation virtual environment.

PROJECT_DIR="${PROJECT_DIR:-/mnt/user/scripts/qbittorrent-unraid-automation}"
PYTHON="$PROJECT_DIR/.venv/bin/python3"
PLEX_URL="${PLEX_URL:-http://plex:32400/status/sessions}"
PLEX_TOKEN_FILE="${PLEX_TOKEN_FILE:-$PROJECT_DIR/.plex-token}"
LOCK_FILE="${LOCK_FILE:-/run/qbittorrent-unraid-automation.lock}"
CACHE_MOUNT="${CACHE_MOUNT:-/mnt/cache}"
USER_SHARE_MOUNT="${USER_SHARE_MOUNT:-/mnt/user}"
IGNORE_CACHE_FOLDERS="${IGNORE_CACHE_FOLDERS:-/mnt/cache/appdata,/mnt/cache/system,/mnt/cache/incomplete}"
MAX_ATTEMPTS=3
RETRY_DELAY=5

# Use the existing ping URL from PROJECT_DIR/.env, or set this environment variable.
HEALTHCHECKS_URL="${WRAPPER_HEALTHCHECKS_URL:-${HEALTHCHECKS_URL:-}}"
# Intentional Plex skips are healthy by default. Set to "fail" to alert on them.
HEALTHCHECKS_SKIP_STATUS="${HEALTHCHECKS_SKIP_STATUS:-success}"
health_mode="run"
health_outcome="FAILED"
health_reason="Wrapper exited before completing its current stage."
health_endpoint="fail"
health_stage="startup"
health_started=$SECONDS
health_run_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null)
work_dir=""
run_log=""
status_helper=""
fifo_fd=""
automation_pid=""
output_pid=""

read_dotenv_url() {
    local env_file=$1 line key val hc_url="" wrapper_url=""
    [[ -r $env_file ]] || return 1
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?(WRAPPER_HEALTHCHECKS_URL|HEALTHCHECKS_URL)[[:space:]]*=(.*)$ ]] || continue
        key=${BASH_REMATCH[2]}
        val=${BASH_REMATCH[3]}
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ $val =~ ^\"([^\"]*)\"([[:space:]]*(#.*)?)?$ ]]; then
            val=${BASH_REMATCH[1]}
        elif [[ $val =~ ^\'([^\']*)\'([[:space:]]*(#.*)?)?$ ]]; then
            val=${BASH_REMATCH[1]}
        else
            val=${val%%[[:space:]]#*}
            val="${val%"${val##*[![:space:]]}"}"
        fi
        if [[ $key == WRAPPER_HEALTHCHECKS_URL ]]; then
            wrapper_url=$val
        else
            hc_url=$val
        fi
    done < "$env_file"
    printf '%s' "${wrapper_url:-$hc_url}"
}

MONITOR_PYTHON="$PYTHON"
[[ -x $MONITOR_PYTHON ]] || MONITOR_PYTHON=$(command -v python3 || true)
if [[ -z $HEALTHCHECKS_URL && -x $MONITOR_PYTHON ]]; then
    HEALTHCHECKS_URL=$("$MONITOR_PYTHON" -I -c '
from pathlib import Path
import sys

def parse_dotenv(path):
    result = {}
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return result
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if val[:1] in ("'\''", "\""):
            quote = val[0]
            end = val.find(quote, 1)
            if end != -1:
                val = val[1:end]
        elif " #" in val:
            val = val.split(" #", 1)[0].strip()
        if key:
            result[key] = val
    return result

try:
    from dotenv import dotenv_values
    values = dotenv_values(sys.argv[1])
except ImportError:
    values = parse_dotenv(sys.argv[1])
print(values.get("WRAPPER_HEALTHCHECKS_URL") or values.get("HEALTHCHECKS_URL") or "")
' "$PROJECT_DIR/.env" 2>/dev/null)
fi
if [[ -z $HEALTHCHECKS_URL ]]; then
    HEALTHCHECKS_URL=$(read_dotenv_url "$PROJECT_DIR/.env" 2>/dev/null || true)
fi

health_body() {
    local code=$1 body_status=1
    if [[ -x $MONITOR_PYTHON ]]; then
        HC_MODE="$health_mode" HC_STAGE="$health_stage" HC_OUTCOME="$health_outcome" \
        HC_REASON="$health_reason" HC_CODE="$code" HC_DURATION="$((SECONDS-health_started))" \
        HC_RUN_ID="$health_run_id" HC_URL="$HEALTHCHECKS_URL" \
        "$MONITOR_PYTHON" -I - "$PROJECT_DIR" "$run_log" "$PLEX_TOKEN_FILE" <<'BODY'
from datetime import datetime
import os
from pathlib import Path
import re
import socket
import sys

def parse_dotenv(path):
    result = {}
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return result
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if val[:1] in ("'", '"'):
            quote = val[0]
            end = val.find(quote, 1)
            if end != -1:
                val = val[1:end]
        elif " #" in val:
            val = val.split(" #", 1)[0].strip()
        if key:
            result[key] = val
    return result

env = os.environ
values = list(env.items())
dotenv_path = Path(sys.argv[1]) / ".env"
try:
    from dotenv import dotenv_values
    values.extend(dotenv_values(dotenv_path).items())
except ImportError:
    values.extend(parse_dotenv(dotenv_path).items())
try:
    values.append(("PLEX_TOKEN", Path(sys.argv[3]).read_text().strip()))
except OSError:
    pass
output = ""
if sys.argv[2]:
    try:
        with open(sys.argv[2], "rb") as stream:
            stream.seek(0, 2)
            stream.seek(max(0, stream.tell() - 64000))
            output = stream.read(64000).decode("utf-8", errors="replace")
    except OSError:
        pass
errors = [line for line in output.splitlines() if re.search(r"\b(?:ERROR|CRITICAL)\b", line)]
detail = errors[-1] if errors else "(no automation error line captured)"
body = (
    f"Outcome: {env['HC_OUTCOME']}\nReason: {env['HC_REASON']}\n"
    f"Stage: {env['HC_STAGE']}\nMode: {env['HC_MODE']}\n"
    f"Host: {socket.gethostname()}\nRun ID: {env['HC_RUN_ID']}\n"
    f"Time: {datetime.now().astimezone().isoformat(timespec='seconds')}\n"
    f"Duration: {env['HC_DURATION']} seconds\nExit code: {env['HC_CODE']}\n"
    f"Latest automation error: {detail}\n\nRecent automation output:\n{output}"
)
non_secrets = {"true", "false", "yes", "no", "on", "off", "null", "none"}
secrets = {
    text for k, v in values
    if v is not None
    and re.search(r"PASSWORD|PASSKEY|TOKEN|SECRET|WEBHOOK|API_KEY|HEALTHCHECKS_URL|HC_URL", k, re.I)
    for text in (str(v).strip(),)
    if len(text) >= 4 and text.casefold() not in non_secrets
}
for secret in sorted(secrets, key=len, reverse=True):
    body = body.replace(secret, "[redacted]")
body = re.sub(r"\b(?:https?|udp)://[^\s'\"<>]+", "[redacted URL]", body)
body = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", body)
sys.stdout.buffer.write(body.encode("utf-8")[:95000])
BODY
        body_status=$?
    fi
    if (( body_status != 0 )); then
        printf 'Outcome: %s\nReason: %s\nStage: %s\nExit code: %s\n' \
            "$health_outcome" "$health_reason" "$health_stage" "$code"
    fi
}

health_ping() {
    local suffix=$1 code=$2 url reply
    if [[ $suffix == start ]]; then
        local health_outcome="STARTED"
        local health_reason="Wrapper acquired the lock and is checking recovery and Mover prerequisites."
    fi
    [[ -n $HEALTHCHECKS_URL ]] || return 0
    url="${HEALTHCHECKS_URL%/}"
    [[ -z $suffix ]] || url+="/$suffix"
    [[ -z $health_run_id ]] || url+="?rid=$health_run_id"
    reply=$(health_body "$code" | curl --disable --silent --fail \
        --connect-timeout 5 --max-time 10 \
        --header 'Content-Type: text/plain; charset=utf-8' \
        --data-binary @- "$url")
    if (( $? != 0 )) || [[ $reply != OK ]]; then
        printf 'Warning: Healthchecks did not acknowledge the notification.\n' >&2
    fi
    return 0
}

finish() {
    local code=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [[ -n $fifo_fd ]]; then
        exec {fifo_fd}>&- 2>/dev/null
        fifo_fd=""
    fi
    if (( code != 0 )) && [[ $health_outcome != SKIPPED ]]; then
        health_outcome="FAILED"
    fi
    health_ping "$health_endpoint" "$code"
    [[ -z $status_helper ]] || rm -f -- "$status_helper"
    [[ -z $work_dir ]] || rm -rf -- "$work_dir"
    return "$code"
}

interrupted() {
    local code=$1
    trap '' HUP INT TERM
    health_outcome="FAILED"
    health_reason="Wrapper interrupted by a signal. Check Mover status before recovery."
    if [[ -n $automation_pid ]]; then
        kill -TERM "$automation_pid" 2>/dev/null
        wait "$automation_pid"
        automation_pid=""
    fi
    if [[ -n $fifo_fd ]]; then
        exec {fifo_fd}>&- 2>/dev/null
        fifo_fd=""
    fi
    if [[ -n $output_pid ]]; then
        wait "$output_pid"
        output_pid=""
    fi
    exit "$code"
}
trap finish EXIT
trap 'interrupted 129' HUP
trap 'interrupted 130' INT
trap 'interrupted 143' TERM

check_only=false
recover_only=false
mover_options=()
case "$#:${1:-}" in
    # User Scripts passes one empty argument when its argument box is blank.
    0:|1:) ;;
    1:--check-only) check_only=true; health_mode="check-only"; health_endpoint="log" ;;
    1:--dry-run) mover_options+=(--dry-run); health_mode="dry-run"; health_endpoint="log" ;;
    1:--recover) recover_only=true; mover_options+=(--recover); health_mode="recover" ;;
    *)
        health_reason="Invalid wrapper arguments."
        printf 'Usage: %s [--check-only | --dry-run | --recover]\n' "$0" >&2
        exit 2
        ;;
esac

if [[ $HEALTHCHECKS_SKIP_STATUS != success && $HEALTHCHECKS_SKIP_STATUS != fail ]]; then
    health_reason="HEALTHCHECKS_SKIP_STATUS must be success or fail."
    printf 'Error: %s\n' "$health_reason" >&2
    exit 1
fi
if [[ -z $HEALTHCHECKS_URL ]]; then
    printf 'Warning: Set HEALTHCHECKS_URL in the project .env to enable monitoring.\n' >&2
fi

check_plex() (
    local token response_file attempt curl_status http_status active_videos

    if [[ ! -x $PYTHON ]]; then
        printf 'Error: Python interpreter is unavailable at %s.\n' "$PYTHON" >&2
        return 1
    fi
    if [[ ! -f $PLEX_TOKEN_FILE ]] || ! token=$(<"$PLEX_TOKEN_FILE"); then
        printf 'Error: Could not read the Plex token from %s.\n' "$PLEX_TOKEN_FILE" >&2
        return 1
    fi
    if [[ -z $token || $token == *$'\n'* || $token == *$'\r'* ]]; then
        printf 'Error: The Plex token file must contain a single nonempty line.\n' >&2
        return 1
    fi
    if ! response_file=$(mktemp); then
        printf 'Error: Could not create a temporary file for the Plex response.\n' >&2
        return 1
    fi
    trap 'rm -f -- "$response_file"' EXIT

    for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
        # Supply the token through stdin and keep response bodies out of logs.
        http_status=$(curl --disable --silent --fail --max-time 5 \
            --header @- --header 'Accept: application/xml' \
            --output "$response_file" --write-out '%{http_code}' \
            "$PLEX_URL" <<< "X-Plex-Token: $token")
        curl_status=$?
        if (( curl_status == 0 )) && [[ $http_status == 200 ]]; then
            break
        fi

        printf 'Plex request failed on attempt %s/%s (curl %s, HTTP %s).\n' \
            "$attempt" "$MAX_ATTEMPTS" "$curl_status" "${http_status:-unavailable}" >&2
        if (( attempt == MAX_ATTEMPTS )); then
            return 1
        fi
        # Retry transport failures, timeouts, rate limits, and server errors.
        # Other HTTP responses, including rejected credentials, block the run.
        if (( curl_status == 0 || curl_status == 22 )) &&
           [[ $http_status != 408 && $http_status != 429 && $http_status != 5?? ]]; then
            return 1
        fi
        sleep "$RETRY_DELAY"
    done

    if ! active_videos=$("$PYTHON" -I -c '
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.stdin.buffer).getroot()
if root.tag != "MediaContainer" or int(root.get("size", "-1")) != len(root):
    sys.exit(1)
print(sum(child.tag == "Video" for child in root))
' < "$response_file" 2>/dev/null); then
        printf 'Error: Plex returned an invalid sessions document.\n' >&2
        return 1
    fi

    if (( active_videos > 0 )); then
        printf 'Active Plex video sessions: %s.\n' "$active_videos"
        return 10
    fi
    printf 'Plex has no active video sessions.\n'
)

if "$check_only"; then
    health_stage="plex"
    if work_dir=$(mktemp -d /tmp/qbt-mover.XXXXXXXX 2>/dev/null); then
        run_log="$work_dir/output.log"
        check_plex > "$work_dir/plex.log" 2>&1
        plex_status=$?
        cat "$work_dir/plex.log"
        cat "$work_dir/plex.log" >> "$run_log"
    else
        work_dir=""
        check_plex
        plex_status=$?
    fi
    case "$plex_status" in
        0) health_outcome="SUCCESS"; health_reason="Plex-only check passed." ;;
        10) health_outcome="SKIPPED"; health_reason="Plex video sessions are active." ;;
        *) health_reason="Plex check failed. Review the User Scripts output." ;;
    esac
    exit "$plex_status"
fi

health_stage="lock"
health_reason="Could not open or acquire the wrapper lock."

if ! { exec {lock_fd}>>"$LOCK_FILE"; }; then
    printf 'Error: Could not open the automation lock at %s.\n' "$LOCK_FILE" >&2
    exit 1
fi
flock --nonblock --conflict-exit-code 200 "$lock_fd"
case "$?" in
    0) ;;
    200)
        health_outcome="SKIPPED"
        health_reason="Another wrapper run holds the lock."
        health_endpoint="log"
        printf 'Another automation run holds the lock. Skipping.\n'
        exit 0
        ;;
    *)
        printf 'Error: Could not acquire the automation lock.\n' >&2
        exit 1
        ;;
esac

health_stage="setup"
health_reason="Automation interpreter is unavailable."
if [[ $health_mode != dry-run ]]; then
    health_ping start 0
fi
if [[ ! -x $PYTHON ]]; then
    printf 'Error: Python interpreter is unavailable at %s.\n' "$PYTHON" >&2
    exit 1
fi

health_reason="Could not create the temporary output capture."
if ! work_dir=$(mktemp -d /tmp/qbt-mover.XXXXXXXX); then
    printf 'Error: %s\n' "$health_reason" >&2
    exit 1
fi
run_log="$work_dir/output.log"
if ! mkfifo "$work_dir/output"; then
    printf 'Error: %s\n' "$health_reason" >&2
    exit 1
fi
health_reason="Could not prepare the Mover status helper."
if ! status_helper=$(mktemp /tmp/qbt-mover-status.XXXXXXXX); then
    printf 'Error: Could not create the Mover status helper.\n' >&2
    exit 1
fi

# Unraid 7.3.2 tests for a Mover PID file and exits silently (0=running, 1=idle),
# while other Unraid releases emit text status lines. The Python helper interface
# uses 0 for idle, 1 for active, and 2 for unrecognized status.
if ! cat > "$status_helper" <<'HELPER'
#!/bin/bash
status_output=$(/usr/local/sbin/mover status 2>&1)
native_status=$?
normalized=$(printf '%s\n' "$status_output" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
case "$native_status:$normalized" in
    0:|[01]:"mover: running"|[01]:"mover: is running"|[01]:"mover: already running"|[01]:"mover is running")
        exit 1 ;;
    1:|[01]:"mover: not running"|[01]:"mover is not running"|[01]:"mover: idle")
        exit 0 ;;
    *)
        exit 2 ;;
esac
HELPER
then
    printf 'Error: Could not write the Mover status helper.\n' >&2
    exit 1
fi
if ! chmod 700 "$status_helper"; then
    printf 'Error: Could not make the Mover status helper executable.\n' >&2
    exit 1
fi

run_python_command() {
    local automation_status output_status
    # Hold the FIFO open read-write in the parent while spawning both ends so
    # an early signal cannot strand the reader waiting for a writer.
    if ! exec {fifo_fd}<>"$work_dir/output"; then
        printf 'Error: Could not open the output capture pipe.\n' >&2
        return 1
    fi
    # Retain a bounded tail while keeping the original live console output.
    "$PYTHON" -I -u -c '
import os
from pathlib import Path
import sys

path = Path(sys.argv[1])
tail = bytearray(path.read_bytes() if path.exists() else b"")
while True:
    data = os.read(0, 8192)
    if not data:
        break
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()
    tail.extend(data)
    del tail[:-64000]
path.write_bytes(tail)
' "$run_log" < "$work_dir/output" {fifo_fd}>&- {lock_fd}>&- &
    output_pid=$!

    # One wrapper run owns the Healthchecks signals, including recovery and pruning.
    HEALTHCHECKS_URL="" PYTHONUNBUFFERED=1 \
    "$PYTHON" "$PROJECT_DIR/qbittorrent-unraid-automation.py" \
        "$@" \
        --healthchecks-url "" \
        > "$work_dir/output" 2>&1 {fifo_fd}>&- {lock_fd}>&- &
    automation_pid=$!
    exec {fifo_fd}>&-
    fifo_fd=""
    wait "$automation_pid"
    automation_status=$?
    automation_pid=""
    wait "$output_pid"
    output_status=$?
    output_pid=""
    if (( automation_status != 0 )); then
        printf 'Error: qBittorrent automation exited with status %s.\n' "$automation_status" >&2
    elif (( output_status != 0 )); then
        printf 'Error: Could not capture automation output.\n' >&2
        automation_status=1
    fi
    return "$automation_status"
}

run_mover_automation() {
    run_python_command mover \
        "$@" \
        --cache-mount "$CACHE_MOUNT" \
        --user-share-mount "$USER_SHARE_MOUNT" \
        --ignore-cache-folders "$IGNORE_CACHE_FOLDERS" \
        --mover-status-command "$status_helper"
}

run_prune_automation() {
    run_python_command prune "$@"
}

if "$recover_only"; then
    health_stage="recovery"
    health_reason="Manual Mover recovery failed. See the captured output."
    printf 'Recovering the earlier run. Waiting for verified Mover idle before restoring recorded torrents.\n'
    run_mover_automation --recover
    recovery_status=$?
    if (( recovery_status == 0 )); then
        health_outcome="SUCCESS"
        health_reason="Recovery command completed."
        health_endpoint=""
    fi
    exit "$recovery_status"
fi

# Normal runs restore any pending journal before consulting Plex. The existing
# Python recovery command verifies Mover idle and exits cleanly with no journal.
# Dry runs must not resume torrents or modify the recovery record.
if (( ${#mover_options[@]} == 0 )); then
    health_stage="recovery"
    health_reason="Automatic recovery failed. A new move was not started."
    printf 'Checking for pending Mover recovery.\n'
    run_mover_automation --recover
    recovery_status=$?
    if (( recovery_status != 0 )); then
        printf 'Recovery did not complete. Stopping before a new Mover run.\n' >&2
        exit "$recovery_status"
    fi
fi

health_stage="plex"
health_reason="Plex check failed. A new move was not started."
check_plex > "$work_dir/plex.log" 2>&1
plex_status=$?
cat "$work_dir/plex.log"
cat "$work_dir/plex.log" >> "$run_log"
case "$plex_status" in
    0) ;;
    10)
        health_outcome="SKIPPED"
        health_reason="Plex video sessions are active. Pruning and Mover were not started."
        if [[ $health_mode == run ]]; then
            health_endpoint=""
            [[ $HEALTHCHECKS_SKIP_STATUS == fail ]] && health_endpoint="fail"
        fi
        printf 'Skipping qBittorrent automation.\n'
        exit 0
        ;;
    *)
        printf 'Error: Skipping qBittorrent automation because Plex could not be checked.\n' >&2
        exit 1
        ;;
esac

health_stage="prune"
if [[ $health_mode == dry-run ]]; then
    health_reason="qBittorrent prune preview failed. Mover dry run was not started. See the captured output."
    printf 'Previewing unregistered torrent pruning (dry run).\n'
    run_prune_automation
else
    health_reason="qBittorrent prune failed. Mover was not started. See the captured output."
    printf 'Pruning unregistered torrents.\n'
    run_prune_automation --apply --delete-files
fi
prune_status=$?
if (( prune_status != 0 )); then
    exit "$prune_status"
fi

health_stage="mover"
health_reason="qBittorrent Mover automation failed. See the captured output."
printf 'Running qBittorrent Mover automation.\n'
run_mover_automation "${mover_options[@]}"
automation_status=$?
if (( automation_status != 0 )); then
    exit "$automation_status"
fi
health_outcome="SUCCESS"
if [[ $health_mode == dry-run ]]; then
    health_reason="qBittorrent prune preview and Mover dry run completed successfully."
    health_endpoint="log"
else
    health_reason="qBittorrent prune and Mover automation completed successfully."
    health_endpoint=""
fi
printf 'qBittorrent automation command completed successfully.\n'


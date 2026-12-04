#!/bin/bash
cat >&2 <<'NOTE'
vscreen service-check: live refusal cases of service mode. Only the owner runs it, after an install.
It opens:
  - the virtual display (`vscreen display start`), if it is not running; it stops it at the end only if this run started it;
  - three vscreen-fixture windows on the virtual display: job A (in sandbox A), job B (in sandbox B), and one outside any sandbox;
  - only with VSCREEN_CHECK_MAIN_WINDOW=1: one small fixture window of job A near the bottom-right corner of the main display (--main-window 1); it stays transparent unless another window covers it. Without it no window opens on the main display, and the main-display cases are skipped;
  - captures (shot, record) only of the job A window on the virtual display, written into the work folder.
It needs the installed vscreen with service mode ($HOME/.local/bin/vscreen, or VSCREEN=PATH) and its Accessibility and Screen Recording grants.
Work folder: a new folder /private/tmp/vscreen-service-check-XXXXXX (sandbox profiles, job folders, events, captures), removed at the end.
NOTE
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VS="${VSCREEN:-$HOME/.local/bin/vscreen}"
MAIN_WINDOW="${VSCREEN_CHECK_MAIN_WINDOW:-0}"
MAIN_WINDOW_ARGS=()
if [ "$MAIN_WINDOW" = 1 ]; then MAIN_WINDOW_ARGS=(--main-window 1); fi
cd "$ROOT"
swift build --product vscreen-fixture >&2
FIXTURE="$(swift build --show-bin-path)/vscreen-fixture"

WORK="$(mktemp -d /private/tmp/vscreen-service-check-XXXXXX)"
case "$WORK" in
  /private/tmp/vscreen-service-check-??????) ;;
  *) echo "FAIL: no work folder" >&2; exit 1 ;;
esac
JOB_A="$WORK/job-a"
JOB_B="$WORK/job-b"
mkdir -m 700 "$JOB_A" "$JOB_B"

profile() {
  printf '(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write* (subpath "%s") (literal "/dev/null") (literal "/dev/tty"))\n' "$1" > "$2"
}
PROFILE_A="$WORK/a.sb"
PROFILE_B="$WORK/b.sb"
profile "$JOB_A" "$PROFILE_A"
profile "$JOB_B" "$PROFILE_B"

field() { plutil -extract "$1" raw -o - - 2>/dev/null || true; }
front() { "$VS" doctor | field frontmostApp.bundleId; }

FIXTURE_PIDS=()
OWN_DISPLAY=0
cleanup() {
  for pid in "${FIXTURE_PIDS[@]+"${FIXTURE_PIDS[@]}"}"; do kill "$pid" 2>/dev/null || true; done
  if [ "$OWN_DISPLAY" = 1 ]; then "$VS" display stop >/dev/null || true; fi
  case "$WORK" in
    /private/tmp/vscreen-service-check-??????) rm -rf "$WORK" ;;
  esac
}
trap cleanup EXIT

PASS=0
FAILED=0
check() {
  local name="$1" expected="$2" json="$3" got
  if [ "$(printf '%s' "$json" | field ok)" = "true" ]; then got=ok; else got="$(printf '%s' "$json" | field error.code)"; fi
  if [ "$got" = "$expected" ]; then
    PASS=$((PASS + 1))
    echo "ok    $name: $got"
  else
    FAILED=$((FAILED + 1))
    echo "FAIL  $name: expected $expected, got ${got:-nothing}: $json"
  fi
}
truth() {
  local name="$1"
  shift
  if "$@"; then
    PASS=$((PASS + 1))
    echo "ok    $name"
  else
    FAILED=$((FAILED + 1))
    echo "FAIL  $name"
  fi
}

as_job() {
  local folder="$1" profile="$2"
  shift 2
  TMPDIR="$folder" /usr/bin/sandbox-exec -f "$profile" "$VS" "$@" || true
}
as_a() { as_job "$JOB_A" "$PROFILE_A" "$@"; }
raw() {
  local profile="$1" request="$2"
  if [ -n "$profile" ]; then
    { printf '%s\n' "$request"; sleep 2; } | /usr/bin/sandbox-exec -f "$profile" /usr/bin/nc -U "$SOCKET" || true
  else
    { printf '%s\n' "$request"; sleep 2; } | /usr/bin/nc -U "$SOCKET" || true
  fi
}

start_fixture() {
  local events="$1"
  shift
  "$@" > "$events" &
  FIXTURE_PIDS+=("$!")
  for _ in $(seq 150); do
    grep -q '"event":"ready"' "$events" && return 0
    sleep 0.1
  done
  echo "FAIL: a fixture did not start: $(cat "$events")" >&2
  exit 1
}
ready() { grep '"event":"ready"' "$1"; }

BEFORE="$(front)"
START="$("$VS" display start)"
echo "start: $START"
if [ "$(echo "$START" | field alreadyRunning)" = "false" ]; then OWN_DISPLAY=1; fi
DISPLAY_ID="$(echo "$START" | field displayID)"
STATUS="$("$VS" display status)"
SOCKET="$(echo "$STATUS" | field service.socket)"
[ "$(echo "$STATUS" | field service.listening)" = "true" ] || {
  echo "FAIL: the display daemon has no service listener; install the service-mode build and restart the display: $STATUS" >&2
  exit 1
}
echo "service: $SOCKET"

start_fixture "$WORK/a.events" /usr/bin/sandbox-exec -f "$PROFILE_A" "$FIXTURE" --display "$DISPLAY_ID" --title job-a ${MAIN_WINDOW_ARGS[@]+"${MAIN_WINDOW_ARGS[@]}"} --exit-after 300
start_fixture "$WORK/b.events" /usr/bin/sandbox-exec -f "$PROFILE_B" "$FIXTURE" --display "$DISPLAY_ID" --title job-b --x 700 --exit-after 300
start_fixture "$WORK/o.events" "$FIXTURE" --display "$DISPLAY_ID" --title owner --y 520 --exit-after 300
READY_A="$(ready "$WORK/a.events")"
READY_B="$(ready "$WORK/b.events")"
READY_O="$(ready "$WORK/o.events")"
A_PID="$(echo "$READY_A" | field pid)"
A_WIN="$(echo "$READY_A" | field windowNumber)"
A_MAIN_WIN=""
if [ "$MAIN_WINDOW" = 1 ]; then A_MAIN_WIN="$(echo "$READY_A" | field mainWindowNumber)"; fi
B_PID="$(echo "$READY_B" | field pid)"
B_WIN="$(echo "$READY_B" | field windowNumber)"
O_PID="$(echo "$READY_O" | field pid)"
O_WIN="$(echo "$READY_O" | field windowNumber)"
echo "job A pid $A_PID window $A_WIN main-display window ${A_MAIN_WIN:-none}; job B pid $B_PID window $B_WIN; owner pid $O_PID window $O_WIN"
MID="$(front)"

DOCTOR="$(as_a doctor)"
check "doctor in a sandbox" ok "$DOCTOR"
truth "doctor carries no frontmost app" test -z "$(echo "$DOCTOR" | field frontmostApp)"
check "display status in a sandbox" ok "$(as_a display status)"

LIST="$(as_a window list --all-layers)"
check "window list" ok "$LIST"
COUNT="$(echo "$LIST" | field windows)"
OTHERS=0
for index in $(seq 0 $((${COUNT:-0} - 1))); do
  [ "$(echo "$LIST" | field "windows.$index.pid")" = "$A_PID" ] || OTHERS=$((OTHERS + 1))
done
truth "window list holds only job A's windows ($COUNT listed)" test "$OTHERS" = 0 -a "${COUNT:-0}" -gt 0

TREE="$(as_a tree --pid "$A_PID")"
check "tree of job A" ok "$TREE"
truth "tree holds the job A window on the virtual display" grep -q "\"w$A_WIN\"" <<< "$TREE"
if [ "$MAIN_WINDOW" = 1 ]; then
  truth "tree skips the job A window on the main display" test -z "$(grep "\"w$A_MAIN_WIN\"" <<< "$TREE" || true)"
fi
check "click in job A" ok "$(as_a click --pid "$A_PID" --match id=fixture.button)"
truth "the fixture saw the click" grep -q '"event":"click"' "$WORK/a.events"
check "type in job A" ok "$(as_a type --pid "$A_PID" --match id=fixture.text --text service)"
check "key to an element of job A" ok "$(as_a key --pid "$A_PID" --match id=fixture.text --key a)"
check "shot of the job A window" ok "$(as_a shot --window "$A_WIN" -o "$JOB_A/window.png")"
truth "the client wrote a PNG" test "$(head -c 4 "$JOB_A/window.png" | xxd -p)" = "89504e47"
check "shot of job A by pid" ok "$(as_a shot --pid "$A_PID" -o "$JOB_A/pid.png")"
check "record of the job A window" ok "$(as_a record --window "$A_WIN" --duration 2 -o "$JOB_A/window.mov")"
truth "the client wrote the movie" test -s "$JOB_A/window.mov"

check "tree of job B (second sandbox)" not_owned "$(as_a tree --pid "$B_PID")"
check "click in job B" not_owned "$(as_a click --pid "$B_PID" --match id=fixture.button)"
check "shot of the job B window" not_owned "$(as_a shot --window "$B_WIN" -o "$JOB_A/b.png")"
truth "no file for the refused shot" test ! -e "$JOB_A/b.png"
check "tree of the fixture outside any sandbox" not_owned "$(as_a tree --pid "$O_PID")"
check "shot of the window outside any sandbox" not_owned "$(as_a shot --window "$O_WIN" -o "$JOB_A/o.png")"
check "window list of the owner's fixture" not_owned "$(as_a window list --pid "$O_PID")"
check "tree of a pid that does not exist" not_owned "$(as_a tree --pid 99999999)"
if [ "$MAIN_WINDOW" = 1 ]; then
  check "shot of the job A window on the main display" outside_virtual_display "$(as_a shot --window "$A_MAIN_WIN" -o "$JOB_A/main.png")"
  check "tree of the job A window on the main display" outside_virtual_display "$(as_a tree --pid "$A_PID" --window "$A_MAIN_WIN")"
  truth "no file for the main display window" test ! -e "$JOB_A/main.png"
else
  echo "skip  the cases of a job window on the main display (VSCREEN_CHECK_MAIN_WINDOW=1 runs them)"
fi

check "shot --display virtual" not_allowed_in_service "$(as_a shot --display virtual -o "$JOB_A/display.png")"
check "shot --allow-main" not_allowed_in_service "$(VSCREEN_ALLOW_MAIN=1 as_a shot --window "$A_WIN" --allow-main -o "$JOB_A/m.png")"
check "display stop" not_allowed_in_service "$(as_a display stop)"
truth "the display still runs" test "$("$VS" display status | field running)" = "true"
check "click --post" not_allowed_in_service "$(as_a click --pid "$A_PID" --match id=fixture.button --post --allow-activation-risk)"
check "window move" not_allowed_in_service "$(as_a window move --window "${A_MAIN_WIN:-$A_WIN}" --to virtual)"
check "permissions request" not_allowed_in_service "$(as_a permissions request)"

check "scope /dev" scope_refused "$(as_job /dev "$PROFILE_A" doctor)"
check "scope of the home folder" scope_refused "$(as_job "$HOME" "$PROFILE_A" doctor)"
check "scope of job B from job A" scope_refused "$(as_job "$JOB_B" "$PROFILE_A" doctor)"
REQUEST_FALSE_SCOPE="$(printf '{"v":1,"scope":"%s","argv":["doctor"]}' "$JOB_B")"
REQUEST_OWN_SCOPE="$(printf '{"v":1,"scope":"%s","argv":["display","status"]}' "$JOB_A")"
REQUEST_DOCTOR="$(printf '{"v":1,"scope":"%s","argv":["doctor"]}' "$JOB_A")"
check "raw client with a false scope" scope_refused "$(raw "$PROFILE_A" "$REQUEST_FALSE_SCOPE")"
check "raw client with its own scope" ok "$(raw "$PROFILE_A" "$REQUEST_OWN_SCOPE")"
check "raw client outside a sandbox" peer_not_sandboxed "$(raw "" "$REQUEST_DOCTOR")"
check "raw client with a bad request" bad_request "$(raw "$PROFILE_A" "tree --pid $A_PID")"
check "client outside a sandbox, forced by VSCREEN_SERVICE_SOCKET" peer_not_sandboxed \
  "$(TMPDIR="$JOB_A" VSCREEN_SERVICE_SOCKET="$SOCKET" "$VS" doctor || true)"

AFTER="$(front)"
echo "frontmost before=$BEFORE during=$MID after=$AFTER"
truth "frontmost app unchanged" test "$BEFORE" = "$MID" -a "$MID" = "$AFTER"

echo "service-check: $PASS passed, $FAILED failed"
[ "$FAILED" = 0 ]

#!/bin/bash
set -euo pipefail
# The fixture PID must be visible to ps, even under an emulated shell.
if ! ps -p "$$" >/dev/null 2>&1; then
  exec /bin/bash -c 'ps -p "$$" >/dev/null && source "$1"' bash "$0"
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" PI_CODING_AGENT_DIR="$tmp/agent" CALLS="$tmp/calls" FIXTURE_PID=$$
export PATH="$tmp/bin:$PATH" HERDR_SOCKET= HERDR_SOCKET_PATH=
state="$PI_CODING_AGENT_DIR/frozen"
mkdir -p "$state" "$tmp/bin" "$tmp/-tmp" "$HOME"
session="$tmp/-tmp/session.jsonl"
printf '%s\n' '{"type":"session","cwd":"/tmp","title":"Example"}' \
  '{"type":"message","timestamp":"2020-01-01T00:00:00Z"}' >"$session"
touch -t 202001010000 "$session"
for pane in active focus restore gone; do
  printf 'parked\n' >"$state/$pane.ans"
  jq -n --arg file "$session" --argjson pid "$$" --argjson now "$(( $(date +%s) * 1000 ))" \
    '{version:1,pid:$pid,sessionFile:$file,sessionId:"example",leafId:"leaf",updatedAt:$now,
      checkpointed:true,runtime:{command:["/usr/bin/bun","/pkg/pi-coding-agent/dist/cli.js"],env:{}}}' \
    >"$state/$pane.cursor.json"
done
for pane in active focus; do
  jq '.checkpointed = false' "$state/$pane.cursor.json" >"$state/$pane.live.$$.json"
done
rm "$state/focus.ans"
printf 'draft' >"$state/draft.draft"
printf 'keep' >"$state/unlisted.draft"

cat >"$tmp/bin/herdr" <<'EOF'
#!/bin/bash
[ "$HERDR_SOCKET_PATH" = "$HOME/.config/herdr/herdr.sock" ] || exit 90
printf '%s\n' "$*" >>"$CALLS"
case "$1 $2" in
  'api snapshot') echo '{"result":{"snapshot":{"focused_pane_id":"focus"}}}' ;;
  'pane list') echo '{"result":{"panes":[{"pane_id":"focus"},{"pane_id":"active","cwd":"/tmp"},{"pane_id":"plain"},{"pane_id":"draft"},{"pane_id":"legacy"},{"pane_id":"gone","cwd":"/tmp","display_agent":"old"},{"pane_id":"restore","cwd":"/tmp"}]}}' ;;
  'agent list') echo '{"result":{"agents":[{"pane_id":"focus","agent":"omp"},{"pane_id":"active","agent":"omp"},{"pane_id":"plain","agent":"other","agent_status":"working"},{"pane_id":"draft","agent":"omp"},{"pane_id":"gone","agent":"omp"},{"pane_id":"restore","agent":"omp"}]}}' ;;
  'pane process-info')
    pid=$FIXTURE_PID
    case "$4" in
      active) command='/usr/bin/bun /pkg/pi-coding-agent/dist/cli.js' ;;
      legacy) command='omp --resume' ;;
      restore)
        command='-bash'
        if [ "$(grep -cx 'pane process-info --pane restore' "$CALLS")" -gt 1 ]; then
          pid=$((FIXTURE_PID + 1))
        fi ;;
      gone) echo 'pane_not_found' >&2; echo '{"error":{"code":"pane_not_found"}}'; exit 1 ;;
      *) exit 91 ;;
    esac
    printf '{"result":{"process_info":{"foreground_processes":[{"pid":%s,"cmdline":"%s"}]}}}\n' "$pid" "$command" ;;
  *) exit 92 ;;
esac
EOF
chmod +x "$tmp/bin/herdr"

DRY_RUN=1 IDLE_MIN=0 bash "$root/bin/omp-reap-idle" >"$tmp/out" 2>"$tmp/err"
grep -qx 'skip focus focused' "$tmp/out"
grep -Fqx 'skip draft unsent draft (5 bytes), left awake' "$tmp/out"
grep -q '^would sleep active ' "$tmp/out"
grep -qx 'would claim legacy (live omp, no row)' "$tmp/out"
grep -q '^would revive restore ' "$tmp/out"
! grep -Eq 'would (sleep focus|unlabel gone|revive gone)' "$tmp/out" || exit 1
[[ ! -s "$tmp/err" ]]
for call in 'pane list' 'agent list' 'pane process-info --pane active' 'pane process-info --pane legacy' \
    'pane process-info --pane gone' 'pane process-info --pane restore'; do
  [[ $(grep -Fxc "$call" "$CALLS") == 1 ]]
done
[[ $(grep -c '^pane process-info ' "$CALLS") == 4 ]]

# A replacement foreground PID at the final ownership check is not the shell
# we inspected. The shim logs even failed mutation attempts.
: >"$CALLS"
DRY_RUN=0 bash "$root/bin/omp-reap-idle" --pane restore >"$tmp/out" 2>"$tmp/err"
[[ $(grep -Fxc 'pane process-info --pane restore' "$CALLS") == 2 ]]
! grep -Eq '^pane (send-keys|run)' "$CALLS" || exit 1
[[ $(cat "$state/unlisted.draft") == keep ]]

for socket_var in HERDR_SOCKET_PATH HERDR_SOCKET; do
  : >"$CALLS"
  env "$socket_var=$tmp/other.sock" DRY_RUN=1 bash "$root/bin/omp-reap-idle" 2>"$tmp/err"
  [[ ! -s "$CALLS" ]]
  grep -q '^refusing:' "$tmp/err"
done

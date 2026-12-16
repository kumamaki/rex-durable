#!/bin/bash
# End-to-end test of rex-durable on a throwaway Rex server.
#
#   test/e2e.sh                 (needs Rex installed and a C compiler)
#   test/e2e.sh --unit          only the unit tests
#   REX=/path/to/rex test/e2e.sh
#
# It runs its own Rex server on its own socket and state folder, with fake
# agy, fx, Claude Code, Codex, Devin, and Droid chats that keep their files in
# a throwaway home folder. It never connects to your own Rex server or touches
# your real chats, and it stops only the server it started, by its process ID.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"
os=$(uname -s)
if [ -z "${REX:-}" ]; then
  current="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  if [ "$os" = Darwin ] && [ -x "$current" ]; then REX=$current; else REX=$(command -v rex); fi
fi

T=$(cd "$(mktemp -d /tmp/rex-durable-e2e.XXXXXX)" && pwd -P)
H=$T/home
mkdir -p "$H" "$T/bin" "$T/state" "$T/durable" "$T/my proj"
printf 'rex.set("resume.defaults", false)\n' >"$T/init.lua"
SOCK="unix://$T/rex.sock"
passed=0
failed=0

clean_env() { env -u REX_SESSION -u REX_BLOCK -u REX_SERVER -u REX_CLIENT -u REX_CONFIG "$@"; }
R() { clean_env "$REX" --autostart=false -S "$SOCK" "$@"; }
D() { HOME="$H" R do "$here/durable.lua" "state_dir=$T/durable" notify=false "$@"; }
show() { HOME="$H" R do "$here/test/e2e_show.lua" "state_dir=$T/durable"; }

server_pid=""
watch_pid=""
start_server() {
  env -u REX_SESSION -u REX_BLOCK -u REX_SERVER -u REX_CLIENT -u REX_CONFIG \
    HOME="$H" PATH="$T/bin:$PATH" \
    "$REX" server run --listen "$SOCK" --state-dir "$T/state" --config "$T/init.lua" "$@" \
    >>"$T/server.log" 2>&1 &
  server_pid=$!
  for _ in $(seq 1 50); do
    if R ls >/dev/null 2>&1; then return 0; fi
    sleep 0.2
  done
  echo "the test server didn't start:"; cat "$T/server.log"; exit 1
}
stop_server() {
  if [ -n "$server_pid" ]; then
    kill -TERM "$server_pid" 2>/dev/null || true
    for _ in $(seq 1 50); do
      kill -0 "$server_pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$server_pid" 2>/dev/null; then
      echo "the test server didn't stop; killing it"
      kill -KILL "$server_pid" 2>/dev/null || true
      failed=$((failed + 1))
    fi
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
  sleep 1
}
cleanup() {
  rm -f "$T/supervise"
  [ -n "$watch_pid" ] && kill "$watch_pid" 2>/dev/null || true
  pkill -f "state_dir=$T/durable" 2>/dev/null || true
  stop_server
  pkill -f "$T/bin/" 2>/dev/null || true
  if [ "$failed" -gt 0 ] || [ "${KEEP:-0}" = 1 ]; then
    echo "Kept the test folder for a look: $T"
  else
    rm -rf "$T"
  fi
}
trap cleanup EXIT

ok() { passed=$((passed + 1)); echo "  ok    $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL  $1"; }
expect() {
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
running() { pgrep -f "$1" | wc -l | tr -d ' '; }
has_line() { printf '%s\n' "$listing" | grep -E -q -- "$1"; }
block() { printf '%s\n' "$1" | awk -v s="$2" -v tab="$3" '$1 == s && $2 == tab { print $NF }'; }
pane_has() {
  local sess=$1 blk=$2 pat=$3
  R capture --trim -s "$sess" -b "$blk" | tail -4 | tr -d '\n' | grep -F -q -- "$pat"
}

for app in agy fx claude codex devin droid; do
  cc -O0 -o "$T/bin/$app" -DAPP="\"$app\"" -DFAKE_HOME="\"$H\"" "$here/test/fake.c"
done
printf '#!/bin/sh\nexport PATH="%s:$PATH"\nexec /bin/bash --norc --noprofile "$@"\n' \
  "$T/bin" >"$T/bin/rdsh"
chmod +x "$T/bin/rdsh"
CODEX_ID=11111111-2222-4333-8444-555555555555
WRAPPED_CLAUDE=99999999-8888-4777-8666-555555555555

echo "0. Unit tests"
start_server
if R do "$here/test/unit.lua" >"$T/unit.log" 2>&1; then ok "$(tail -1 "$T/unit.log")"; else cat "$T/unit.log"; bad "unit tests"; fi
if [ "${1:-}" = "--unit" ]; then echo; echo "$passed passed, $failed failed"; [ "$failed" = 0 ]; exit; fi

echo "1. Save what runs in each tab (including wrapped agy, tab names, and pane screens)"
R do "$here/test/e2e_setup.lua" "bin=$T/bin" "dir=$T/my proj" >/dev/null
sleep 3
# Print an exit-style resume line into the plain shell tab (work 4.1) before saving.
R do -s work -e '
  local v = rex.session.view {}
  local b = v.windows[4].layers[1].blocks[1].block_id
  rex.block.call("com.superlogical.terminal", "write", {
    block_id = b,
    data = "printf \"Resume with -c:\\nagy --conversation=01234567-89ab-4cde-8f01-23456789abcd\\n\"\n"
  })
  return "ok"' >/dev/null
sleep 1
D mode=save
D mode=save
expect "unchanged save refreshes in place without duplicating snapshots" \
  test "$(ls "$T/durable/snapshots/"*.json | wc -l | tr -d ' ')" = 1
listing=$(show)
expect "fx chat and its conversation" has_line '^work 1\.1 chat fx FXA '
expect "codex chat from its open rollout file" has_line "^work 1\.2 chat codex $CODEX_ID "
expect "new claude chat from its newest session file" has_line '^work 2\.1 chat claude 00000000-0000-4000-8000-'
expect "devin chat from its child's lock" has_line '^work 6\.1 chat devin sess-'
expect "command-wrapped claude chat" has_line "^work 7\.1 chat claude $WRAPPED_CLAUDE "
expect "droid chat from its session file" has_line '^work 8\.1 chat droid 00000000-0000-4000-8000-'
expect "command-wrapped agy chat from its CLI log" has_line '^work 9\.1 chat agy 00000000-0000-4000-8000-'
expect "another program and its command" has_line '^work 3\.1 program - sleep 4242 '
expect "a plain shell" has_line '^work 4\.1 shell '
expect "a second session" has_line '^side 1\.1 chat fx FXB '
CLAUDE_ID=$(printf '%s\n' "$listing" | awk '$2 == "2.1" { print $5 }')
DEVIN_ID=$(printf '%s\n' "$listing" | awk '$2 == "6.1" { print $5 }')
DROID_ID=$(printf '%s\n' "$listing" | awk '$2 == "8.1" { print $5 }')
AGY_ID=$(printf '%s\n' "$listing" | awk '$2 == "9.1" { print $5 }')
expect "all chats resolved their conversation ids" \
  sh -c "test -n '$CLAUDE_ID' && test -n '$DEVIN_ID' && test -n '$DROID_ID' && test -n '$AGY_ID'"

echo "2. Manual restore (on_conflict=fill): commands are typed without pressing Enter, and tab names return"
stop_server
expect "the fake chats stopped with the server" test "$(running "fx --resume FXA")" = 0
start_server --restore=false
R do "$here/test/e2e_setup.lua" "bin=$T/bin" "dir=$T/my proj" "empty=true" >/dev/null
D mode=save
empty=$(show)
CHECKPOINTS_JSON=$(D mode=checkpoints json=true snapshots=true)
PREV_SOURCE=$(printf '%s\n' "$CHECKPOINTS_JSON" | tr ',' '\n' | sed -n 's/.*"id":"\(@snapshot:[^"]*\)".*/\1/p' | head -1)
expect "pre-restart auto-save is listed first for Restore Arrangement" test -n "$PREV_SOURCE"
expect "arrangement picker includes chat and program summary" \
  sh -c "printf '%s' \"\$1\" | grep -q '\"summary\":\"2 sessions, 10 tabs, 9 chats'" sh "$CHECKPOINTS_JSON"

# A chat already open outside Rex must not be typed a second time.
(cd "$T" && exec "$T/bin/fx" --resume FXC >/dev/null) &
outside_pid=$!
sleep 1

# A tab that stays busy past the first settle try: rex-durable waits, then types.
R do -s side -e "rex.block.call('com.superlogical.terminal', 'write', \
  { block_id = '$(block "$empty" side 1.1)', data = 'sleep 4\\n' }) return 'ok'" >/dev/null
for _ in $(seq 1 20); do
  [ "$(running "sleep 4")" = 1 ] && break
  sleep 0.2
done

D mode=restore "from=$PREV_SOURCE" on_conflict=fill >"$T/fill.log"
sleep 1
expect "a busy tab was waited for" grep -q 'trying again' "$T/fill.log"
expect "chat already open elsewhere left alone" grep -q 'fx chat FXC is already open' "$T/fill.log"
expect "typed chats wait for Enter before starting" test "$(running "fx --resume FXA")" = 0
expect "typed agy waits for Enter before starting" test "$(running "agy --dangerously-skip-permissions --resume $AGY_ID")" = 0
expect "program typed, not run" test "$(running "sleep 4242")" = 0
expect "fx resume command is typed at prompt" pane_has work "$(block "$empty" work 1.1)" "fx --resume FXA"
expect "codex resume command is typed at prompt" pane_has work "$(block "$empty" work 1.2)" "codex resume $CODEX_ID"
expect "claude resume command is typed at prompt" pane_has work "$(block "$empty" work 2.1)" "claude --resume $CLAUDE_ID"
expect "program command is typed at prompt" pane_has work "$(block "$empty" work 3.1)" "sleep 4242"
expect "devin resume command is typed at prompt" pane_has work "$(block "$empty" work 6.1)" "devin -r $DEVIN_ID"
expect "wrapped claude command is typed at prompt" pane_has work "$(block "$empty" work 7.1)" "claude --resume $WRAPPED_CLAUDE"
expect "droid resume command is typed at prompt" pane_has work "$(block "$empty" work 8.1)" "droid --resume $DROID_ID"
expect "agy resume command is typed at prompt" pane_has work "$(block "$empty" work 9.1)" "agy --dangerously-skip-permissions --resume $AGY_ID"
expect "side session chat typed once busy tab freed" pane_has side "$(block "$empty" side 1.1)" "fx --resume FXB"
shell_screen=$(R capture --trim -s work -b "$(block "$empty" work 4.1)")
expect "plain shell tab replayed its saved screen text" \
  sh -c "printf '%s\n' \"\$1\" | grep -F -q 'agy --conversation=01234567-89ab-4cde-8f01-23456789abcd'" sh "$shell_screen"
expect "replayed screen shows the restored divider above the live prompt" \
  sh -c "printf '%s\n' \"\$1\" | grep -F -q '─── restored from '" sh "$shell_screen"

tab9_label=$(R do -e 'for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
  if s.label == "work" then
    rex.session.attach { session_id = s.session_id }
    local v = rex.session.view { session_id = s.session_id }
    return (v.windows[9] or {}).label or ""
  end
end
return ""' | tr -d '"')
expect "custom tab label 'Launch' restored on existing tab" test "$tab9_label" = "Launch"

# Pressing Enter in the agy pane starts the conversation cleanly.
R do -s work -e "rex.block.call('com.superlogical.terminal', 'write', \
  { block_id = '$(block "$empty" work 9.1)', data = '\\n' }) return 'ok'" >/dev/null
sleep 2
expect "pressing Enter launches the typed agy chat" test "$(running "agy --dangerously-skip-permissions --resume $AGY_ID")" = 1
kill "$outside_pid" 2>/dev/null || true

echo "3. Background watcher is save-only and never auto-restores after a restart"
stop_server
start_server --restore=false
R do "$here/test/e2e_setup.lua" "bin=$T/bin" "dir=$T/my proj" "empty=true" >/dev/null
touch "$T/supervise"
: >"$T/watch.log"
(
  while [ -e "$T/supervise" ]; do
    HOME="$H" R do "$here/durable.lua" --all mode=watch "rex=$REX" "script=$here/durable.lua" \
      "server=$SOCK" "state_dir=$T/durable" notify=false >>"$T/watch.log" 2>&1 || true
    sleep 1
  done
) &
watch_pid=$!
sleep 3
expect "watcher started in save-only mode" grep -q 'watching (save-only)' "$T/watch.log"
expect "watcher wrote a snapshot for the restarted server" \
  test "$(ls "$T/durable/snapshots/"*.json | wc -l | tr -d ' ')" -ge 2
expect "watcher left idle tabs untouched" test "$(running "fx --resume FXA")" = 0
rm -f "$T/supervise"
pkill -f "state_dir=$T/durable" 2>/dev/null || true
wait "$watch_pid" 2>/dev/null || true
watch_pid=""

echo "4. Named arrangements: checkpoint, alongside, merge, fill missing tabs, and replace"
T="$T" R do -e 'local shell = "com.superlogical.terminal.shell"
  local function tab()
    return { block = { flavor = shell, options = { cwd = os.getenv("T") } } }
  end
  assert(rex.call("session.create", { label = "arr", initial_windows = {
    { layout = tab(), window_label = "a1" },
    { layout = tab(), window_label = "a2" } } }))
  return "ok"' >/dev/null
D mode=checkpoint name=arrcp session=arr >/dev/null
listing=$(D mode=checkpoints)
expect "checkpoint of one session" has_line '^arrcp '

D mode=restore from=arrcp session=arr >"$T/conflict.log" 2>&1 || true
expect "conflict without on_conflict errors" grep -q 'on_conflict' "$T/conflict.log"

D mode=restore from=arrcp session=arr on_conflict=alongside >/dev/null
listing=$(R do -e 'local t = {}
  for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    t[#t + 1] = s.label or "?"
  end
  return table.concat(t, ",")')
expect "alongside restores under a new label" has_line 'arr \(restored\)'

T="$T" R do -e 'local shell = "com.superlogical.terminal.shell"
  local function win(label)
    return { layout = { block = { flavor = shell,
      options = { cwd = os.getenv("T") } } }, window_label = label }
  end
  assert(rex.call("session.create", { label = "mrg-src",
    initial_windows = { win("m1"), win("m2") } }))
  return "ok"' >/dev/null
D mode=checkpoint name=mrgcp session=mrg-src >/dev/null
T="$T" R do -e 'local l = rex.call("session.list") or {}
  for _, s in ipairs(l.sessions or {}) do
    if s.label == "mrg-src" then
      rex.session.attach { session_id = s.session_id }
      rex.call("session.destroy", { session_id = s.session_id })
    end
  end
  local shell = "com.superlogical.terminal.shell"
  assert(rex.call("session.create", { label = "mrg-src", initial_windows = {
    { layout = { block = { flavor = shell,
      options = { cwd = os.getenv("T") } } }, window_label = "m1" } } }))
  return "ok"' >/dev/null
D mode=restore from=mrgcp session=mrg-src on_conflict=fill >/dev/null
wins=$(R do -e 'local l = rex.call("session.list") or {}
  for _, s in ipairs(l.sessions or {}) do
    if s.label == "mrg-src" then
      rex.session.attach { session_id = s.session_id }
      local v = rex.session.view { session_id = s.session_id }
      local t = {}
      for _, w in ipairs(v.windows or {}) do t[#t + 1] = w.label or "?" end
      return table.concat(t, ",")
    end
  end
  return "?"' | tr -d '"' | tr ',' '\n' | sort | paste -sd, -)
expect "fill added the missing named tab" test "$wins" = "m1,m2"

arr_before=$(R do -e 'for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.label == "arr" then return s.session_id end
  end
  return "?"')
D mode=restore from=arrcp session=arr on_conflict=replace >/dev/null
arr_after=$(R do -e 'for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.label == "arr" then return s.session_id end
  end
  return "?"')
expect "replace made a new session" \
  sh -c "test '$arr_before' != '$arr_after' && test '$arr_after' != '?'"

echo "5. The command palette actions load with exactly 2 arrangement actions"
sed -e "s|@REX@|$REX|" -e "s|@SCRIPT@|$here/durable.lua|" "$here/rex_durable.lua" >"$T/rex_durable.lua"
printf 'rex.set("resume.defaults", false)\npackage.path = "%s/?.lua;" .. package.path\nrequire("rex_durable")\n' "$T" >"$T/check.lua"
expect "rex config check passes" sh -c "'$REX' config check '$T/check.lua' >'$T/check.log' 2>&1"
expect "only 2 command palette actions registered" grep -q '^actions: 2$' "$T/check.log"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]

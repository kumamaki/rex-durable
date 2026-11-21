#!/bin/bash
# End-to-end test of rex-durable on a throwaway Rex server.
#
#   test/e2e.sh                 (needs Rex installed and a C compiler)
#   test/e2e.sh --unit          only the unit tests
#   REX=/path/to/rex test/e2e.sh
#
# It runs its own Rex server on its own socket and state folder, with fake
# fx, Claude Code, Codex, Devin, and Droid chats that keep their files in a
# throwaway home folder. It never connects to your own Rex server or touches your real chats,
# and it stops only the server it started, by its process ID.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
os=$(uname -s)
if [ -z "${REX:-}" ]; then
  current="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  if [ "$os" = Darwin ] && [ -x "$current" ]; then REX=$current; else REX=$(command -v rex); fi
fi

T=$(cd "$(mktemp -d /tmp/rex-durable-e2e.XXXXXX)" && pwd -P)
H=$T/home
mkdir -p "$H" "$T/bin" "$T/state" "$T/durable" "$T/my proj"
: >"$T/init.lua"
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
  # Not through a shell function: $! must be the server itself, so stopping
  # it really stops the server, the way a restart does. The tabs' shells get a
  # throwaway HOME and the fakes on PATH, so commands typed by name — the way
  # chats are resumed — run the fakes, never the real programs.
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
expect() { # description, command...
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
# Processes rex-durable typed run under their bare name; ones the setup script
# launched keep the absolute path. An unanchored pattern matches both.
running() { pgrep -f "$1" | wc -l | tr -d ' '; }
has_line() { printf '%s\n' "$listing" | grep -E -q -- "$1"; }
# The block ID of a tab in a listing: block LISTING SESSION WINDOW.PANE
block() { printf '%s\n' "$1" | awk -v s="$2" -v tab="$3" '$1 == s && $2 == tab { print $NF }'; }

for app in fx claude codex devin droid; do
  cc -O0 -o "$T/bin/$app" -DAPP="\"$app\"" -DFAKE_HOME="\"$H\"" "$here/test/fake.c"
done
# Tabs Rex restores keep their block options, but tabs rex-durable builds get
# the account's login shell, whose startup files put the real agents first on
# PATH. rdsh is a shell with no startup files and the fakes first on PATH, so
# commands typed by name — the way chats are resumed — run the fakes.
printf '#!/bin/sh\nexport PATH="%s:$PATH"\nexec /bin/bash --norc --noprofile "$@"\n' \
  "$T/bin" >"$T/bin/rdsh"
chmod +x "$T/bin/rdsh"
CODEX_ID=11111111-2222-4333-8444-555555555555
WRAPPED_CLAUDE=99999999-8888-4777-8666-555555555555

echo "0. Unit tests"
start_server
if R do "$here/test/unit.lua" >"$T/unit.log" 2>&1; then ok "$(tail -1 "$T/unit.log")"; else cat "$T/unit.log"; bad "unit tests"; fi
if [ "${1:-}" = "--unit" ]; then echo; echo "$passed passed, $failed failed"; [ "$failed" = 0 ]; exit; fi

echo "1. Save what runs in each tab"
R do "$here/test/e2e_setup.lua" "bin=$T/bin" "dir=$T/my proj" >/dev/null
sleep 3
D mode=save
listing=$(show)
expect "fx chat and its conversation" has_line '^work 1\.1 chat fx FXA '
expect "codex chat from its open rollout file" has_line "^work 1\.2 chat codex $CODEX_ID "
expect "new claude chat from its newest session file" has_line '^work 2\.1 chat claude 00000000-0000-4000-8000-'
expect "devin chat from its child's lock" has_line '^work 6\.1 chat devin sess-'
expect "command-wrapped claude chat" has_line "^work 7\.1 chat claude $WRAPPED_CLAUDE "
expect "droid chat from its session file" has_line '^work 8\.1 chat droid 00000000-0000-4000-8000-'
expect "another program and its command" has_line '^work 3\.1 program - sleep 4242 '
expect "a plain shell" has_line '^work 4\.1 shell '
expect "a second session" has_line '^side 1\.1 chat fx FXB '
CLAUDE_ID=$(printf '%s\n' "$listing" | awk '$2 == "2.1" { print $5 }')
DEVIN_ID=$(printf '%s\n' "$listing" | awk '$2 == "6.1" { print $5 }')
DROID_ID=$(printf '%s\n' "$listing" | awk '$2 == "8.1" { print $5 }')
expect "the chats got their conversation ids" \
  sh -c "test -n '$CLAUDE_ID' && test -n '$DEVIN_ID' && test -n '$DROID_ID'"

echo "2. Restart: sessions come back as empty tabs, rex-durable reopens the chats"
stop_server
expect "the fake chats stopped with the server" test "$(running "fx --resume FXA")" = 0
start_server --restore=false
# A restored server brings its tabs back as empty shells; recreate that
# layout. rdsh keeps the login shell's startup files — which put the real
# programs first on PATH — out of the way, so names typed by rex-durable run
# the fakes.
R do "$here/test/e2e_setup.lua" "bin=$T/bin" "dir=$T/my proj" "empty=true" >/dev/null
D mode=save
empty=$(show)
# A chat already open outside Rex must not be opened a second time.
(cd "$T" && exec "$T/bin/fx" --resume FXC >/dev/null) &
outside_pid=$!
sleep 1
# A tab that stays busy past the first settle try, as when a shell's startup
# runs commands: rex-durable must wait for it, then reopen its chat.
R do -s side -e "rex.block.call('com.superlogical.terminal', 'write', \
  { block_id = '$(block "$empty" side 1.1)', data = 'sleep 20\\n' }) return 'ok'" >/dev/null
# Wait until it really runs: a shell that is still starting runs it later.
for _ in $(seq 1 40); do
  [ "$(running "sleep 20")" = 1 ] && break
  sleep 0.25
done
D mode=startup >"$T/startup.log"
sleep 3
D mode=save
listing=$(show)
expect "fx chat reopened in the same tab" has_line "^work 1\.1 chat fx FXA $(block "$empty" work 1.1)\$"
expect "codex chat reopened on its conversation" has_line "^work 1\.2 chat codex $CODEX_ID "
expect "claude chat reopened on its conversation" has_line "^work 2\.1 chat claude $CLAUDE_ID "
expect "devin chat reopened on its session" has_line "^work 6\.1 chat devin $DEVIN_ID "
expect "wrapped claude reopened on its conversation" has_line "^work 7\.1 chat claude $WRAPPED_CLAUDE "
expect "droid chat reopened on its conversation" has_line "^work 8\.1 chat droid $DROID_ID "
expect "a busy tab was waited for" grep -q 'trying again' "$T/startup.log"
expect "second session's chat reopened once its tab was free" has_line '^side 1\.1 chat fx FXB '
expect "program typed, not run" test "$(running "sleep 4242")" = 0
expect "program's command is waiting at the prompt" \
  sh -c "'$REX' --autostart=false -S '$SOCK' capture --trim -s work -b '$(block "$empty" work 3.1)' | tail -1 | grep -q 'sleep 4242'"
expect "chat already open elsewhere left alone" grep -q 'fx chat FXC is already open' "$T/startup.log"
expect "one copy of each chat" test "$(running "fx --resume FXA")" = 1
expect "devin resumed by name" test "$(running "devin -r $DEVIN_ID")" = 1
expect "wrapped claude resumed by name" test "$(running "claude --resume $WRAPPED_CLAUDE")" = 1
expect "droid resumed by name" test "$(running "droid --resume $DROID_ID")" = 1
expect "the outside copy is the only FXC" test "$(running "fx --resume FXC")" = 1

echo "3. Run again on the same server: nothing is opened twice"
D mode=startup >"$T/startup2.log"
sleep 2
expect "no second copy of a chat" test "$(running "fx --resume FXA")" = 1
expect "no second claude" test "$(running "claude --resume $CLAUDE_ID")" = 1
expect "no second devin" test "$(running "devin -r $DEVIN_ID")" = 1
expect "no second droid" test "$(running "droid --resume $DROID_ID")" = 1
expect "nothing typed the second time" sh -c "! grep -q ' type ' '$T/startup2.log'"

echo "4. A server that starts empty: rex-durable rebuilds the sessions"
stop_server
start_server --restore=false
expect "the new server starts with no sessions" \
  test "$(R do -e 'return #((rex.call("session.list") or {}).sessions or {})')" = 0
# Rebuilt tabs get the account's login shell, so they are given rdsh: the
# login shell's startup files would put the real agents first on PATH.
D mode=startup "shell=$T/bin/rdsh" >"$T/startup3.log"
sleep 3
D mode=save
listing=$(show)
expect "work session rebuilt with its chats" has_line '^work 1\.1 chat fx FXA '
expect "split rebuilt" has_line "^work 1\.2 chat codex $CODEX_ID "
expect "devin chat rebuilt" has_line "^work 6\.1 chat devin $DEVIN_ID "
expect "wrapped claude rebuilt" has_line "^work 7\.1 chat claude $WRAPPED_CLAUDE "
expect "droid chat rebuilt" has_line "^work 8\.1 chat droid $DROID_ID "
expect "side session rebuilt" has_line '^side 1\.1 chat fx FXB '
expect "still only the outside FXC" test "$(running "fx --resume FXC")" = 1
kill "$outside_pid" 2>/dev/null || true

echo "5. The watcher, kept running like a login service, brings programs back by itself"
# launchd and systemd start the watcher again whenever it exits; so does this
# loop. The tabs come back empty first, the way a restored server leaves them,
# so the commands rex-durable types run the fakes rather than the real agents.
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
sleep 4
expect "watcher started" grep -q 'watching' "$T/watch.log"
# The tabs are fresh block IDs again, so this restart also checks finding
# tabs by session and position.
for _ in $(seq 1 60); do
  grep -q 'reopened [1-9]' "$T/watch.log" && break
  sleep 0.5
done
expect "watcher reopened the chats after the restart" grep -q 'reopened [1-9]' "$T/watch.log"
sleep 2
D mode=save
listing=$(show)
expect "fx chat back in its tab" has_line '^work 1\.1 chat fx FXA '
expect "codex chat back in its split" has_line "^work 1\.2 chat codex $CODEX_ID "
expect "claude chat back" has_line "^work 2\.1 chat claude $CLAUDE_ID "
expect "devin chat back" has_line "^work 6\.1 chat devin $DEVIN_ID "
expect "wrapped claude chat back" has_line "^work 7\.1 chat claude $WRAPPED_CLAUDE "
expect "droid chat back" has_line "^work 8\.1 chat droid $DROID_ID "
expect "side session's chat back" has_line '^side 1\.1 chat fx FXB '
expect "one copy of each chat" test "$(running "fx --resume FXA")" = 1
rm -f "$T/supervise"
pkill -f "state_dir=$T/durable" 2>/dev/null || true
wait "$watch_pid" 2>/dev/null || true
watch_pid=""

echo "6. Named arrangements: checkpoints and restore"
# arr: a session of two shell tabs, to pin and bring back.
T="$T" R do -e 'local shell = "com.superlogical.terminal.shell"
  local function tab(label)
    return { block = { flavor = shell, options = { cwd = os.getenv("T") } } }
  end
  assert(rex.call("session.create", { label = "arr", initial_windows = {
    { layout = tab(), window_label = "a1" },
    { layout = tab(), window_label = "a2" } } }))
  return "ok"' >/dev/null
D mode=checkpoint name=arrcp session=arr >/dev/null
listing=$(D mode=checkpoints)
expect "checkpoint of one session" has_line '^arrcp '

# A live session with the saved label and no on_conflict is an error.
D mode=restore from=arrcp session=arr >"$T/conflict.log" 2>&1 || true
expect "conflict without on_conflict errors" grep -q 'on_conflict' "$T/conflict.log"

D mode=restore from=arrcp session=arr on_conflict=alongside >/dev/null
listing=$(R do -e 'local t = {}
  for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    t[#t + 1] = s.label or "?"
  end
  return table.concat(t, ",")')
expect "alongside restores under a new label" has_line 'arr \(restored\)'

# mrg-src: the checkpoint has m1 and m2; the live session keeps only m1.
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
D mode=restore from=mrgcp session=mrg-src on_conflict=merge >/dev/null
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
expect "merge added only the missing tab" test "$wins" = "m1,m2"

# replace refuses while a tab in the live session is busy.
T="$T" R do -e 'for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.label == "arr" then
      rex.session.attach { session_id = s.session_id }
      local v = rex.session.view { session_id = s.session_id }
      for _, w in ipairs(v.windows or {}) do
        for _, layer in ipairs(w.layers or {}) do
          for _, b in ipairs(layer.blocks or {}) do
            if b.creator_name == "com.superlogical.terminal" then
              rex.block.call("com.superlogical.terminal", "write",
                { session_id = s.session_id, block_id = b.block_id,
                  data = "sleep 30\n" })
              return "typed"
            end
          end
        end
      end
    end
  end
  return "no terminal block"' >/dev/null
for _ in $(seq 1 40); do
  [ "$(running "sleep 30")" = 1 ] && break
  sleep 0.25
done
D mode=restore from=arrcp session=arr on_conflict=replace >"$T/busy.log" 2>&1 || true
expect "replace refused while a tab is busy" grep -q "can't replace" "$T/busy.log"

pkill -f "sleep 30" 2>/dev/null || true
sleep 1
D mode=save >/dev/null
listing=$(show)
expect "arr's tab is idle again" has_line '^arr 1\.1 shell'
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
wins=$(R do -e 'for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.label == "arr" then
      rex.session.attach { session_id = s.session_id }
      local v = rex.session.view { session_id = s.session_id }
      local t = {}
      for _, w in ipairs(v.windows or {}) do t[#t + 1] = w.label or "?" end
      return table.concat(t, ",")
    end
  end
  return "?"' | tr -d '"' | tr ',' '\n' | sort | paste -sd, -)
expect "replace kept the saved tabs" test "$wins" = "a1,a2"
arr_named=$(R do -e 'local n = 0
  for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.label == "arr" then n = n + 1 end
  end
  return n')
expect "replace handed the saved name back" test "$arr_named" = 1

echo "7. The command palette actions load"
sed -e "s|@REX@|$REX|" -e "s|@SCRIPT@|$here/durable.lua|" "$here/rex_durable.lua" >"$T/rex_durable.lua"
printf 'package.path = "%s/?.lua;" .. package.path\nrequire("rex_durable")\n' "$T" >"$T/check.lua"
expect "rex config check passes" sh -c "'$REX' config check '$T/check.lua' >'$T/check.log' 2>&1"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]

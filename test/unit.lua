-- Unit tests for durable.lua. They run in Rex's own Lua and only read:
--
--   rex do test/unit.lua            (from the repository root)

REX_DURABLE_LIB = true
local here = (debug.getinfo(1, "S").source:match("^@(.*)/test/[^/]*$")) or "."
local M = dofile(here .. "/durable.lua")
local HOME = os.getenv("HOME")

local passed, failed = 0, 0

local function show(v)
  if type(v) == "table" then return rex.json.encode(v) end
  return tostring(v)
end

local function check(name, got, want)
  if show(got) == show(want) then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n  got:  " .. show(got) .. "\n  want: " .. show(want))
  end
end

-- No --sessions-v2 in this fx's help, like fx 0.0.16 and later.
local function new_fx(_, option) return option ~= "--sessions-v2" end
local function old_fx() return true end

-- ps and lsof output
check("etime seconds", M.parse_etime("05:07"), 307)
check("etime hours", M.parse_etime("1:02:03"), 3723)
check("etime days", M.parse_etime("2-01:00:00"), 2 * 86400 + 3600)
local ps = M.parse_ps("  101 01:00 /usr/bin/fx --resume abc\n  202 2-00:00:01 zsh\n")
check("ps args", ps[101].args, "/usr/bin/fx --resume abc")
check("ps age", ps[202].age, 2 * 86400 + 1)
local files = M.parse_lsof("p101\nfcwd\nn/tmp\np202\nn/a b/c.jsonl\n")
check("lsof files", files, { [101] = { "/tmp" }, [202] = { "/a b/c.jsonl" } })

-- Which conversation a chat is on
local function agent(app)
  for _, a in ipairs(M.AGENTS) do if a.app == app then return a end end
  error("no agent " .. app)
end
local function session_of(app, files)
  local a = agent(app)
  if not a.session_from_files then return nil end
  return (a.session_from_files(files, HOME))
end
check("fx v2 lock", session_of("fx", { "/x", HOME .. "/.fx/sessions/v2/Xy7_q-Z/lock" }), "Xy7_q-Z")
check("fx v1 lock", session_of("fx", { HOME .. "/.fx/sessions/AbC123/session.lock" }), "AbC123")
check("fx other profile", session_of("fx", { "/tmp/aig-fx-home/.fx/sessions/v2/X/lock" }), nil)
check("fx v2 store",
  (select(3, agent("fx").session_from_files({ HOME .. "/.fx/sessions/v2/Xy7_q-Z/lock" }, HOME))), "v2")
local rollout = HOME .. "/.codex/sessions/2026/11/13/rollout-2026-11-13T10-00-00-aaaaaaaa-1111-4222-8333-bbbbbbbbbbbb.jsonl"
check("codex rollout", session_of("codex", { rollout }), "aaaaaaaa-1111-4222-8333-bbbbbbbbbbbb")
check("claude slug", M.claude_slug("/Users/me/my.proj"), "-Users-me-my-proj")
check("droid slug", M.droid_slug("/Users/me/my.proj"), "-Users-me-my.proj")
local claude_file = HOME .. "/.claude/projects/-Users-me/cccccccc-4444-4555-8666-dddddddddddd.jsonl"
check("claude file", session_of("claude", { claude_file }), "cccccccc-4444-4555-8666-dddddddddddd")
local uuid = "cccccccc-4444-4555-8666-dddddddddddd"
check("claude --resume", agent("claude").session_from_argv({ "claude", "--resume", uuid }), uuid)
check("claude --resume=", agent("claude").session_from_argv({ "claude", "--resume=" .. uuid }), uuid)
check("claude -p not a chat", agent("claude").matches("claude", { "claude", "-p", "fix lint" }), false)
check("agy --conversation=", agent("agy").session_from_argv({ "agy", "--conversation=" .. uuid }), uuid)
check("agy --resume", agent("agy").session_from_argv({ "agy", "--resume", uuid }), uuid)
check("agy brain fallback",
  session_of("agy", { HOME .. "/.gemini/antigravity-cli/brain/" .. uuid .. "/plan.md" }), uuid)
check("agy subcommand not a chat", agent("agy").matches("agy", { "agy", "mcp", "list" }), false)
check("agy -p not a chat", agent("agy").matches("agy", { "agy", "-p", "hello" }), false)
check("codex resume", agent("codex").session_from_argv({ "codex", "resume", uuid }), uuid)
check("codex --last", agent("codex").session_from_argv({ "codex", "resume", "--last" }), nil)
check("claude via node", agent("claude").matches("node", { "node", "/usr/local/bin/claude" }), true)
check("codex binary", agent("codex").matches("codex", { "/opt/homebrew/bin/codex" }), true)
check("not claude", agent("claude").matches("node", { "node", "server.js" }), false)
local devin_lock = HOME .. "/.local/share/devin/cli/session_locks/aquamarine-potassium.lock"
check("devin lock", session_of("devin", { devin_lock }), "aquamarine-potassium")
check("devin other profile", session_of("devin", { "/tmp/other/.local/share/devin/cli/session_locks/x.lock" }), nil)
check("devin cli-next ignored",
  session_of("devin", { HOME .. "/.local/share/devin/cli-next/session_locks/x.lock" }), nil)
check("devin -r", agent("devin").session_from_argv({ "devin", "-r", "aquamarine-potassium" }),
  "aquamarine-potassium")
check("devin --resume", agent("devin").session_from_argv({ "devin", "--resume", "sess-9" }), "sess-9")
check("droid --resume", agent("droid").session_from_argv({ "droid", "--resume", uuid }), uuid)
check("droid -r", agent("droid").session_from_argv({ "droid", "-r", uuid }), uuid)
check("droid resume", agent("droid").session_from_argv({ "droid", "resume", uuid }), uuid)
check("droid resume picker", agent("droid").session_from_argv({ "droid", "resume" }), nil)
check("droid chat", agent("droid").matches("droid", { "droid", "--auto", "high" }), true)
check("droid resume subcommand", agent("droid").matches("droid", { "droid", "resume" }), true)
check("droid daemon not a chat",
  agent("droid").matches("droid", { "droid", "daemon", "--remote-access" }), false)
check("droid exec not a chat", agent("droid").matches("droid", { "droid", "exec", "run" }), false)

-- The newest-file fallback's id, one sample path per agent that has one.
for _, t in ipairs({
  { "claude", claude_file, "cccccccc-4444-4555-8666-dddddddddddd" },
  { "codex", rollout, "aaaaaaaa-1111-4222-8333-bbbbbbbbbbbb" },
  { "droid", HOME .. "/.factory/sessions/-w/" .. uuid .. ".jsonl", uuid },
}) do
  check("id_from_file " .. t[1], agent(t[1]).id_from_file(t[2]), t[3])
end

-- Commands that reopen a chat
local function cmd(pane, accepts) return M.join(M.resume_argv(pane, accepts or new_fx)) end
check("fx keeps real options, drops relaunch internals",
  cmd({ app = "fx", id = "ID1", store = "v2",
        argv = { "fx", "resume", "OLD", "--upgrade-relaunch", "abc123", "--model", "m1", "--fast" } }),
  "fx --model m1 --fast --resume ID1")
check("fx drops --sessions-v2 when unsupported",
  cmd({ app = "fx", id = "ID2", store = "v2", argv = { "fx", "--sessions-v2", "--resume", "ID2" } }),
  "fx --resume ID2")
check("older fx keeps --sessions-v2",
  cmd({ app = "fx", id = "ID3", store = "v2", argv = { "fx" } }, old_fx),
  "fx --sessions-v2 --resume ID3")
check("fx missing dev build falls back to fx",
  cmd({ app = "fx", id = "ID4", argv = { "/nonexistent/zig-out/bin/fx" } }), "fx --resume ID4")
check("fx option=value",
  cmd({ app = "fx", id = "ID5", argv = { "fx", "--effort=high", "-r", "OLD" } }), "fx --effort=high --resume ID5")
check("claude keeps permission mode and allow-dangerously-skip-permissions",
  cmd({ app = "claude", id = uuid,
        argv = { "node", "/usr/local/bin/claude", "--allow-dangerously-skip-permissions",
                 "--permission-mode", "plan", "--verbose" } }),
  "claude --allow-dangerously-skip-permissions --permission-mode plan --resume " .. uuid)
check("agy resume keeps session flags",
  cmd({ app = "agy", id = uuid,
        argv = { "agy", "--dangerously-skip-permissions", "--model", "carbon", "--conversation=OLD" } }),
  "agy --dangerously-skip-permissions --model carbon --resume " .. uuid)
check("codex resume with model",
  cmd({ app = "codex", id = uuid, argv = { "codex", "-m", "gpt-5", "--full-auto" } }),
  "codex resume -m gpt-5 " .. uuid)
check("claude typed by name",
  cmd({ app = "claude", id = uuid,
        argv = { "/opt/homebrew/bin/claude", "--resume", uuid, "--model", "sonnet" } }),
  "claude --model sonnet --resume " .. uuid)
check("devin resume keeps options, drops model",
  cmd({ app = "devin", id = "aquamarine-potassium",
        argv = { "devin", "--model", "claude-opus-4.6", "--sandbox",
                 "--permission-mode", "dangerous", "--config", "/tmp/d.json" } }),
  "devin -r aquamarine-potassium --sandbox --permission-mode dangerous --config /tmp/d.json")
check("droid resume",
  cmd({ app = "droid", id = uuid, argv = { "droid", "--auto", "high", "--resume", "OLD" } }),
  "droid --auto high --resume " .. uuid)
check("quote spaces", M.join({ "cd", "/a b/it's" }), "cd '/a b/it'\\''s'")

-- What a tab runs (process IDs above any real pid_max, so /proc never answers)
local proc = {
  foreground = { pid = 90000003, name = "fx", cwd = "/w" },
  ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" }, { pid = 90000001, name = "login" } },
}
local info = {
  ps = { [90000003] = { age = 10, args = "fx --resume ID9" } },
  files = { [90000003] = { HOME .. "/.fx/sessions/v2/ID9/lock" } },
  now = os.time(),
}
local pane = M.describe(proc, info)
check("describe fx chat", { pane.kind, pane.app, pane.id, pane.cwd }, { "chat", "fx", "ID9", "/w" })
pane = M.describe({ foreground = { pid = 90000002, name = "-zsh", cwd = "/w" } }, { ps = {}, files = {}, now = 0 })
check("describe shell", { pane.kind, pane.cwd }, { "shell", "/w" })
pane = M.describe({ foreground = { pid = 90000005, name = "sleep", cwd = "/w" },
                    ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
                  { ps = { [90000005] = { age = 1, args = "sleep 4242" } }, files = {}, now = 0 })
check("describe program", { pane.kind, pane.argv }, { "program", { "sleep", "4242" } })
pane = M.describe({ foreground = { pid = 90000007, name = "bash", cwd = "/w" },
                    ancestors = { { pid = 90000006, name = "claude", cwd = "/w" }, { pid = 90000002, name = "zsh" } } },
                  { ps = { [90000006] = { age = 1, args = "claude --resume " .. uuid }, [90000007] = { age = 1, args = "bash -c ls" } },
                    files = {}, now = 0 })
check("describe claude running a tool", { pane.kind, pane.app, pane.id }, { "chat", "claude", uuid })
pane = M.describe({
  foreground = { pid = 90000010, name = "bash", cwd = "/w" },
  ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
  { ps = { [90000010] = { age = 1, args = "/bin/sh /usr/bin/command claude --resume " .. uuid },
          [90000011] = { age = 1, args = "claude --resume " .. uuid .. " --model sonnet" } },
    files = {}, children = { [90000010] = { 90000011 } }, now = 0 })
check("wrapped claude found below the foreground",
  { pane.kind, pane.app, pane.id }, { "chat", "claude", uuid })
pane = M.describe({
  foreground = { pid = 90000030, name = "devin", cwd = "/w" },
  ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
  { ps = { [90000030] = { age = 1, args = "devin" },
          [90000031] = { age = 1, args = "devin acp --process-model=in-process" } },
    files = { [90000031] = { HOME .. "/.local/share/devin/cli/session_locks/moon-unit.lock" } },
    children = { [90000030] = { 90000031 } }, now = 0 })
check("devin session from the child's lock",
  { pane.kind, pane.app, pane.id }, { "chat", "devin", "moon-unit" })
pane = M.describe({ foreground = { pid = 90000020, name = "bash", cwd = "/w" },
                    ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
                  { ps = { [90000020] = { age = 1, args = "/bin/sh /usr/bin/command vim" } },
                    files = {}, now = 0 })
check("command launcher unwrapped", { pane.kind, pane.argv }, { "program", { "vim" } })
pane = M.describe({ foreground = { pid = 90000021, name = "command", cwd = "/w" },
                    ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
                  { ps = { [90000021] = { age = 1, args = "command sleep 5" } }, files = {}, now = 0 })
check("bare command launcher unwrapped", { pane.kind, pane.argv }, { "program", { "sleep", "5" } })
pane = M.describe({
  foreground = { pid = 90000040, name = "claude", cwd = "/w" },
  ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } },
  resume_records = { { program = "claude", command = { "claude", "--resume", uuid } } } },
  { ps = { [90000040] = { age = 1, args = "claude" } }, files = {}, now = 0 })
check("claude conversation from Rex OSC 7577 resume record",
  { pane.kind, pane.app, pane.id }, { "chat", "claude", uuid })
pane = M.describe({
  foreground = { pid = 90000041, name = "claude", cwd = "/w" },
  ancestors = { { pid = 90000002, name = "zsh", cwd = "/w" } } },
  { ps = { [90000041] = { age = 1, args = "claude -p 'long inline prompt'" } }, files = {}, now = 0 })
check("one-shot claude -p treated as shell so prompt is never dumped", pane.kind, "shell")
check("default window label stripped", M.custom_window_label("Window 841f6cc5", "window:01a2-841f6cc5"), nil)
check("custom window label kept", M.custom_window_label("App Builds", "window:01a2-841f6cc5"), "App Builds")
check("default block label stripped", M.custom_block_label("shell", "block:01a2-841f6cc5"), nil)
check("custom block label kept", M.custom_block_label("Worker", "block:01a2-841f6cc5"), "Worker")

-- Blank sessions
local function shell_session(cwd)
  return { windows = { { layout = { pane = { kind = "shell", cwd = cwd } } } } }
end
check("default session", M.is_default_session(shell_session(HOME)), true)
check("not default elsewhere", M.is_default_session(shell_session("/w")), false)
check("blank server", M.is_blank({ sessions = { shell_session(HOME) } }), true)

-- Matching saved tabs to the tabs Rex restored
local function leaf(p) return { pane = p } end
local saved = { sessions = {
  { session_id = "s1", label = "work", windows = {
    { window_id = "w1", label = "App Builds", layout = { split = { direction = "horizontal", ratio = 0.5,
      before = leaf({ block_id = "b1", label = "Agent", kind = "chat", app = "fx", id = "A", store = "v2", argv = { "fx" }, cwd = "/w" }),
      after = leaf({ block_id = "b2", kind = "program", argv = { "sleep", "4242" }, cwd = "/w" }) } } },
    { layout = leaf({ block_id = "b3", kind = "chat", app = "fx", id = "B", store = "v2", argv = { "fx" }, cwd = "/w" }) },
    { layout = leaf({ block_id = "b4", kind = "chat", app = "fx", id = "C", store = "v2", argv = { "fx" }, cwd = "/w" }) },
    { layout = leaf({ block_id = "b5", kind = "chat", app = "fx", id = "D", store = "v2", argv = { "fx" }, cwd = "/other" }) },
  } },
  { session_id = "gone", label = "renamed-elsewhere", windows = {
    { layout = leaf({ block_id = "x1", kind = "chat", app = "fx", id = "E", store = "v2", argv = { "fx" }, cwd = "/w" }) },
  } },
} }
local live = { sessions = {
  { session_id = "s1", label = "agent-renamed", windows = {
    { window_id = "w1", layout = { split = { direction = "horizontal", ratio = 0.5,
      before = leaf({ block_id = "b1", kind = "shell", cwd = "/w" }),
      after = leaf({ block_id = "b2", kind = "shell", cwd = "/w" }) } } },
    { layout = leaf({ block_id = "b3", kind = "program", argv = { "vim" }, cwd = "/w" }) },
    { layout = leaf({ block_id = "b4", kind = "shell", cwd = "/w" }) },
    { layout = leaf({ block_id = "b5", kind = "shell", cwd = "/w" }) },
  } },
  { session_id = "new-id", label = "renamed-elsewhere", windows = {
    { layout = leaf({ block_id = "y1", kind = "shell", cwd = "/w" }) },
  } },
} }
local opts = { dir_exists = function() return true end }
local function plan(open, extra)
  for k, v in pairs(extra or {}) do opts[k] = v end
  local writes, notes, _, relabels = M.plan_reopen(saved, live, open or {}, opts)
  local out, labels = {}, {}
  for _, w in ipairs(writes) do out[#out + 1] = w.block_id .. "=" .. w.data end
  for _, r in ipairs(relabels or {}) do
    labels[#labels + 1] = r.kind .. ":" .. (r.window_id or r.block_id or r.session_id) .. "=" .. r.label
  end
  return out, notes, labels
end
-- fx --help is looked up for real; make it a version without --sessions-v2.
local real_exec = rex.exec
rex.exec = function(argv, o)
  if argv[2] == "--help" then return { ok = true, code = 0, stdout = "-r, --resume [last|<id>]", stderr = "" } end
  return real_exec(argv, o)
end
local writes, notes, relabels = plan({ ["fx:C"] = true })
check("reopen plan types without trailing newline", writes, {
  "b1=fx --resume A",
  "b2=sleep 4242",
  "b5=cd /other && fx --resume D",
  "y1=fx --resume E",
})
check("reopen restores drifted session, tab, and pane labels", relabels, {
  "session:s1=work",
  "window:w1=App Builds",
  "block:b1=Agent",
})
check("reopen notes", notes, {
  "work tab 2: the tab is busy, left alone",
  "work tab 3: fx chat C is already open",
})

-- Scrollback planning includes plain shells, skips busy/seen panes, respects scrollback=false.
saved.sessions[1].windows[1].layout.split.before.pane.scrollback = "h1"
saved.sessions[1].windows[2].layout.pane.scrollback = "h3"
saved.sessions[1].windows[3].layout.pane.scrollback = "h4"
local _, _, _, _, _, sbs = M.plan_reopen(saved, live, {}, { dir_exists = function() return true end, skip_scrollback = { b4 = true } })
local sb_ids = {}
for _, sb in ipairs(sbs) do sb_ids[#sb_ids + 1] = sb.block_id .. ":" .. sb.hash end
check("reopen plans scrollback for idle unmatched-command panes only, skipping busy and seen", sb_ids, { "b1:h1" })
local _, _, _, _, _, sbs_off = M.plan_reopen(saved, live, {}, { dir_exists = function() return true end, scrollback = false })
check("scrollback=false disables screen replay", #sbs_off, 0)
saved.sessions[1].windows[1].layout.split.before.pane.scrollback = nil
saved.sessions[1].windows[2].layout.pane.scrollback = nil
saved.sessions[1].windows[3].layout.pane.scrollback = nil

-- Scrollback sanitization, trimming, and line/byte caps
local dirty_vt = "\27]0;Evil Title\7\27[2J\27[1;32mhello\27[0m   \r\n"
  .. "line2\27[3A\7\r\n"
  .. "\27[38;2;145;215;227magy --conversation=abc\27[0m\r\n\r\n   \r\n"
check("prepare_scrollback keeps SGR, strips OSC/CSI/BEL, trims trailing blanks",
  M.prepare_scrollback(dirty_vt, 10, 4096),
  "\27[1;32mhello\27[0m\r\nline2\r\n\27[38;2;145;215;227magy --conversation=abc\27[0m")
check("prepare_scrollback caps lines and bytes from the tail",
  M.prepare_scrollback("one\ntwo\nthree\nfour\n", 2, 100),
  "three\r\nfour\27[0m")
check("prepare_scrollback drops oldest lines to fit max_bytes",
  M.prepare_scrollback("aaaaaaaaaa\nbbbbbbbbbb\ncccc\n", 10, 12),
  "cccc\27[0m")
check("prepare_scrollback returns nil for blank screen", M.prepare_scrollback("   \r\n\27[0m \n"), nil)

-- Rolling snapshot fingerprint & per-server pruning
local snap_a = { saved_at = "2026-12-16T08:45:00Z", sessions = {
  { session_id = "s1", label = "work", windows = {
    { window_id = "w1", layout = leaf({ block_id = "b1", kind = "chat", app = "agy", id = uuid, cwd = "/w", scrollback = "hash1" }) } } } } }
local snap_a_refreshed = { saved_at = "2026-12-16T08:49:00Z", sessions = {
  { session_id = "s1", label = "work", windows = {
    { window_id = "w1", layout = leaf({ block_id = "b1", kind = "chat", app = "agy", id = uuid, cwd = "/w", scrollback = "hash2" }) } } } } }
local snap_b_closed = { saved_at = "2026-12-16T08:50:00Z", sessions = {
  { session_id = "s1", label = "work", windows = {
    { window_id = "w1", layout = leaf({ block_id = "b1", kind = "shell", cwd = "/w", scrollback = "hash3" }) } } } } }
check("fingerprint ignores saved_at and scrollback so idle ticks refresh in place",
  M.snapshot_fingerprint(snap_a) == M.snapshot_fingerprint(snap_a_refreshed), true)
check("fingerprint changes when a chat exits to a shell",
  M.snapshot_fingerprint(snap_a) ~= M.snapshot_fingerprint(snap_b_closed), true)

local prune_input = {
  { id = "new-3", server = { instance_id = "new" } },
  { id = "new-2", server = { instance_id = "new" } },
  { id = "new-1", server = { instance_id = "new" } },
  { id = "prev-2", server = { instance_id = "prev" } },
  { id = "prev-1", server = { instance_id = "prev" } },
  { id = "old-1", server = { instance_id = "old" } },
}
local kept, dropped = M.select_pruned_snapshots(prune_input, 2, 2)
local kept_ids, dropped_ids = {}, {}
for _, s in ipairs(kept) do kept_ids[#kept_ids + 1] = s.id end
for _, s in ipairs(dropped) do dropped_ids[#dropped_ids + 1] = s.id end
check("per-server pruning protects previous server from new-server churn",
  { kept_ids, dropped_ids }, { { "new-3", "new-2", "prev-2", "prev-1" }, { "new-1", "old-1" } })
writes = plan({}, { programs = false })
check("programs=false only types chats", #writes, 4)
live.sessions[1].windows[1].layout.split.before.pane = { block_id = "b1", kind = "chat", app = "fx", id = "A" }
writes = plan({}, { programs = true })
check("a chat already in its tab is left alone", writes[1], "b2=sleep 4242")
live.sessions[1].windows[1].layout.split.after.pane = { block_id = "b2", kind = "program", argv = { "sleep", "4242" } }
writes, notes = plan({})
check("a program still running in its tab is left alone quietly",
  { writes[1], notes }, { "b4=fx --resume C", { "work tab 2: the tab is busy, left alone" } })
rex.exec = real_exec

-- The palette's conflict picker (matches by label or session_id)
local P = dofile(here .. "/rex_durable.lua")
local entry = { sessions = { { label = "work", session_id = "s1" },
                           { label = "play", session_id = "s2" } } }
local live_list = { { label = "work", session_id = "x9" }, { label = "renamed", session_id = "s2" } }
check("conflicting labels, all (label and session_id)", P.conflicting_labels(entry, "all", live_list), { "work", "play" })
check("conflicting labels, scoped label hit", P.conflicting_labels(entry, "s1", live_list), { "work" })
check("conflicting labels, scoped miss",
  P.conflicting_labels({ sessions = { { label = "other", session_id = "s9" } } }, "s9", live_list), {})

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then rex.stop(1) end

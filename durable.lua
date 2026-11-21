--[[
rex-durable: keep the programs in your Rex tabs across server restarts and
reboots.

Rex saves your sessions, tabs, and splits when its server stops, and brings
them back when it starts again. The programs that were running in them don't
come back: every tab returns as an empty shell. rex-durable remembers what was
running in each tab and puts it back after a restart:

  * fx, Claude Code, Codex, Devin, and Droid chats reopen on their own
    conversation.
  * Any other program is typed at the prompt but not run. You press Enter.
  * Plain shells are left alone.

Run it as a service with install.sh, or by hand:

  rex do durable.lua --all                        watch, save, and restore
  rex do durable.lua mode=status                  what is saved
  rex do durable.lua mode=save                    save now
  rex do durable.lua mode=reopen [dry_run=true]   reopen programs in their tabs
  rex do durable.lua mode=checkpoint [name=NAME] [session=SESSION]
                                                 pin a copy of the latest save
  rex do durable.lua mode=checkpoints [json=true] list pinned checkpoints
  rex do durable.lua mode=restore [from=NAME] [session=SESSION]
                    [on_conflict=replace|alongside|merge]
                                                 restore a pinned checkpoint
  rex do durable.lua mode=rebuild [from=NAME]     rebuild saved sessions
  rex do durable.lua mode=version

https://github.com/fazxes/rex-durable (MIT License)
]]

local M = {}
M.VERSION = "0.1.0"

local TERMINAL = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local SAVE_EVERY = 30         -- seconds between saves while watching
local SAVE_AFTER_CHANGE = 5   -- seconds to wait after a change before saving
local KEEP_SNAPSHOTS = 10     -- saves kept, one per server instance
local MAX_AGE_DAYS = 30       -- older saves are never restored on their own
local TYPE_DELAY = 0.4        -- seconds between reopened programs
local SETTLE_TRIES = 10       -- tries while restored tabs finish starting their shells
local SETTLE_WAIT = 3         -- seconds between those tries

local SHELLS = {
  bash = true, csh = true, dash = true, elvish = true, fish = true, ksh = true,
  nu = true, sh = true, tcsh = true, xonsh = true, zsh = true,
}

local UUID = "%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x"

local args = rex.args or {}
local HOME = os.getenv("HOME") or ""

---------------------------------------------------------------------------
-- Small helpers

local function stamp() return os.date("%Y-%m-%d %H:%M:%S") end
local function now_iso() return os.date("!%Y-%m-%dT%H:%M:%SZ") end

local function log(message) print(stamp() .. " " .. message) end

local function basename(path)
  return tostring(path or ""):match("([^/]+)/*$") or ""
end

local function list(t) return type(t) == "table" and t or {} end

function M.quote(word)
  word = tostring(word)
  if word ~= "" and word:match("^[%w@%%+=:,%./_%-]+$") then return word end
  local escaped = word:gsub("'", "'\\''")
  return "'" .. escaped .. "'"
end

function M.join(argv)
  local out = {}
  for i, word in ipairs(argv) do out[i] = M.quote(word) end
  return table.concat(out, " ")
end

local function run(argv, opts)
  return rex.exec(argv, opts)  -- nil only when the program could not start
end

local function stdout_of(argv, opts)
  local r = run(argv, opts)
  return r and r.stdout or ""
end

local function lines(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

local function write_file(path, data)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  f:write(data)
  f:close()
  return os.rename(tmp, path)
end

local function read_json(path)
  local text = read_file(path)
  if not text then return nil end
  return rex.json.decode(text)
end

local function write_json(path, value)
  return write_file(path, rex.json.encode(value, { indent = true }) .. "\n")
end

local function file_exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function dir_exists(path)
  local r = run({ "test", "-d", path })
  return r ~= nil and r.ok
end

local function list_dir(dir, suffix)
  local out = {}
  local r = run({ "ls", "-1", dir })
  if not (r and r.ok) then return out end
  for _, name in ipairs(lines(r.stdout)) do
    if not suffix or name:sub(-#suffix) == suffix then out[#out + 1] = dir .. "/" .. name end
  end
  return out
end

local OS = stdout_of({ "uname", "-s" }):gsub("%s+$", "")
local IS_MAC = OS == "Darwin"
M.OS = OS

local STATE_DIR = args.state_dir
  or (IS_MAC and (HOME .. "/Library/Application Support/rex-durable"))
  or ((os.getenv("XDG_STATE_HOME") or (HOME .. "/.local/state")) .. "/rex-durable")
local SNAP_DIR = STATE_DIR .. "/snapshots"
local CHECKPOINT_DIR = STATE_DIR .. "/checkpoints"
local STATE_FILE = STATE_DIR .. "/state.json"
M.STATE_DIR = STATE_DIR

local function notify(message)
  if args.notify == false then return end
  if IS_MAC then
    run({ "osascript", "-e", "on run argv",
          "-e", "display notification (item 1 of argv) with title \"Rex\"",
          "-e", "end run", message })
  else
    run({ "notify-send", "Rex", message })
  end
end

-- Print a result; actions from the command palette also show it as a notification.
local function tell(message)
  print(message)
  if args.palette == true then notify(message) end
end

---------------------------------------------------------------------------
-- Processes: what is running in a tab, its command line, and its open files

-- ps prints elapsed time as [[dd-]hh:]mm:ss.
function M.parse_etime(text)
  text = text or ""
  local days, rest = text:match("^(%d+)%-(.+)$")
  if not days then days, rest = "0", text end
  local seconds = 0
  for n in rest:gmatch("%d+") do seconds = seconds * 60 + tonumber(n) end
  return tonumber(days) * 86400 + seconds
end

function M.parse_ps(text)
  local out = {}
  for _, line in ipairs(lines(text)) do
    local pid, etime, command = line:match("^%s*(%d+)%s+(%S+)%s*(.*)$")
    if pid then out[tonumber(pid)] = { age = M.parse_etime(etime), args = command } end
  end
  return out
end

local function processes(pids)
  if #pids == 0 then return {} end
  return M.parse_ps(stdout_of({ "ps", "-o", "pid=,etime=,args=", "-p", table.concat(pids, ",") }))
end

-- lsof -F output: "p<pid>" starts a process, "n<path>" names one of its files.
function M.parse_lsof(text)
  local out, pid = {}, nil
  for _, line in ipairs(lines(text)) do
    local kind, rest = line:sub(1, 1), line:sub(2)
    if kind == "p" then
      pid = tonumber(rest)
      out[pid] = out[pid] or {}
    elseif kind == "n" and pid then
      table.insert(out[pid], rest)
    end
  end
  return out
end

local function open_files(pids)
  if #pids == 0 then return {} end
  local r = run({ "lsof", "-nP", "-w", "-Fpn", "-p", table.concat(pids, ",") })
  if r then return M.parse_lsof(r.stdout) end
  -- No lsof (common on minimal Linux): read /proc/<pid>/fd instead.
  local argv = { "sh", "-c",
    'for p in "$@"; do for f in /proc/$p/fd/*; do ' ..
    'l=$(readlink "$f" 2>/dev/null) && printf "p%s\\nn%s\\n" "$p" "$l"; done; done', "sh" }
  for _, pid in ipairs(pids) do argv[#argv + 1] = tostring(pid) end
  return M.parse_lsof(stdout_of(argv))
end

local SCAN_DEPTH = 3  -- how far below a tab's foreground process to look for chats

-- Every process's children, from one ps for the whole system: parent pid to
-- the pids it started.
local function children_map()
  local children = {}
  for line in stdout_of({ "ps", "-axo", "pid=,ppid=" }):gmatch("[^\n]+") do
    local pid, ppid = line:match("^%s*(%d+)%s+(%d+)%s*$")
    if pid then
      children[tonumber(ppid)] = children[tonumber(ppid)] or {}
      table.insert(children[tonumber(ppid)], tonumber(pid))
    end
  end
  return children
end

-- A process's descendants, breadth-first so the nearest come first.
local function descendants_of(pid, children, depth)
  local out, seen, frontier = {}, { [pid] = true }, { pid }
  for _ = 1, depth do
    local next_frontier = {}
    for _, parent in ipairs(frontier) do
      for _, child in ipairs(children[parent] or {}) do
        if not seen[child] then
          seen[child] = true
          out[#out + 1] = child
          next_frontier[#next_frontier + 1] = child
        end
      end
    end
    frontier = next_frontier
  end
  return out
end

-- Which of these paths some process has open right now.
local function held_files(paths)
  local held = {}
  if #paths == 0 then return held end
  local argv = { "lsof", "-nP", "-w", "-Fn", "--" }
  for _, p in ipairs(paths) do argv[#argv + 1] = p end
  local r = run(argv)
  if r then
    for _, line in ipairs(lines(r.stdout)) do
      if line:sub(1, 1) == "n" then held[line:sub(2)] = true end
    end
    return held
  end
  if IS_MAC then return held end
  argv = { "find", "/proc", "-mindepth", "3", "-maxdepth", "3", "-path", "/proc/[0-9]*/fd/*",
           "-type", "l", "(" }
  for i, p in ipairs(paths) do
    if i > 1 then argv[#argv + 1] = "-o" end
    argv[#argv + 1] = "-lname"
    argv[#argv + 1] = p
  end
  for _, word in ipairs({ ")", "-printf", "%l\\n" }) do argv[#argv + 1] = word end
  for _, line in ipairs(lines(stdout_of(argv))) do held[line] = true end
  return held
end

local function mtimes(paths)
  local out = {}
  if #paths == 0 then return out end
  local argv = IS_MAC and { "stat", "-f", "%m %N" } or { "stat", "-c", "%Y %n" }
  for _, p in ipairs(paths) do argv[#argv + 1] = p end
  for _, line in ipairs(lines(stdout_of(argv))) do
    local t, path = line:match("^(%d+) (.+)$")
    if t then out[path] = tonumber(t) end
  end
  return out
end

local function split_words(text)
  local out = {}
  for word in (text or ""):gmatch("%S+") do out[#out + 1] = word end
  return out
end

-- The exact command line on Linux; on macOS, ps's words, which is enough for
-- the options rex-durable keeps.
local function argv_of(pid, ps)
  if not IS_MAC then
    local raw = read_file("/proc/" .. pid .. "/cmdline")
    if raw and #raw > 0 then
      local out, from = {}, 1
      while from <= #raw do
        local nul = raw:find("\0", from, true) or (#raw + 1)
        out[#out + 1] = raw:sub(from, nul - 1)
        from = nul + 1
      end
      if #out > 0 then return out end
    end
  end
  return split_words(ps and ps.args)
end

-- The tab's process chain, closest to the screen first, without login.
function M.chain_of(proc)
  local out, seen, candidates = {}, {}, {}
  if type(proc) ~= "table" then return out end
  if proc.foreground then candidates[#candidates + 1] = proc.foreground end
  for _, p in ipairs(list(proc.ancestors)) do candidates[#candidates + 1] = p end
  for _, p in ipairs(candidates) do
    if p.pid and not seen[p.pid] and p.name ~= "login" then
      seen[p.pid] = true
      out[#out + 1] = p
    end
  end
  return out
end

local function shell_name(word)
  return basename(tostring(word or ""):gsub("^%-", ""))
end

local function is_shell(p)
  return SHELLS[shell_name(p.name)] == true
end

---------------------------------------------------------------------------
-- Chats: which conversation a running agent is on

local function under(path, dir)
  return path:sub(1, #dir) == dir and path:sub(#dir + 1) or nil
end

local function codex_cwd(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local first = f:read("*l")
  f:close()
  local meta = first and rex.json.decode(first)
  local payload = type(meta) == "table" and (meta.payload or meta) or {}
  return payload.cwd
end

-- Claude Code writes ~/.claude/projects/<folder with non-alphanumerics as ->/<id>.jsonl.
function M.claude_slug(cwd) return (tostring(cwd or ""):gsub("[^%w]", "-")) end

-- The folder's physical path, the way realpathSync resolves it; nil when the
-- folder isn't there.
local function physical_dir(dir)
  if not dir or dir == "" then return nil end
  local r = run({ "realpath", dir })
  if r and r.ok then return ((r.stdout or ""):gsub("%s+$", "")) end
end

-- Droid names a session folder after the working directory's real path with
-- its separators turned to "-"; dots, spaces, and underscores stay as they
-- are, unlike Claude Code's folder names.
function M.droid_slug(cwd)
  local dir = physical_dir(cwd) or cwd or ""
  dir = dir:gsub("/+$", ""):gsub("^/+", ""):gsub("/+", "-")
  return "-" .. dir
end

-- Whether a process is the given app, including Node launchers such as
-- `node /usr/local/bin/claude`.
local function is_app(app, name, argv)
  argv = list(argv)
  if basename(name) == app or basename(argv[1]) == app then return true end
  if basename(argv[1]):match("^node") then
    for i = 2, math.min(#argv, 3) do
      local a = argv[i] or ""
      if basename(a) == app or a:find("/" .. app .. "/", 1, true)
        or (app == "claude" and a:find("claude-code", 1, true)) then
        return true
      end
    end
  end
  return false
end

local function named(app)
  return function(name, argv)
    return basename(name) == app or basename(list(argv)[1]) == app
  end
end

-- droid's subcommands that aren't chats.
local DROID_COMMANDS = {
  analytics = true, computer = true, daemon = true, doctor = true, exec = true,
  find = true, help = true, loop = true, mcp = true, plugin = true,
  search = true, update = true,
}

-- The chat programs rex-durable knows, in the order a pane's processes are
-- tried. Each entry recognizes its program, finds the conversation it is on,
-- and builds the arguments that resume it. values and switches are the options
-- kept on reopen; anything else on the original command line, such as an
-- internal relaunch flag, is dropped. session_file_held marks the agents that
-- keep the session's file open, so a held file means the chat is running.
M.AGENTS = {
  {
    app = "fx",
    matches = named("fx"),
    -- fx holds ~/.fx/sessions/v2/<id>/lock (older: ~/.fx/sessions/<id>/session.lock).
    session_from_files = function(files, home)
      for _, f in ipairs(list(files)) do
        local rest = under(f, (home or HOME) .. "/.fx/sessions/")
        if rest then
          local id = rest:match("^v2/([%w_%-]+)/lock$")
          if id then return id, nil, "v2" end
          id = rest:match("^([%w_%-]+)/session%.lock$")
          if id then return id, nil, "v1" end
        end
      end
    end,
    values = { ["--model"] = true, ["--effort"] = true, ["--provider"] = true,
               ["--add-dir"] = true, ["--context-limit"] = true },
    switches = { ["--fast"] = true, ["--no-fast"] = true, ["--ultrafast"] = true,
                 ["--no-ultrafast"] = true, ["--no-additional-dirs"] = true,
                 ["--sessions-v2"] = true },
    session_file_held = true,
    -- The lock's path, rebuilt from the session for saves that predate it
    -- being recorded.
    session_path = function(pane)
      return HOME .. "/.fx/sessions/" ..
        (pane.store == "v2" and ("v2/" .. pane.id .. "/lock") or (pane.id .. "/session.lock"))
    end,
    resume = function(id, kept, ctx)
      local out, has_v2 = {}, false
      for _, option in ipairs(kept) do
        if option == "--sessions-v2" then
          if ctx.accepts(ctx.exe, "--sessions-v2") and not has_v2 then
            has_v2 = true
            out[#out + 1] = option
          end
        else
          out[#out + 1] = option
        end
      end
      if ctx.pane.store == "v2" and not has_v2 and ctx.accepts(ctx.exe, "--sessions-v2") then
        out[#out + 1] = "--sessions-v2"
      end
      out[#out + 1] = "--resume"
      out[#out + 1] = id
      return out
    end,
  },
  {
    app = "claude",
    matches = function(name, argv) return is_app("claude", name, argv) end,
    -- Claude Code writes ~/.claude/projects/<folder>/<id>.jsonl.
    session_from_files = function(files, home)
      for _, f in ipairs(list(files)) do
        if under(f, (home or HOME) .. "/.claude/projects/") then
          local id = f:match("/(" .. UUID .. ")%.jsonl$")
          if id then return id, f end
        end
      end
    end,
    -- `claude --resume <id>`, `claude -r <id>`, or `claude --session-id <id>`.
    session_from_argv = function(argv)
      argv = list(argv)
      for i = 1, #argv - 1 do
        local a, b = argv[i], argv[i + 1]
        if (a == "--resume" or a == "-r" or a == "--session-id")
          and b:match("^" .. UUID .. "$") then return b end
      end
      for _, a in ipairs(argv) do
        local id = a:match("^%-%-resume=(" .. UUID .. ")$")
          or a:match("^%-%-session%-id=(" .. UUID .. ")$")
        if id then return id end
      end
    end,
    session_files = function(cwd, home)
      return list_dir((home or HOME) .. "/.claude/projects/" .. M.claude_slug(cwd), ".jsonl")
    end,
    id_from_file = function(path) return path:match("/(" .. UUID .. ")%.jsonl$") end,
    values = { ["--model"] = true, ["--permission-mode"] = true, ["--add-dir"] = true,
               ["--settings"] = true, ["--agent"] = true },
    switches = { ["--dangerously-skip-permissions"] = true },
    resume = function(id, kept)
      local out = {}
      for _, word in ipairs(kept) do out[#out + 1] = word end
      out[#out + 1] = "--resume"
      out[#out + 1] = id
      return out
    end,
  },
  {
    app = "codex",
    matches = function(name, argv) return is_app("codex", name, argv) end,
    -- Codex writes ~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl.
    session_from_files = function(files, home)
      for _, f in ipairs(list(files)) do
        if under(f, (home or HOME) .. "/.codex/sessions/") then
          local id = f:match("rollout%-.*%-(" .. UUID .. ")%.jsonl$")
          if id then return id, f end
        end
      end
    end,
    -- `codex resume <id>`.
    session_from_argv = function(argv)
      argv = list(argv)
      for i = 1, #argv - 1 do
        if argv[i] == "resume" and argv[i + 1]:match("^" .. UUID .. "$") then
          return argv[i + 1]
        end
      end
    end,
    session_files = function(cwd, home, age)
      local minutes = tostring(math.floor((age or 0) / 60) + 2)
      local out = {}
      for _, path in ipairs(lines(stdout_of({ "find", (home or HOME) .. "/.codex/sessions",
                                            "-name", "rollout-*.jsonl", "-mmin", "-" .. minutes }))) do
        if codex_cwd(path) == cwd then out[#out + 1] = path end
      end
      return out
    end,
    id_from_file = function(path) return path:match("%-(" .. UUID .. ")%.jsonl$") end,
    values = { ["-m"] = true, ["--model"] = true, ["-p"] = true, ["--profile"] = true,
               ["-s"] = true, ["--sandbox"] = true, ["-a"] = true,
               ["--ask-for-approval"] = true, ["--add-dir"] = true, ["-c"] = true,
               ["--config"] = true },
    switches = { ["--dangerously-bypass-approvals-and-sandbox"] = true,
                 ["--search"] = true, ["--oss"] = true },
    session_file_held = true,
    resume = function(id, kept)
      local out = { "resume" }
      for _, word in ipairs(kept) do out[#out + 1] = word end
      out[#out + 1] = id
      return out
    end,
  },
  {
    app = "devin",
    matches = named("devin"),
    -- The `devin acp` child holds
    -- ~/.local/share/devin/cli/session_locks/<name>.lock.
    session_from_files = function(files, home)
      for _, f in ipairs(list(files)) do
        local rest = under(f, (home or HOME) .. "/.local/share/devin/cli/session_locks/")
        if rest then
          local id = rest:match("^([%w%-]+)%.lock$")
          if id then return id, f end
        end
      end
    end,
    -- `devin -r <name>` or `devin --resume <name>`.
    session_from_argv = function(argv)
      argv = list(argv)
      for i = 1, #argv - 1 do
        local a, b = argv[i], argv[i + 1]
        if (a == "-r" or a == "--resume") and b:match("^%w[%w%-]*$") then return b end
      end
      for _, a in ipairs(argv) do
        local id = a:match("^%-%-resume=(%w[%w%-]*)$")
        if id then return id end
      end
    end,
    values = { ["--permission-mode"] = true, ["--config"] = true },
    switches = { ["--sandbox"] = true },
    session_file_held = true,
    -- `devin -r` keeps the session's saved model, so --model is never kept.
    resume = function(id, kept)
      local out = { "-r", id }
      for _, word in ipairs(kept) do out[#out + 1] = word end
      return out
    end,
  },
  {
    app = "droid",
    matches = function(name, argv)
      argv = list(argv)
      if not (basename(name) == "droid" or basename(argv[1]) == "droid") then return false end
      return not DROID_COMMANDS[argv[2]]
    end,
    -- droid keeps no per-session file open; its sessions are
    -- ~/.factory/sessions/<folder>/<id>.jsonl, found by the folder fallback.
    session_from_argv = function(argv)
      argv = list(argv)
      for i = 1, #argv - 1 do
        local a, b = argv[i], argv[i + 1]
        if (a == "--resume" or a == "-r" or a == "resume")
          and b:match("^" .. UUID .. "$") then return b end
      end
      for _, a in ipairs(argv) do
        local id = a:match("^%-%-resume=(" .. UUID .. ")$")
        if id then return id end
      end
    end,
    session_files = function(cwd, home)
      return list_dir((home or HOME) .. "/.factory/sessions/" .. M.droid_slug(cwd), ".jsonl")
    end,
    id_from_file = function(path) return path:match("/(" .. UUID .. ")%.jsonl$") end,
    values = { ["--auto"] = true, ["--settings"] = true },
    switches = {},
    resume = function(id, kept)
      local out = {}
      for _, word in ipairs(kept) do out[#out + 1] = word end
      out[#out + 1] = "--resume"
      out[#out + 1] = id
      return out
    end,
  },
}

local function agent_named(app)
  for _, agent in ipairs(M.AGENTS) do
    if agent.app == app then return agent end
  end
end

-- A process's open files plus its descendants': an agent's session file is
-- often held by a child, like devin's `devin acp`.
local function files_of(p, info)
  local out = list(info.files[p.pid])
  for _, dpid in ipairs(descendants_of(p.pid, info.children or {}, SCAN_DEPTH)) do
    for _, f in ipairs(info.files[dpid] or {}) do out[#out + 1] = f end
  end
  return out
end

-- The processes a tab might be running a chat in: the foreground process,
-- then its descendants (a `command`-style wrapper puts the real agent one
-- level down), then the ancestors the terminal reported.
local function agent_candidates(proc, info)
  local out, seen = {}, {}
  local function add(p)
    if p and p.pid and not seen[p.pid] then seen[p.pid] = true; out[#out + 1] = p end
  end
  if proc.foreground then add(proc.foreground) end
  if proc.foreground and proc.foreground.pid then
    for _, dpid in ipairs(descendants_of(proc.foreground.pid, info.children or {}, SCAN_DEPTH)) do
      add({ pid = dpid })
    end
  end
  for _, p in ipairs(M.chain_of(proc)) do add(p) end
  return out
end

local function chat_in(p, info)
  local argv = argv_of(p.pid, info.ps[p.pid])
  local name = p.name or argv[1]
  for _, agent in ipairs(M.AGENTS) do
    if agent.matches(name, argv) then
      local id, file, store
      if agent.session_from_files then
        id, file, store = agent.session_from_files(files_of(p, info), HOME)
      end
      if not id and agent.session_from_argv then id = agent.session_from_argv(argv) end
      return { kind = "chat", app = agent.app, id = id, session_file = file,
               store = store, argv = argv, pid = p.pid }
    end
  end
end

-- `command X` and `[shell] /usr/bin/command X` are transparent launchers; the
-- command typed back is X's own arguments.
local function unwrap_launcher(argv)
  argv = list(argv)
  local i = 1
  if SHELLS[shell_name(argv[i])] then i = i + 1 end
  if basename(argv[i]) == "command" then
    local out = {}
    for j = i + 1, #argv do out[#out + 1] = argv[j] end
    return out
  end
  return argv
end

-- What a tab is running: a chat, another program, or just its shell.
function M.describe(proc, info)
  local home = HOME
  local chain = M.chain_of(proc)
  if #chain == 0 then return { kind = "shell", cwd = home } end
  local outer = chain[#chain]
  local inner = {}
  for i = 1, is_shell(outer) and #chain - 1 or #chain do inner[i] = chain[i] end
  for _, p in ipairs(agent_candidates(proc, info)) do
    local chat = chat_in(p, info)
    if chat then
      chat.cwd = p.cwd or outer.cwd or home
      return chat
    end
  end
  if #inner == 0 then return { kind = "shell", cwd = outer.cwd or home } end
  local top = inner[#inner]
  return { kind = "program", cwd = top.cwd or outer.cwd or home,
           argv = unwrap_launcher(argv_of(top.pid, info.ps[top.pid])) }
end

-- A chat that keeps no session file open and named none on its command line:
-- use the newest session file for its folder written since it started. Only
-- when it is the only such chat in that folder; otherwise it isn't certain.
local function newest_session_file(pane, info)
  local agent = agent_named(pane.app)
  if not (agent and agent.session_files) then return nil end
  local age = (info.ps[pane.pid] or {}).age or 0
  local since = info.now - age - 5
  local best, best_time
  for path, t in pairs(mtimes(agent.session_files(pane.cwd, HOME, age))) do
    if t >= since and (not best_time or t > best_time) then best, best_time = path, t end
  end
  if not best then return nil end
  return agent.id_from_file(best), best
end

local function resolve_chats(pending, info)
  local groups = {}
  for _, pane in ipairs(pending) do
    local key = pane.app .. "\0" .. tostring(pane.cwd)
    groups[key] = groups[key] or {}
    table.insert(groups[key], pane)
  end
  for _, group in pairs(groups) do
    for _, pane in ipairs(group) do
      if #group == 1 then pane.id, pane.session_file = newest_session_file(pane, info) end
      if not pane.id then
        -- Not sure which conversation it is: bring it back typed, not run.
        pane.kind, pane.app, pane.session_file = "program", nil, nil
        pane.note = "conversation unknown"
      end
    end
  end
end

---------------------------------------------------------------------------
-- Reading Rex: every session, window, split, and what each tab runs

function M.panes(node, out)
  out = out or {}
  if type(node) ~= "table" then return out end
  if node.split then
    M.panes(node.split.before, out)
    M.panes(node.split.after, out)
  elseif node.pane then
    out[#out + 1] = node.pane
  end
  return out
end

local function convert(node, procs, info, pending)
  if type(node) ~= "table" then return nil end
  if node.split then
    local before = convert(node.split.before, procs, info, pending)
    local after = convert(node.split.after, procs, info, pending)
    if not before or not after then return before or after end
    return { split = { direction = node.split.direction, ratio = node.split.ratio or 0.5,
                       before = before, after = after } }
  end
  local proc = node.block_id and procs[node.block_id]
  if not proc then return nil end
  local pane = M.describe(proc, info)
  pane.block_id = node.block_id
  pane.focused = node.focused and true or false
  if pane.kind == "chat" and not pane.id then pending[#pending + 1] = pane end
  return { pane = pane }
end

local function collect()
  local status = assert(rex.call("server.status"))
  local listing = rex.call("session.list") or {}
  local raw, pids, seen_pids = {}, {}, {}
  local foregrounds = {}
  local function add_pid(pid)
    if pid and not seen_pids[pid] then seen_pids[pid] = true; pids[#pids + 1] = pid end
  end
  for _, s in ipairs(list(listing.sessions)) do
    rex.session.attach{ session_id = s.session_id }
    local view, err = rex.session.view{ session_id = s.session_id }
    local entry = { id = s.session_id, label = s.label, view = view, procs = {} }
    if not view then log("couldn't read session " .. tostring(s.label) .. ": " .. tostring(err)) end
    for _, w in ipairs(list(view and view.windows)) do
      for _, layer in ipairs(list(w.layers)) do
        for _, b in ipairs(list(layer.blocks)) do
          if b.creator_name == TERMINAL then
            local proc = rex.block.call(TERMINAL, "process",
              { session_id = s.session_id, block_id = b.block_id }) or {}
            entry.procs[b.block_id] = proc
            for _, p in ipairs(M.chain_of(proc)) do add_pid(p.pid) end
            if proc.foreground and proc.foreground.pid then
              foregrounds[#foregrounds + 1] = proc.foreground.pid
            end
          end
        end
      end
    end
    raw[#raw + 1] = entry
  end

  -- Chats hide below the foreground process: a `command`-style wrapper runs
  -- the real agent as its child. One ps for every pane's subtree.
  local children = children_map()
  for _, pid in ipairs(foregrounds) do
    for _, dpid in ipairs(descendants_of(pid, children, SCAN_DEPTH)) do add_pid(dpid) end
  end
  local info = { ps = processes(pids), files = open_files(pids), now = os.time(),
                 children = children }
  local sessions, pending = {}, {}
  for _, entry in ipairs(raw) do
    if entry.view then
      local windows = {}
      for _, w in ipairs(list(entry.view.windows)) do
        local tiled
        for _, layer in ipairs(list(w.layers)) do
          if layer.kind == "tiled" then tiled = layer break end
        end
        local layout = tiled and convert(tiled.layout, entry.procs, info, pending)
        if layout then
          local label = w.label
          local short = label and label:match("^Window (%x%x%x%x%x%x%x%x)$")
          if short and tostring(w.window_id):sub(-8) == short then label = nil end
          windows[#windows + 1] = { window_id = w.window_id, label = label,
                                    active = w.window_id == entry.view.active_window_id,
                                    layout = layout }
        end
      end
      sessions[#sessions + 1] = { session_id = entry.id, label = entry.label, windows = windows }
    end
  end
  resolve_chats(pending, info)
  for _, s in ipairs(sessions) do
    for _, w in ipairs(s.windows) do
      for _, pane in ipairs(M.panes(w.layout)) do pane.pid = nil end
    end
  end
  return {
    tool = "rex-durable", version = M.VERSION, saved_at = now_iso(),
    server = { instance_id = status.instance_id, started_at = status.started_at },
    sessions = sessions,
  }
end
M.collect = collect

---------------------------------------------------------------------------
-- Saves

local function ensure_dirs() run({ "mkdir", "-p", SNAP_DIR, CHECKPOINT_DIR }) end

local function snapshot_path(instance) return SNAP_DIR .. "/" .. instance .. ".json" end

local function load_snapshots()
  local out = {}
  for _, path in ipairs(list_dir(SNAP_DIR, ".json")) do
    local snap = read_json(path)
    if type(snap) == "table" and type(snap.server) == "table" and snap.saved_at then
      snap.path = path
      out[#out + 1] = snap
    end
  end
  table.sort(out, function(a, b) return a.saved_at > b.saved_at end)
  return out
end

local function save()
  ensure_dirs()
  local snap = collect()
  write_json(snapshot_path(snap.server.instance_id), snap)
  local all = load_snapshots()
  for i = KEEP_SNAPSHOTS + 1, #all do os.remove(all[i].path) end
  return snap
end

local function checkpoint_path(name)
  return CHECKPOINT_DIR .. "/" .. tostring(name):gsub("[^%w%._%-]", "-") .. ".json"
end

local function previous_snapshot(instance)
  for _, snap in ipairs(load_snapshots()) do
    if snap.server.instance_id ~= instance then return snap end
  end
end

local function load_source(name)
  if name then
    local snap = read_json(checkpoint_path(name))
    if not snap then error("no checkpoint named " .. name .. " in " .. CHECKPOINT_DIR, 0) end
    return snap
  end
  return load_snapshots()[1]
end

-- The one saved session a session= argument names, by label or session id.
local function select_sessions(snap, session)
  local matches = {}
  for _, s in ipairs(list(snap.sessions)) do
    if s.label == session or s.session_id == session then matches[#matches + 1] = s end
  end
  if #matches == 0 then error("no session " .. tostring(session) .. " in the save", 0) end
  if #matches > 1 then error("more than one session matches " .. tostring(session), 0) end
  return matches
end

-- The pinned checkpoints, newest first: name, when saved, and session labels.
local function list_checkpoints()
  local all = {}
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
    local snap = read_json(path)
    if type(snap) == "table" and snap.saved_at then
      local sessions = {}
      for _, s in ipairs(list(snap.sessions)) do
        sessions[#sessions + 1] = { label = s.label, session_id = s.session_id }
      end
      all[#all + 1] = { name = basename(path):gsub("%.json$", ""),
                        saved_at = snap.saved_at, sessions = sessions }
    end
  end
  table.sort(all, function(a, b) return a.saved_at > b.saved_at end)
  return all
end

-- One idle shell in the home folder: what Rex opens by default.
function M.is_default_session(s)
  local windows = list(s.windows)
  if #windows ~= 1 then return false end
  local panes = M.panes(windows[1].layout)
  return #panes == 1 and panes[1].kind == "shell"
    and (panes[1].cwd == HOME or panes[1].cwd == HOME .. "/")
end

function M.is_blank(snap)
  for _, s in ipairs(list(snap and snap.sessions)) do
    if not M.is_default_session(s) then return false end
  end
  return true
end

function M.summary(snap)
  local sessions, tabs, chats, programs = 0, 0, 0, 0
  local apps = {}
  for _, s in ipairs(list(snap and snap.sessions)) do
    if not M.is_default_session(s) then
      sessions = sessions + 1
      for _, w in ipairs(list(s.windows)) do
        tabs = tabs + 1
        for _, p in ipairs(M.panes(w.layout)) do
          if p.kind == "chat" then
            chats = chats + 1
            apps[p.app] = (apps[p.app] or 0) + 1
          elseif p.kind == "program" then
            programs = programs + 1
          end
        end
      end
    end
  end
  local parts = {}
  for _, agent in ipairs(M.AGENTS) do
    if apps[agent.app] then parts[#parts + 1] = apps[agent.app] .. " " .. agent.app end
  end
  local text = string.format("%d sessions, %d tabs, %d chats", sessions, tabs, chats)
  if #parts > 0 then text = text .. " (" .. table.concat(parts, ", ") .. ")" end
  return text .. string.format(", %d other programs", programs), chats, programs
end

---------------------------------------------------------------------------
-- Commands that reopen a chat

local fx_help = {}
local function fx_accepts(exe, option)
  if fx_help[exe] == nil then
    local r = run({ exe, "--help" }, { timeout = 10 })
    fx_help[exe] = r and ((r.stdout or "") .. (r.stderr or "")) or false
  end
  if not fx_help[exe] then return option ~= "--sessions-v2" end
  return fx_help[exe]:find(option, 1, true) ~= nil
end
M.fx_accepts = fx_accepts

function M.kept_options(argv, spec)
  local out, i = {}, 2
  argv = list(argv)
  while i <= #argv do
    local a = argv[i]
    i = i + 1
    local name = a:match("^(%-%-?[%w%-]+)=") or a
    if spec.switches[a] then
      out[#out + 1] = a
    elseif spec.values[name] then
      if a ~= name then
        out[#out + 1] = a
      elseif i <= #argv then
        out[#out + 1] = a
        out[#out + 1] = argv[i]
        i = i + 1
      end
    end
  end
  return out
end

local function chat_executable(pane)
  local exe = list(pane.argv)[1]
  if not exe or basename(exe) ~= pane.app then exe = pane.app end
  if exe:find("/", 1, true) and not file_exists(exe) then exe = pane.app end
  return exe
end

function M.resume_argv(pane, accepts)
  accepts = accepts or fx_accepts
  local agent = agent_named(pane.app)
  if not agent then error("no agent " .. tostring(pane.app), 0) end
  local exe = chat_executable(pane)
  local ctx = { pane = pane, exe = exe, accepts = accepts }
  -- Chats are typed by name, never by path, so a shell function that wraps
  -- the agent (secrets, aliases) still runs.
  local argv = { pane.app }
  for _, word in ipairs(agent.resume(pane.id, M.kept_options(pane.argv, agent), ctx)) do
    argv[#argv + 1] = word
  end
  return argv
end

local function command_for(pane)
  if pane.kind == "chat" then return M.join(M.resume_argv(pane)) .. "\n" end
  if pane.kind == "program" and #list(pane.argv) > 0 then return M.join(pane.argv) end
end

-- Chats already running, in Rex or anywhere else, so none is opened twice.
local function open_chats(saved, live)
  local open = {}
  for _, s in ipairs(list(live and live.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do
        if p.kind == "chat" then open[p.app .. ":" .. p.id] = true end
      end
    end
  end
  local paths, owner = {}, {}
  for _, s in ipairs(list(saved.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do
        if p.kind == "chat" then
          local agent = agent_named(p.app)
          if agent and agent.session_file_held then
            local path = agent.session_path and agent.session_path(p) or p.session_file
            if path then
              paths[#paths + 1] = path
              owner[path] = p.app .. ":" .. p.id
            end
          end
        end
      end
    end
  end
  for path in pairs(held_files(paths)) do
    if owner[path] then open[owner[path]] = true end
  end
  return open
end

---------------------------------------------------------------------------
-- Reopening programs in the tabs Rex restored

-- Rex keeps session and block IDs when it restores its own sessions, so a
-- saved tab is found by its block ID first, then by session and position.
function M.plan_reopen(saved, live, open, opts)
  opts = opts or {}
  local writes, notes, busy = {}, {}, 0
  local skip = opts.skip_blocks or {}
  local by_id, by_label, by_block = {}, {}, {}
  for _, s in ipairs(list(live.sessions)) do
    by_id[s.session_id] = s
    by_label[s.label or ""] = by_label[s.label or ""] or {}
    table.insert(by_label[s.label or ""], s)
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do by_block[p.block_id] = { pane = p, session = s } end
    end
  end
  local used, claimed = {}, {}
  for _, s in ipairs(list(saved.sessions)) do
    local target = by_id[s.session_id]
    if not target then
      for _, candidate in ipairs(by_label[s.label or ""] or {}) do
        if not used[candidate.session_id] then target = candidate break end
      end
    end
    if target then used[target.session_id] = true end
    for wi, w in ipairs(list(s.windows)) do
      local want = M.panes(w.layout)
      local have_list
      local tw = target and list(target.windows)[wi]
      if tw and #list(target.windows) == #list(s.windows) then
        have_list = M.panes(tw.layout)
        if #have_list ~= #want then have_list = nil end
      end
      for pi, p in ipairs(want) do
        local where = string.format("%s tab %d", s.label or "session", wi)
        if #want > 1 then where = where .. string.format(" pane %d", pi) end
        local command = command_for(p)
        if command and (p.kind == "chat" or opts.programs ~= false) then
          local hit = by_block[p.block_id]
          local have, session_id = hit and hit.pane, hit and hit.session.session_id
          if not have and have_list then have, session_id = have_list[pi], target.session_id end
          local key = p.kind == "chat" and (p.app .. ":" .. p.id)
          if not have then
            notes[#notes + 1] = where .. ": no matching tab"
          elseif skip[have.block_id] then
            -- Typed into on an earlier try.
          elseif (have.kind == "chat" and key == (have.app .. ":" .. tostring(have.id)))
            or (have.kind == "program" and p.kind == "program"
                and M.join(list(have.argv)) == M.join(list(p.argv))) then
            -- Already running in its own tab.
          elseif have.kind ~= "shell" or claimed[have.block_id] then
            notes[#notes + 1] = where .. ": the tab is busy, left alone"
            busy = busy + 1
          elseif key and open[key] then
            notes[#notes + 1] = where .. ": " .. p.app .. " chat " .. p.id .. " is already open"
          else
            if p.cwd and have.cwd and p.cwd ~= have.cwd and (opts.dir_exists or dir_exists)(p.cwd) then
              command = "cd " .. M.quote(p.cwd) .. " && " .. command
            end
            claimed[have.block_id] = true
            if key then open[key] = true end
            writes[#writes + 1] = { session_id = session_id, block_id = have.block_id,
                                    data = command, where = where, kind = p.kind, key = key or nil }
          end
        end
      end
    end
  end
  return writes, notes, busy
end

local function perform(writes)
  local done = 0
  for _, w in ipairs(writes) do
    rex.session.attach{ session_id = w.session_id }
    local ok, err = rex.block.call(TERMINAL, "write",
      { session_id = w.session_id, block_id = w.block_id, data = w.data })
    if ok then done = done + 1 else log(w.where .. ": couldn't type into the tab: " .. tostring(err)) end
    rex.sleep(TYPE_DELAY)
  end
  return done
end

local function count_kind(writes, kind)
  local n = 0
  for _, w in ipairs(writes) do if w.kind == kind then n = n + 1 end end
  return n
end

-- Tabs Rex has just restored are still starting their shells, and a shell's
-- startup can run commands that make the tab look busy. Try again for a while;
-- a tab is typed into at most once.
local function reopen(saved, live, dry_run)
  local written, typed = {}, {}
  local chats, programs = 0, 0
  local tries = dry_run and 1 or SETTLE_TRIES
  for try = 1, tries do
    if try > 1 then
      rex.sleep(SETTLE_WAIT)
      live = collect()
    end
    local open = open_chats(saved, live)
    for key in pairs(typed) do open[key] = true end
    local writes, notes, busy = M.plan_reopen(saved, live, open,
      { programs = args.programs, skip_blocks = written })
    for _, w in ipairs(writes) do
      log(string.format("  %s %s: %s", dry_run and "would type" or "type", w.where,
                        (w.data:gsub("\n$", w.kind == "chat" and " (run)" or ""))))
    end
    if not dry_run then
      perform(writes)
      for _, w in ipairs(writes) do
        written[w.block_id] = true
        if w.key then typed[w.key] = true end
      end
      chats = chats + count_kind(writes, "chat")
      programs = programs + count_kind(writes, "program")
    end
    if busy == 0 or try == tries then
      for _, note in ipairs(notes) do log("  skip " .. note) end
      break
    end
    log(string.format("  %d tabs are busy, maybe still starting; trying again in %d seconds",
                      busy, SETTLE_WAIT))
  end
  return chats, programs
end

---------------------------------------------------------------------------
-- Rebuilding sessions on a server that has none

local function create_layout(node, open, leaves)
  if node.split then
    return { split = { direction = node.split.direction, ratio = node.split.ratio,
                       before = create_layout(node.split.before, open, leaves),
                       after = create_layout(node.split.after, open, leaves) } }
  end
  local p = node.pane
  leaves[#leaves + 1] = p
  local options = {}
  if args.shell then options.shell = args.shell end
  if p.cwd and dir_exists(p.cwd) then options.cwd = p.cwd end
  local key = p.kind == "chat" and (p.app .. ":" .. p.id)
  if not (key and open[key]) then
    local command = command_for(p)
    if command and (p.kind == "chat" or args.programs ~= false) then options.initial_input = command end
    if key then open[key] = true end
  end
  local block = { flavor = SHELL_FLAVOR }
  if next(options) then block.options = options end
  return { block = block }
end

-- One saved session as a live one: its windows, labels, and focused panes.
-- alongside names it "<label> (restored)" instead of taking the saved name.
local function create_session(s, open, alongside)
  if M.is_default_session(s) or #list(s.windows) == 0 then return nil end
  local windows, leaves_by_window = {}, {}
  for i, w in ipairs(s.windows) do
    local leaves = {}
    local window = { layout = create_layout(w.layout, open, leaves) }
    if w.label then window.window_label = w.label end
    windows[i], leaves_by_window[i] = window, leaves
  end
  local request = { initial_windows = windows }
  if s.label then request.label = alongside and (s.label .. " (restored)") or s.label end
  local result, err = rex.call("session.create", request)
  if not result and request.label and not alongside then
    -- The name may be taken; keep the session under a new one.
    request.label = request.label .. " (restored)"
    result, err = rex.call("session.create", request)
  end
  if not result then return nil, err end
  rex.session.attach{ session_id = result.session_id }
  -- Focus each window's focused pane, then the window that was active.
  local active_block
  for i, made_window in ipairs(list(result.initial_windows)) do
    local focused = 1
    for j, p in ipairs(leaves_by_window[i] or {}) do if p.focused then focused = j end end
    local block_id = list(made_window.block_ids)[focused]
    if block_id then
      rex.session.focus_block{ session_id = result.session_id, block_id = block_id }
      if s.windows[i].active then active_block = block_id end
    end
  end
  if active_block then
    rex.session.focus_block{ session_id = result.session_id, block_id = active_block }
  end
  rex.sleep(TYPE_DELAY)
  return result
end

local function rebuild(saved, live)
  local open = open_chats(saved, live)
  local made = 0
  for _, s in ipairs(list(saved.sessions)) do
    local result, err = create_session(s, open)
    if result then
      made = made + 1
      log("  rebuilt session " .. tostring(s.label))
    elseif err then
      log("  couldn't rebuild session " .. tostring(s.label) .. ": " .. tostring(err))
    end
  end
  return made
end

-- A saved window is already in the live session when a live window has the
-- same id or the same label.
local function window_present(saved_w, live_session)
  for _, lw in ipairs(list(live_session.windows)) do
    if lw.window_id == saved_w.window_id then return true end
    if saved_w.label and lw.label == saved_w.label then return true end
  end
  return false
end

-- Add the saved session's windows the live one lacks, as new tabs.
local function merge_session(s, live_session, open)
  local added = 0
  for _, w in ipairs(list(s.windows)) do
    if not window_present(w, live_session) then
      local leaves = {}
      local request = { session_id = live_session.session_id,
                        layout = create_layout(w.layout, open, leaves),
                        window_label = w.label, focus = false }
      local result, err = rex.call("session.new_window", request)
      if not result then return added, err end
      added = added + 1
    end
  end
  return added
end

-- The first tab in a live session that isn't an idle shell, as "tab N runs X".
local function busy_tab(session)
  for wi, w in ipairs(list(session.windows)) do
    local panes = M.panes(w.layout)
    for pi, p in ipairs(panes) do
      if p.kind ~= "shell" then
        local what = p.kind == "chat" and (p.app .. " " .. tostring(p.id))
          or M.join(list(p.argv))
        local where = "tab " .. wi
        if #panes > 1 then where = where .. " pane " .. pi end
        return where .. " runs " .. (what ~= "" and what or "a program")
      end
    end
  end
end

local function count_text(n, noun)
  return n .. " " .. noun .. (n == 1 and "" or "s")
end

-- Bring saved sessions back: create the ones with no live namesake, and apply
-- on_conflict where a live session has the saved label. Tells the outcome;
-- when part of it couldn't be done the run fails with the same message.
local function restore(saved, live, sessions, on_conflict)
  local live_by_label = {}
  for _, s in ipairs(list(live.sessions)) do
    if s.label and not live_by_label[s.label] then live_by_label[s.label] = s end
  end
  local conflicts = {}
  for _, s in ipairs(sessions) do
    local lm = s.label and live_by_label[s.label]
    if lm then conflicts[#conflicts + 1] = { saved = s, live = lm } end
  end
  if on_conflict ~= nil
    and not ({ replace = true, alongside = true, merge = true })[on_conflict] then
    error("on_conflict must be replace, alongside, or merge", 0)
  end
  if #conflicts > 0 then
    if on_conflict == nil then
      local names = {}
      for _, c in ipairs(conflicts) do names[#names + 1] = '"' .. tostring(c.saved.label) .. '"' end
      error("can't restore " .. table.concat(names, ", ") .. ": a live session has that label; " ..
            "pass on_conflict=replace, on_conflict=alongside, or on_conflict=merge", 0)
    end
    if on_conflict == "replace" then
      local busy = {}
      for _, c in ipairs(conflicts) do
        local tab = busy_tab(c.live)
        if tab then busy[#busy + 1] = '"' .. tostring(c.saved.label) .. '" has ' .. tab end
      end
      if #busy > 0 then error("can't replace " .. table.concat(busy, "; "), 0) end
    end
  end
  local open = open_chats(saved, live)
  local created, replaced, merged, tabs_added = 0, 0, 0, 0
  local problems = {}
  for _, s in ipairs(sessions) do
    local lm = s.label and live_by_label[s.label]
    local label = tostring(s.label or s.session_id)
    if not lm or on_conflict == "alongside" then
      local result, err = create_session(s, open, lm ~= nil)
      if result then created = created + 1
      else problems[#problems + 1] = label .. ": " .. tostring(err) end
    elseif on_conflict == "replace" then
      -- Build the saved session aside first, so a failure leaves the live one
      -- untouched; then close the live one and hand it the saved name.
      local result, err = create_session(s, open, true)
      if not result then
        problems[#problems + 1] = label .. ": " .. tostring(err)
      else
        rex.session.attach{ session_id = lm.session_id }
        local ok, destroy_err = rex.call("session.destroy", { session_id = lm.session_id })
        if not ok then
          created = created + 1
          problems[#problems + 1] = label .. ": restored alongside, but the live session " ..
            "couldn't be closed: " .. tostring(destroy_err)
        else
          rex.session.attach{ session_id = result.session_id }
          local rok, rename_err = rex.call("session.set_label",
            { session_id = result.session_id, label = s.label })
          if rok then
            replaced = replaced + 1
          else
            created = created + 1
            problems[#problems + 1] = label .. ": the live session was replaced, but the " ..
              "new one couldn't take the name: " .. tostring(rename_err)
          end
        end
      end
    else
      rex.session.attach{ session_id = lm.session_id }
      local n, merge_err = merge_session(s, lm, open)
      if merge_err then
        problems[#problems + 1] = label .. ": " .. tostring(merge_err)
      else
        merged = merged + 1
        tabs_added = tabs_added + n
      end
    end
  end
  local parts = {}
  if created > 0 then parts[#parts + 1] = count_text(created, "session") .. " created" end
  if replaced > 0 then parts[#parts + 1] = count_text(replaced, "session") .. " replaced" end
  if merged > 0 then parts[#parts + 1] = count_text(merged, "session") .. " merged" end
  if tabs_added > 0 then parts[#parts + 1] = count_text(tabs_added, "tab") .. " added" end
  local message = "Restore from " .. tostring(saved.saved_at)
  if #parts > 0 then message = message .. ": " .. table.concat(parts, ", ")
  else message = message .. ": nothing to do" end
  if #problems > 0 then
    message = message .. "; problems: " .. table.concat(problems, "; ")
    tell(message)
    error(message, 0)
  end
  tell(message .. ".")
end

---------------------------------------------------------------------------
-- Modes

local function read_state() return read_json(STATE_FILE) or {} end

local function startup()
  ensure_dirs()
  local status = assert(rex.call("server.status"))
  local state = read_state()
  if state.instance == status.instance_id then return save() end
  -- A server rex-durable hasn't seen: record it first, so it is handled once.
  state.instance = status.instance_id
  write_json(STATE_FILE, state)
  local saved = previous_snapshot(status.instance_id)
  local cutoff = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - MAX_AGE_DAYS * 86400)
  if not saved or M.is_blank(saved) or saved.saved_at < cutoff then
    log("new Rex server; nothing to bring back")
    return save()
  end
  log("new Rex server; bringing back the save from " .. saved.saved_at)
  local live = collect()
  if M.is_blank(live) then
    local made = rebuild(saved, live)
    log(string.format("rebuilt %d sessions", made))
    if made > 0 then notify(string.format("Brought back %d sessions.", made)) end
  else
    local chats, programs = reopen(saved, live, false)
    log(string.format("reopened %d chats; typed %d other programs", chats, programs))
    if chats + programs > 0 then
      local text = string.format("Reopened %d chats", chats)
      if programs > 0 then text = text .. string.format(" and typed %d other programs", programs) end
      notify(text .. ".")
    end
  end
  state.last_restore = { at = now_iso(), from = saved.saved_at, instance = status.instance_id }
  write_json(STATE_FILE, state)
  return save()
end

local function status_mode()
  local status = rex.call("server.status") or {}
  print("rex-durable " .. M.VERSION .. " (" .. STATE_DIR .. ")")
  print("Rex server: " .. tostring(status.instance_id) .. ", started " .. tostring(status.started_at))
  local snaps = load_snapshots()
  if #snaps == 0 then print("No saves yet.") end
  for i, snap in ipairs(snaps) do
    if i > 3 then break end
    local which = snap.server.instance_id == status.instance_id and "this server" or "an earlier server"
    print(string.format("Save from %s (%s): %s", snap.saved_at, which, (M.summary(snap))))
  end
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
    local snap = read_json(path) or {}
    print(string.format("Checkpoint %s, from %s: %s", basename(path):gsub("%.json$", ""),
                        tostring(snap.saved_at), (M.summary(snap))))
  end
  local state = read_state()
  if state.last_restore then
    print(string.format("Last brought back at %s, from the save of %s", state.last_restore.at,
                        state.last_restore.from))
  end
end

local function script_path()
  if args.script then return args.script end
  local info = debug and debug.getinfo and debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then return source:sub(2) end
  error("can't tell where durable.lua is; pass script=/path/to/durable.lua", 0)
end

-- The watcher only schedules. Each save or restore runs as its own short
-- `rex do`, so reading every session never touches the watcher's own events.
local function watch()
  local rex_bin = args.rex or "rex"
  local script = script_path()
  local function child(mode)
    local argv = { rex_bin, "--autostart=false" }
    if args.server then argv[#argv + 1] = "--server"; argv[#argv + 1] = args.server end
    for _, word in ipairs({ "do", script, "mode=" .. mode }) do argv[#argv + 1] = word end
    for _, key in ipairs({ "state_dir", "programs", "notify" }) do
      if args[key] ~= nil then argv[#argv + 1] = key .. "=" .. tostring(args[key]) end
    end
    local r, err = rex.exec(argv, { timeout = 300 })
    if not r then log("couldn't run rex: " .. tostring(err)) return end
    io.write(r.stdout or "")
    if not r.ok then io.write(r.stderr or "") end
    io.flush()
  end

  local instance
  local function tick()
    local status = rex.call("server.status")
    if not status then return end
    if status.instance_id ~= instance then
      instance = status.instance_id
      child("startup")
    else
      child("save")
    end
  end

  local pending
  local function soon()
    if pending then return end
    pending = rex.after(SAVE_AFTER_CHANGE, function() pending = nil; child("save") end)
  end
  for _, event in ipairs({ "session_created", "session_destroyed", "session_view_changed",
                           "block_created", "block_closed", "terminal.child_exited",
                           "terminal.pwd_changed", "terminal.program_status_changed" }) do
    rex.on(event, soon)
  end
  log("rex-durable " .. M.VERSION .. " watching; saves in " .. STATE_DIR)
  tick()
  rex.every(SAVE_EVERY, tick)
end

local function main()
  local mode = args.mode or "watch"
  if mode == "watch" then return watch() end
  if mode == "version" then print("rex-durable " .. M.VERSION) return end
  if mode == "status" then return status_mode() end
  if mode == "startup" then startup() return end
  if mode == "save" then
    local snap = save()
    if args.verbose == true or args.palette == true then tell("Saved " .. (M.summary(snap)) .. ".") end
    return
  end
  if mode == "checkpoint" then
    ensure_dirs()
    local snap = save()
    if args.session then
      local filtered = {}
      for k, v in pairs(snap) do filtered[k] = v end
      filtered.sessions = select_sessions(snap, args.session)
      snap = filtered
    end
    local name = args.name or os.date("%Y%m%d-%H%M%S")
    write_json(checkpoint_path(name), snap)
    tell("Pinned checkpoint " .. name .. ": " .. (M.summary(snap)))
    return
  end
  if mode == "checkpoints" then
    local all = list_checkpoints()
    if args.json == true then
      print(rex.json.encode(all))
    else
      for _, c in ipairs(all) do
        local labels = {}
        for _, s in ipairs(c.sessions) do labels[#labels + 1] = s.label or s.session_id end
        print(string.format("%s (%s): %s", c.name, c.saved_at, table.concat(labels, ", ")))
      end
    end
    return
  end
  if mode == "restore" then
    local saved = args.from and load_source(args.from) or load_snapshots()[1]
    if not saved then print("No save to restore from.") return end
    local live = collect()
    local chosen = args.session and select_sessions(saved, args.session) or list(saved.sessions)
    restore(saved, live, chosen, args.on_conflict)
    return
  end
  if mode == "reopen" then
    local saved = load_source(args.from)
    local live = collect()
    if not args.from then
      -- The latest save of an earlier server, else the latest save at all.
      saved = previous_snapshot(live.server.instance_id) or saved
    end
    if not saved then print("No save to reopen from.") return end
    print("Reopening programs from the save of " .. saved.saved_at)
    local chats, programs = reopen(saved, live, args.dry_run == true)
    if args.dry_run ~= true then
      tell(string.format("Reopened %d chats; typed %d other programs.", chats, programs))
    end
    return
  end
  if mode == "rebuild" then
    local live = collect()
    local saved = args.from and load_source(args.from) or previous_snapshot(live.server.instance_id)
    if not saved then print("No save to rebuild from.") return end
    if not M.is_blank(live) and args.yes ~= true then
      print("This Rex server already has sessions. Use mode=reopen to put programs back in " ..
            "them, or add yes=true to add the saved sessions next to them.")
      return
    end
    print(string.format("Rebuilt %d sessions.", rebuild(saved, live)))
    return
  end
  error("unknown mode " .. tostring(mode) ..
        "; use watch, status, save, reopen, checkpoint, checkpoints, restore, rebuild, or version", 0)
end

-- For the tests: the helpers that read processes and files.
M._processes, M._open_files, M._held_files = processes, open_files, held_files
M._mtimes, M._argv_of = mtimes, argv_of

if rawget(_G, "REX_DURABLE_LIB") then return M end
main()

--[[
rex-durable: save and restore Rex arrangements, tab names, and commands across
server restarts and reboots.

Rex restores sessions, tabs, and splits when its server starts again, leaving
each pane at an idle shell. rex-durable saves your sessions quietly in the
background (and as named arrangements) and restores tab names and commands on
demand without auto-running anything:

  * fx, agy, Claude Code, Codex, Devin, and Droid chats are typed with their
    conversation resume command so you can press Enter when ready.
  * Any other program is typed at the prompt the same way.
  * Plain shells are left alone, with their saved tab and pane names restored.

Run its background saver with install.sh, or run modes by hand:

  rex do durable.lua --all                        watch and save in background
  rex do durable.lua mode=status                  what is saved
  rex do durable.lua mode=save                    save now
  rex do durable.lua mode=reopen [dry_run=true]   type saved commands into tabs
  rex do durable.lua mode=checkpoint [name=NAME] [session=SESSION]
                                                 pin a copy of the latest save
  rex do durable.lua mode=checkpoints [json=true] [snapshots=true]
                                                 list saved arrangements
  rex do durable.lua mode=restore [from=NAME] [session=SESSION]
                    [on_conflict=fill|replace|alongside|merge]
                                                 restore a saved arrangement
  rex do durable.lua mode=rebuild [from=NAME]     rebuild saved sessions
  rex do durable.lua mode=version

https://github.com/kumamaki/rex-durable (MIT License)
]]

local M = {}
M.VERSION = "0.2.0"

local TERMINAL = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local SAVE_EVERY = 300          -- seconds between background saves while watching
local SAVE_AFTER_CHANGE = 30    -- seconds to debounce after layout/process changes
local KEEP_PER_SERVER = 10      -- distinct snapshots kept per server instance
local KEEP_SERVERS = 5          -- server instances kept
local PALETTE_PREV_SNAPSHOTS = 5
local PALETTE_CURR_SNAPSHOTS = 3
local SCROLLBACK_LINES = 150    -- tail lines saved per pane
local SCROLLBACK_MAX_BYTES = 32768
local SCROLLBACK_READ_BYTES = 98304
local FRESH_PANE_MAX_LINES = 10
local RESTORE_BANNER = "─── restored from "
local TYPE_DELAY = 0.4          -- seconds between typed commands
local SETTLE_TRIES = 10         -- tries while restored tabs finish starting their shells
local SETTLE_WAIT = 3           -- seconds between those tries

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
local SCROLLBACK_DIR = STATE_DIR .. "/scrollback"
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

-- Subcommands that run a utility or server rather than an interactive chat.
local DROID_COMMANDS = {
  analytics = true, computer = true, daemon = true, doctor = true, exec = true,
  find = true, help = true, loop = true, mcp = true, plugin = true,
  search = true, update = true,
}

local AGY_COMMANDS = {
  acp = true, agent = true, agents = true, changelog = true,
  conversations = true, help = true, install = true, login = true,
  logout = true, mcp = true, ["mic-serve"] = true, models = true,
  plugin = true, plugins = true,
}

local CLAUDE_COMMANDS = {
  agents = true, attach = true, auth = true, doctor = true, install = true,
  mcp = true, plugin = true, plugins = true, ultrareview = true, update = true,
}

-- One-shot print flags (-p, --print, --prompt) have no interactive chat to resume.
local function has_print_flag(argv)
  for i = 2, #list(argv) do
    local a = argv[i]
    if a == "--" then return false end
    if a == "-p" or a == "--print" or a == "--prompt"
      or a:match("^%-%-print=") or a:match("^%-%-prompt=") then
      return true
    end
  end
  return false
end

-- Extract the latest root conversation UUID from an open agy CLI log.
-- Subagents open brain/<uuid> folders too, whereas "Streaming conversation"
-- only logs the root interactive conversation (including mid-session switches).
local function agy_conversation_from_log(path)
  local text = read_file(path)
  if not text then return nil end
  local last
  for id in text:gmatch("Streaming conversation (" .. UUID .. ")") do last = id end
  if last then return last end
  for id in text:gmatch("Created conversation (" .. UUID .. ")") do last = id end
  return last
end

-- The chat programs rex-durable knows, in the order a pane's processes are
-- tried. Each entry recognizes its program, finds the conversation it is on,
-- and builds the arguments that resume it. values and switches are the options
-- kept on reopen; anything else on the original command line, such as an
-- internal relaunch flag, is dropped. session_file_held marks the agents that
-- keep the session's file open, so a held file means the chat is running.
M.AGENTS = {
  {
    app = "agy",
    matches = function(name, argv)
      argv = list(argv)
      if not is_app("agy", name, argv) then return false end
      if AGY_COMMANDS[argv[2]] or has_print_flag(argv) then return false end
      return true
    end,
    -- agy holds ~/.gemini/antigravity-cli/log/cli-<time>.log open for the
    -- lifetime of the process, and opens ~/.gemini/antigravity-cli/brain/<id>.
    session_from_files = function(files, home)
      local base = (home or HOME) .. "/.gemini/antigravity-cli/"
      for _, f in ipairs(list(files)) do
        local log_rel = under(f, base .. "log/")
        if log_rel and log_rel:match("^cli%-.*%.log$") then
          local id = agy_conversation_from_log(f)
          if id then return id, f end
        end
      end
      for _, f in ipairs(list(files)) do
        local brain_rel = under(f, base .. "brain/")
        if brain_rel then
          local id = brain_rel:match("^(" .. UUID .. ")$")
            or brain_rel:match("^(" .. UUID .. ")/")
          if id then return id, base .. "brain/" .. id end
        end
      end
    end,
    -- `agy --conversation <id>`, `agy --resume <id>`, or `agy -r <id>`.
    session_from_argv = function(argv)
      argv = list(argv)
      for i = 1, #argv - 1 do
        local a, b = argv[i], argv[i + 1]
        if (a == "--conversation" or a == "--resume" or a == "-r")
          and b:match("^" .. UUID .. "$") then return b end
      end
      for _, a in ipairs(argv) do
        local id = a:match("^%-%-conversation=(" .. UUID .. ")$")
          or a:match("^%-%-resume=(" .. UUID .. ")$")
        if id then return id end
      end
    end,
    values = { ["--add-dir"] = true, ["--agent"] = true, ["--effort"] = true,
               ["--mode"] = true, ["--model"] = true, ["--project"] = true,
               ["--settings"] = true },
    switches = { ["--dangerously-skip-permissions"] = true,
                 ["--remote-agent"] = true, ["--remote-control"] = true,
                 ["--sandbox"] = true },
    session_file_held = true,
    resume = function(id, kept)
      local out = {}
      for _, word in ipairs(kept) do out[#out + 1] = word end
      out[#out + 1] = "--resume"
      out[#out + 1] = id
      return out
    end,
  },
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
    matches = function(name, argv)
      argv = list(argv)
      if not is_app("claude", name, argv) then return false end
      if CLAUDE_COMMANDS[argv[2]] or has_print_flag(argv) then return false end
      return true
    end,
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
    switches = { ["--dangerously-skip-permissions"] = true,
                 ["--allow-dangerously-skip-permissions"] = true },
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

local function session_from_resume_records(agent, records)
  if not agent.session_from_argv then return nil end
  for _, rec in ipairs(list(records)) do
    if basename(rec.program) == agent.app and type(rec.command) == "table" then
      local id = agent.session_from_argv(rec.command)
      if id then return id end
    end
  end
end

local function chat_in(p, info, resume_records)
  local argv = argv_of(p.pid, info.ps[p.pid])
  local name = p.name or argv[1]
  for _, agent in ipairs(M.AGENTS) do
    if agent.matches(name, argv) then
      local id, file, store
      if agent.session_from_files then
        id, file, store = agent.session_from_files(files_of(p, info), HOME)
      end
      if not id and agent.session_from_argv then id = agent.session_from_argv(argv) end
      if not id then id = session_from_resume_records(agent, resume_records) end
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
    local chat = chat_in(p, info, proc.resume_records)
    if chat then
      chat.cwd = p.cwd or outer.cwd or home
      return chat
    end
  end
  if #inner == 0 then return { kind = "shell", cwd = outer.cwd or home } end
  local top = inner[#inner]
  local argv = unwrap_launcher(argv_of(top.pid, info.ps[top.pid]))
  -- Skip one-shot non-interactive agent runs (`claude -p ...`, `agy -p ...`)
  -- so long inline prompts are never dumped back onto a restored shell prompt.
  if (is_app("claude", top.name, argv) or is_app("agy", top.name, argv))
    and has_print_flag(argv) then
    return { kind = "shell", cwd = top.cwd or outer.cwd or home }
  end
  return { kind = "program", cwd = top.cwd or outer.cwd or home, argv = argv }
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

function M.custom_window_label(label, window_id)
  if not label or label == "" then return nil end
  local short = label:match("^Window (%x%x%x%x%x%x%x%x)$")
  if short and tostring(window_id or ""):sub(-8) == short then return nil end
  return label
end

function M.custom_block_label(label, block_id)
  if not label or label == "" or label == "shell" then return nil end
  local short = label:match("^Block (%x%x%x%x%x%x%x%x)$")
  if short and tostring(block_id or ""):sub(-8) == short then return nil end
  return label
end

local function convert(node, procs, block_labels, scrollbacks, info, pending, keep_pid)
  if type(node) ~= "table" then return nil end
  if node.split then
    local before = convert(node.split.before, procs, block_labels, scrollbacks, info, pending, keep_pid)
    local after = convert(node.split.after, procs, block_labels, scrollbacks, info, pending, keep_pid)
    if not before or not after then return before or after end
    return { split = { direction = node.split.direction, ratio = node.split.ratio or 0.5,
                       before = before, after = after } }
  end
  local proc = node.block_id and procs[node.block_id]
  if not proc then return nil end
  local pane = M.describe(proc, info)
  pane.block_id = node.block_id
  pane.label = block_labels and block_labels[node.block_id] or nil
  pane.focused = node.focused and true or false
  if scrollbacks and scrollbacks[node.block_id] then
    pane._scrollback_vt = scrollbacks[node.block_id]
  end
  if keep_pid and proc.foreground and proc.foreground.pid then
    pane._pid = proc.foreground.pid
  end
  if pane.kind == "chat" and not pane.id then pending[#pending + 1] = pane end
  return { pane = pane }
end

---------------------------------------------------------------------------
-- Scrollback: capture styled tail of primary-screen panes, stored by hash

-- Two independent 32-bit polynomial hashes with exact IEEE-754 double math
-- (< 2^53) plus byte length; fast in Lua 5.1 with no external process forks.
function M.hash_bytes(text)
  local h1, h2 = 2166136261, 1469598103
  for i = 1, #text do
    local b = text:byte(i)
    h1 = (h1 * 65521 + b) % 4294967291
    h2 = (h2 * 65519 + b + i) % 4294967279
  end
  return string.format("%08x%08x-%x", h1, h2, #text)
end

local function plain_text(line)
  return (line:gsub("\27%[[0-9:;]*m", ""))
end

-- Sanitize VT output so only SGR color/style escapes survive, trim trailing
-- blank lines, and keep the tail within max_lines and max_bytes.
function M.prepare_scrollback(vt, max_lines, max_bytes)
  if type(vt) ~= "string" or vt == "" then return nil end
  max_lines = max_lines or SCROLLBACK_LINES
  max_bytes = max_bytes or SCROLLBACK_MAX_BYTES
  vt = vt:gsub("\r\n", "\n"):gsub("\r", "")
  -- Strip OSC (BEL or ST terminated) and DCS/APC/PM/SOS string sequences.
  vt = vt:gsub("\27%][^\7\27]*\7", "")
  vt = vt:gsub("\27%][^\27]*\27\\", "")
  vt = vt:gsub("\27[PX^_][^\27]*\27\\", "")
  -- Keep only SGR CSI sequences (ending in 'm' with numeric/colon/semicolon params).
  vt = vt:gsub("\27%[([0-9:;<=>%?]*[ -/]*[@-~])", function(body)
    if body:match("^[0-9:;]*m$") then return "\27[" .. body end
    return ""
  end)
  -- Strip any remaining non-CSI ESC sequences and unsafe C0 control bytes.
  vt = vt:gsub("\27[%(%)%*%+].", "")
  vt = vt:gsub("\27[^%[]", "")
  vt = vt:gsub("\27$", "")
  vt = vt:gsub("[%z\1-\8\11\12\14-\26\28-\31]", "")

  local raw_lines = {}
  local pos = 1
  while true do
    local nl = vt:find("\n", pos, true)
    if not nl then
      raw_lines[#raw_lines + 1] = vt:sub(pos)
      break
    end
    raw_lines[#raw_lines + 1] = vt:sub(pos, nl - 1)
    pos = nl + 1
  end
  for i = 1, #raw_lines do
    local line = raw_lines[i]:gsub("[ \t]+$", "")
    line = line:gsub("[ \t]+(\27%[0?m)$", "%1")
    raw_lines[i] = line
  end
  while #raw_lines > 0 and plain_text(raw_lines[#raw_lines]):match("^%s*$") do
    raw_lines[#raw_lines] = nil
  end
  if #raw_lines == 0 then return nil end
  local first_nonblank = 1
  while first_nonblank <= #raw_lines and plain_text(raw_lines[first_nonblank]):match("^%s*$") do
    first_nonblank = first_nonblank + 1
  end
  local min_start = math.max(first_nonblank, #raw_lines - max_lines + 1)
  local suffix = raw_lines[#raw_lines]:sub(-4) == "\27[0m" and "" or "\27[0m"
  local budget = max_bytes - #suffix
  local used = 0
  local start = #raw_lines + 1
  for i = #raw_lines, min_start, -1 do
    local extra = #raw_lines[i] + (i < #raw_lines and 2 or 0)
    if used + extra > budget then break end
    used = used + extra
    start = i
  end
  if start > #raw_lines then
    -- Even the single last line exceeded max_bytes; keep its plain-text tail on a UTF-8 boundary.
    local tail = plain_text(raw_lines[#raw_lines])
    if #tail > budget then
      tail = tail:sub(#tail - budget + 1)
      local cut = 1
      while cut <= #tail do
        local b = tail:byte(cut)
        if b < 128 or b >= 192 then break end
        cut = cut + 1
      end
      tail = tail:sub(cut)
    end
    return tail .. suffix
  end
  return table.concat(raw_lines, "\r\n", start, #raw_lines) .. suffix
end

local function capture_pane_scrollback(session_id, block_id)
  local target = { session_id = session_id, block_id = block_id }
  local modes = rex.block.call(TERMINAL, "modes", target)
  if modes and modes.screen == "alternate" then return nil end
  local res = rex.block.call(TERMINAL, "format", {
    session_id = session_id, block_id = block_id,
    format = "vt", trim = true, max_bytes = SCROLLBACK_READ_BYTES,
  })
  if not res or type(res.content) ~= "string" or res.content == "" then return nil end
  local content = res.content
  if res.id and res.total and res.total > SCROLLBACK_READ_BYTES then
    local offset = res.total - SCROLLBACK_READ_BYTES
    local tail = rex.block.call(TERMINAL, "blob_read", {
      session_id = session_id, block_id = block_id,
      id = res.id, offset = offset, max_bytes = SCROLLBACK_READ_BYTES,
    })
    if tail and type(tail.content) == "string" and tail.content ~= "" then
      content = tail.content:match("^[^\n]*\n(.*)$") or tail.content
    end
  end
  return M.prepare_scrollback(content, SCROLLBACK_LINES, SCROLLBACK_MAX_BYTES)
end

local function scrollback_path(hash)
  if type(hash) ~= "string" or hash == "" or not hash:match("^[%w_%-]+$") then return nil end
  return SCROLLBACK_DIR .. "/" .. hash .. ".vt"
end

local function persist_scrollback(snap)
  for _, s in ipairs(list(snap.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do
        if p._scrollback_vt then
          local hash = M.hash_bytes(p._scrollback_vt)
          local path = scrollback_path(hash)
          if path and not file_exists(path) then write_file(path, p._scrollback_vt) end
          p.scrollback = hash
          p._scrollback_vt = nil
        end
      end
    end
  end
end

local function read_scrollback(hash)
  local path = scrollback_path(hash)
  if not path then return nil end
  return read_file(path)
end

local function collect(opts)
  opts = opts or {}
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
    local entry = { id = s.session_id, label = s.label, view = view,
                    procs = {}, block_labels = {}, scrollbacks = {} }
    if not view then log("couldn't read session " .. tostring(s.label) .. ": " .. tostring(err)) end
    for _, w in ipairs(list(view and view.windows)) do
      for _, layer in ipairs(list(w.layers)) do
        for _, b in ipairs(list(layer.blocks)) do
          if b.creator_name == TERMINAL then
            local target = { session_id = s.session_id, block_id = b.block_id }
            local proc = rex.block.call(TERMINAL, "process", target) or {}
            local resume = rex.block.call(TERMINAL, "program_resume_records", target)
            proc.resume_records = resume and resume.records or nil
            entry.procs[b.block_id] = proc
            entry.block_labels[b.block_id] = M.custom_block_label(b.label, b.block_id)
            if opts.scrollback then
              entry.scrollbacks[b.block_id] = capture_pane_scrollback(s.session_id, b.block_id)
            end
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
        local layout = tiled and convert(tiled.layout, entry.procs, entry.block_labels,
          entry.scrollbacks, info, pending, opts.keep_pid)
        if layout then
          local label = M.custom_window_label(w.label, w.window_id)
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

local function ensure_dirs()
  run({ "mkdir", "-p", SNAP_DIR, CHECKPOINT_DIR, SCROLLBACK_DIR })
  run({ "chmod", "700", SCROLLBACK_DIR })
end

local function compact_stamp(iso)
  return tostring(iso or now_iso()):gsub("[^%w]", "")
end

local function snapshot_stem(instance, saved_at)
  local safe = tostring(instance or "server"):gsub("[^%w%._%-]", "-")
  if saved_at then return safe .. "--" .. compact_stamp(saved_at) end
  return safe
end

local function snapshot_path(stem) return SNAP_DIR .. "/" .. stem .. ".json" end

local function unique_snapshot_path(instance, saved_at, avoid_path)
  local base = snapshot_stem(instance, saved_at)
  local path = snapshot_path(base)
  local n = 1
  while path == avoid_path or file_exists(path) do
    path = snapshot_path(base .. "-" .. n)
    n = n + 1
  end
  return path
end

local function layout_fingerprint(node)
  if type(node) ~= "table" then return "" end
  if node.split then
    return "S:" .. tostring(node.split.direction or "") .. ":"
      .. string.format("%.4f", tonumber(node.split.ratio) or 0.5) .. "("
      .. layout_fingerprint(node.split.before) .. "|"
      .. layout_fingerprint(node.split.after) .. ")"
  end
  local p = node.pane or {}
  return table.concat({
    tostring(p.block_id or ""),
    tostring(p.label or ""),
    tostring(p.kind or ""),
    tostring(p.app or ""),
    tostring(p.id or ""),
    tostring(p.store or ""),
    M.join(list(p.argv)),
    tostring(p.cwd or ""),
    p.focused and "1" or "0",
  }, "\31")
end

-- Structural fingerprint of sessions, tabs, labels, and running commands.
-- Excludes saved_at and scrollback so unchanged layouts refresh in place
-- while closing/starting a chat or program creates a new history entry.
function M.snapshot_fingerprint(snap)
  local sessions = {}
  for _, s in ipairs(list(snap and snap.sessions)) do
    local windows = {}
    for _, w in ipairs(list(s.windows)) do
      windows[#windows + 1] = table.concat({
        tostring(w.window_id or ""),
        tostring(w.label or ""),
        w.active and "1" or "0",
        layout_fingerprint(w.layout),
      }, "\30")
    end
    sessions[#sessions + 1] = table.concat({
      tostring(s.session_id or ""),
      tostring(s.label or ""),
      table.concat(windows, "\29"),
    }, "\28")
  end
  return M.hash_bytes(table.concat(sessions, "\27"))
end

-- Keep up to keep_per_server newest distinct snapshots per server instance,
-- across the keep_servers most recently saved servers.
function M.select_pruned_snapshots(snapshots, keep_per_server, keep_servers)
  keep_per_server = keep_per_server or KEEP_PER_SERVER
  keep_servers = keep_servers or KEEP_SERVERS
  local keep, drop, per_server = {}, {}, {}
  local server_count = 0
  for _, snap in ipairs(snapshots) do
    local id = tostring((snap.server and snap.server.instance_id) or "")
    local count = per_server[id]
    if count == nil then
      if server_count < keep_servers then
        server_count = server_count + 1
        per_server[id] = 1
        keep[#keep + 1] = snap
      else
        drop[#drop + 1] = snap
      end
    elseif count < keep_per_server then
      per_server[id] = count + 1
      keep[#keep + 1] = snap
    else
      drop[#drop + 1] = snap
    end
  end
  return keep, drop
end

local function load_snapshots()
  local out = {}
  for _, path in ipairs(list_dir(SNAP_DIR, ".json")) do
    local snap = read_json(path)
    if type(snap) == "table" and type(snap.server) == "table" and snap.saved_at then
      snap.path = path
      snap.id = basename(path):gsub("%.json$", "")
      out[#out + 1] = snap
    end
  end
  table.sort(out, function(a, b)
    if a.saved_at ~= b.saved_at then return a.saved_at > b.saved_at end
    return (a.path or "") > (b.path or "")
  end)
  return out
end

local function gc_scrollback()
  local referenced = {}
  local function mark(snap)
    for _, s in ipairs(list(snap and snap.sessions)) do
      for _, w in ipairs(list(s.windows)) do
        for _, p in ipairs(M.panes(w.layout)) do
          if p.scrollback then referenced[p.scrollback] = true end
        end
      end
    end
  end
  for _, snap in ipairs(load_snapshots()) do mark(snap) end
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do mark(read_json(path)) end
  for _, path in ipairs(list_dir(SCROLLBACK_DIR, ".vt")) do
    local hash = basename(path):gsub("%.vt$", "")
    if not referenced[hash] then os.remove(path) end
  end
end

local function save()
  ensure_dirs()
  local snap = collect({ scrollback = args.scrollback ~= false })
  persist_scrollback(snap)
  local instance = snap.server.instance_id
  local latest_same
  for _, existing in ipairs(load_snapshots()) do
    if existing.server.instance_id == instance then latest_same = existing break end
  end
  local target_path
  if latest_same and M.snapshot_fingerprint(latest_same) == M.snapshot_fingerprint(snap) then
    target_path = latest_same.path
  else
    target_path = unique_snapshot_path(instance, snap.saved_at, latest_same and latest_same.path)
  end
  write_json(target_path, snap)
  local _, drop = M.select_pruned_snapshots(load_snapshots(), KEEP_PER_SERVER, KEEP_SERVERS)
  for _, old in ipairs(drop) do os.remove(old.path) end
  gc_scrollback()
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

local SNAPSHOT_PREFIX = "@snapshot:"

local function load_source(name)
  if name then
    if name:sub(1, #SNAPSHOT_PREFIX) == SNAPSHOT_PREFIX then
      local stem = name:sub(#SNAPSHOT_PREFIX + 1)
      if stem == "" or stem:find("/", 1, true) or stem:find("..", 1, true) then
        error("invalid snapshot id " .. tostring(stem), 0)
      end
      local snap = read_json(snapshot_path(stem))
      if not snap then error("no snapshot " .. stem .. " in " .. SNAP_DIR, 0) end
      return snap
    end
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

local function summarize_sessions(snap)
  local sessions = {}
  for _, s in ipairs(list(snap.sessions)) do
    if not M.is_default_session(s) then
      sessions[#sessions + 1] = { label = s.label, session_id = s.session_id }
    end
  end
  return sessions
end

-- Convert a UTC ISO timestamp (YYYY-MM-DDTHH:MM:SSZ) to local "YYYY-MM-DD HH:MM".
function M.format_local_time(iso)
  if type(iso) ~= "string" then return tostring(iso or "") end
  local y, mo, d, h, mi, s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
  if not y then return iso end
  local now = os.time()
  local utc_t = os.date("!*t", now)
  local local_t = os.date("*t", now)
  local utc_as_local = os.time({
    year = utc_t.year, month = utc_t.month, day = utc_t.day,
    hour = utc_t.hour, min = utc_t.min, sec = utc_t.sec,
    isdst = local_t.isdst,
  })
  local tz_offset = os.difftime(now, utc_as_local)
  local target = os.time({
    year = tonumber(y), month = tonumber(mo), day = tonumber(d),
    hour = tonumber(h), min = tonumber(mi), sec = tonumber(s),
    isdst = local_t.isdst,
  })
  return os.date("%Y-%m-%d %H:%M", target + tz_offset)
end

-- Pinned checkpoints (newest first), optionally paired with recent distinct
-- background snapshots so Restore Arrangement can recover pre-close chats too.
local function list_checkpoints(include_snapshots, current_instance)
  local pinned = {}
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
    local snap = read_json(path)
    if type(snap) == "table" and snap.saved_at then
      local name = basename(path):gsub("%.json$", "")
      pinned[#pinned + 1] = {
        id = name, name = name, kind = "checkpoint",
        saved_at = snap.saved_at, saved_local = M.format_local_time(snap.saved_at),
        summary = (M.summary(snap)), sessions = summarize_sessions(snap),
      }
    end
  end
  table.sort(pinned, function(a, b) return a.saved_at > b.saved_at end)
  if not include_snapshots then return pinned end

  local out, current_snaps = {}, {}
  local prev_instance
  for _, snap in ipairs(load_snapshots()) do
    local sessions = summarize_sessions(snap)
    if #sessions > 0 then
      local instance = tostring(snap.server.instance_id or "")
      local is_current = current_instance ~= nil and instance == current_instance
      local entry = {
        id = SNAPSHOT_PREFIX .. (snap.id or instance),
        name = is_current and "Auto-save (current server)" or "Auto-save (previous server)",
        kind = "snapshot",
        previous = not is_current,
        saved_at = snap.saved_at,
        saved_local = M.format_local_time(snap.saved_at),
        summary = (M.summary(snap)),
        sessions = sessions,
      }
      if is_current then
        if #current_snaps < PALETTE_CURR_SNAPSHOTS then
          current_snaps[#current_snaps + 1] = entry
        end
      else
        if not prev_instance then prev_instance = instance end
        if instance == prev_instance and #out < PALETTE_PREV_SNAPSHOTS then
          out[#out + 1] = entry
        end
      end
    end
  end
  for _, c in ipairs(pinned) do out[#out + 1] = c end
  for _, c in ipairs(current_snaps) do out[#out + 1] = c end
  return out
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

-- Commands are always typed without a trailing newline so nothing executes
-- until the user presses Enter.
local function command_for(pane)
  if pane.kind == "chat" then return M.join(M.resume_argv(pane)) end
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

-- Rex keeps session, window, and block IDs when it restores its own sessions,
-- so saved tabs and panes match by ID first, then by label or position.
function M.plan_reopen(saved, live, open, opts)
  opts = opts or {}
  local writes, notes, relabels, matched_windows, scrollbacks, busy = {}, {}, {}, {}, {}, 0
  local skip = opts.skip_blocks or {}
  local skip_scrollback = opts.skip_scrollback or {}
  local by_id, by_label, by_block, taken_labels = {}, {}, {}, {}
  for _, s in ipairs(list(live.sessions)) do
    by_id[s.session_id] = s
    if s.label then taken_labels[s.label] = s.session_id end
    by_label[s.label or ""] = by_label[s.label or ""] or {}
    table.insert(by_label[s.label or ""], s)
    for _, lw in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(lw.layout)) do
        if p.block_id then
          by_block[p.block_id] = { pane = p, window = lw, session = s }
        end
      end
    end
  end
  local used, claimed, claimed_scrollback = {}, {}, {}
  for _, s in ipairs(list(saved.sessions)) do
    local target = by_id[s.session_id]
    if not target then
      for _, candidate in ipairs(by_label[s.label or ""] or {}) do
        if not used[candidate.session_id] then target = candidate break end
      end
    end
    if target then
      used[target.session_id] = true
      if opts.restore_labels ~= false and s.label and target.label ~= s.label
        and (not taken_labels[s.label] or taken_labels[s.label] == target.session_id) then
        relabels[#relabels + 1] = { kind = "session", session_id = target.session_id, label = s.label }
      end
    end

    local live_windows = target and list(target.windows) or {}
    local win_by_id, used_win = {}, {}
    for _, lw in ipairs(live_windows) do
      if lw.window_id then win_by_id[lw.window_id] = lw end
    end

    for wi, w in ipairs(list(s.windows)) do
      local want = M.panes(w.layout)
      local tw = w.window_id and win_by_id[w.window_id]
      if not tw and target then
        for _, p in ipairs(want) do
          local hit = p.block_id and by_block[p.block_id]
          if hit and hit.session.session_id == target.session_id and not used_win[hit.window] then
            tw = hit.window
            break
          end
        end
      end
      if not tw and w.label then
        for _, lw in ipairs(live_windows) do
          if not used_win[lw] and lw.label == w.label then tw = lw break end
        end
      end
      if not tw and #live_windows == #list(s.windows) and not used_win[live_windows[wi]] then
        tw = live_windows[wi]
      end
      if tw then
        used_win[tw] = true
        matched_windows[w] = true
        if opts.restore_labels ~= false and tw.window_id and w.label and tw.label ~= w.label then
          relabels[#relabels + 1] = { kind = "window", session_id = target.session_id,
                                      window_id = tw.window_id, label = w.label }
        end
      end

      local have_list
      if tw then
        have_list = M.panes(tw.layout)
        if #have_list ~= #want then have_list = nil end
      end
      for pi, p in ipairs(want) do
        local where = string.format("%s tab %d", s.label or "session", wi)
        if #want > 1 then where = where .. string.format(" pane %d", pi) end
        local hit = p.block_id and by_block[p.block_id]
        local have, session_id = hit and hit.pane, hit and hit.session.session_id
        if not have and have_list then have, session_id = have_list[pi], target.session_id end
        if opts.restore_labels ~= false and have and have.block_id and p.label and have.label ~= p.label then
          relabels[#relabels + 1] = { kind = "block", session_id = session_id,
                                      block_id = have.block_id, label = p.label }
        end
        if opts.scrollback ~= false and have and have.block_id and have.kind == "shell"
          and p.scrollback and not skip_scrollback[have.block_id]
          and not claimed_scrollback[have.block_id] then
          claimed_scrollback[have.block_id] = true
          scrollbacks[#scrollbacks + 1] = {
            session_id = session_id, block_id = have.block_id,
            pid = have._pid, hash = p.scrollback, where = where,
          }
        end
        local command = command_for(p)
        if command and (p.kind == "chat" or opts.programs ~= false) then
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
  return writes, notes, busy, relabels, matched_windows, scrollbacks
end

function M.parse_ttys(text)
  local out = {}
  for _, line in ipairs(lines(text)) do
    local pid, tty = line:match("^%s*(%d+)%s+(%S+)%s*$")
    if pid and tty ~= "?" and tty ~= "??" then
      out[tonumber(pid)] = tty:sub(1, 5) == "/dev/" and tty or ("/dev/" .. tty)
    end
  end
  return out
end

local function tty_map(pids)
  if #pids == 0 then return {} end
  return M.parse_ttys(stdout_of({ "ps", "-o", "pid=,tty=", "-p", table.concat(pids, ",") }))
end

local function is_fresh_pane(session_id, block_id)
  local target = { session_id = session_id, block_id = block_id }
  local modes = rex.block.call(TERMINAL, "modes", target)
  if modes and modes.screen == "alternate" then return false end
  local res = rex.block.call(TERMINAL, "format", {
    session_id = session_id, block_id = block_id,
    format = "text", trim = true, max_bytes = 8192,
  })
  if not res or res.id then return false end
  local content = res.content or ""
  if content:find(RESTORE_BANNER, 1, true) then return false end
  local non_empty = 0
  for _, line in ipairs(lines(content)) do
    if not line:match("^%s*$") then non_empty = non_empty + 1 end
  end
  return non_empty <= FRESH_PANE_MAX_LINES
end

-- Write saved VT scrollback directly to each pane's PTY output (display only,
-- never shell stdin), followed by a dim divider and a clean prompt redraw.
local function write_scrollback_to_tty(dev, vt, saved_at)
  local f, err = io.open(dev, "wb")
  if not f then return false, err end
  local stamp_label = M.format_local_time(saved_at)
  local payload = "\27[0m\27[2J\27[H" .. vt
    .. "\r\n\27[0m\27[2m" .. RESTORE_BANNER .. stamp_label .. " ───\27[0m\r\n"
  local ok, werr = f:write(payload)
  f:flush()
  f:close()
  if not ok then return false, werr end
  return true
end

local function perform_scrollback(items, saved_at)
  local pids = {}
  for _, item in ipairs(list(items)) do
    if item.pid then pids[#pids + 1] = item.pid end
  end
  local ttys = tty_map(pids)
  local done, replayed = 0, {}
  for _, item in ipairs(list(items)) do
    local vt = read_scrollback(item.hash)
    local dev = item.pid and ttys[item.pid]
    if vt and dev then
      rex.session.attach{ session_id = item.session_id }
      if is_fresh_pane(item.session_id, item.block_id) then
        local ok, err = write_scrollback_to_tty(dev, vt, saved_at)
        if ok then
          -- Empty Enter redraws the live shell prompt cleanly below the divider
          -- without executing anything or touching shell history.
          rex.block.call(TERMINAL, "write",
            { session_id = item.session_id, block_id = item.block_id, data = "\r" })
          done = done + 1
          replayed[item.block_id] = true
        else
          log(item.where .. ": couldn't replay scrollback to " .. dev .. ": " .. tostring(err))
        end
      end
    end
  end
  return done, replayed
end

local function perform_relabels(relabels)
  local done = 0
  for _, r in ipairs(list(relabels)) do
    rex.session.attach{ session_id = r.session_id }
    local ok, err
    if r.kind == "session" then
      ok, err = rex.call("session.set_label", { session_id = r.session_id, label = r.label })
    elseif r.kind == "window" then
      ok, err = rex.call("session.set_window_label",
        { session_id = r.session_id, window_id = r.window_id, label = r.label })
    elseif r.kind == "block" then
      ok, err = rex.call("session.set_block_label",
        { session_id = r.session_id, block_id = r.block_id, label = r.label })
    end
    if ok then done = done + 1 else log("couldn't set " .. r.kind .. " label: " .. tostring(err)) end
  end
  return done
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
local function reopen(saved, live, dry_run, shared_open)
  local written, typed, seen_scrollback = {}, {}, {}
  local chats, programs, relabeled, replayed_count = 0, 0, 0, 0
  local first_matched = {}
  local tries = dry_run and 1 or SETTLE_TRIES
  for try = 1, tries do
    if try > 1 then
      rex.sleep(SETTLE_WAIT)
      live = collect({ keep_pid = true })
    end
    local open = shared_open or open_chats(saved, live)
    for key in pairs(typed) do open[key] = true end
    local writes, notes, busy, relabels, matched_windows, scrollbacks = M.plan_reopen(saved, live, open, {
      programs = args.programs, scrollback = args.scrollback,
      skip_blocks = written, skip_scrollback = seen_scrollback, restore_labels = try == 1,
    })
    if try == 1 then
      first_matched = matched_windows
      for _, r in ipairs(relabels) do
        log(string.format("  %s %s %s", dry_run and "would label" or "label", r.kind, r.label))
      end
      if not dry_run then relabeled = perform_relabels(relabels) end
    end
    for _, sb in ipairs(scrollbacks) do
      log(string.format("  %s %s", dry_run and "would replay screen" or "replay screen", sb.where))
    end
    local replayed_blocks = {}
    if not dry_run and #scrollbacks > 0 then
      local n
      n, replayed_blocks = perform_scrollback(scrollbacks, saved.saved_at)
      replayed_count = replayed_count + n
      for _, sb in ipairs(scrollbacks) do seen_scrollback[sb.block_id] = true end
      local wait_for_prompt = false
      for _, w in ipairs(writes) do
        if replayed_blocks[w.block_id] then wait_for_prompt = true break end
      end
      if wait_for_prompt then rex.sleep(0.2) end
    end
    for _, w in ipairs(writes) do
      log(string.format("  %s %s: %s", dry_run and "would type" or "type", w.where, w.data))
    end
    if not dry_run then
      perform(writes)
      for _, w in ipairs(writes) do
        written[w.block_id] = true
        if w.key then
          typed[w.key] = true
          if shared_open then shared_open[w.key] = true end
        end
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
  return chats, programs, relabeled, first_matched, replayed_count
end

---------------------------------------------------------------------------
-- Rebuilding sessions on a server that has none

local function create_layout(node, open, leaves, deferred)
  if node.split then
    return { split = { direction = node.split.direction, ratio = node.split.ratio,
                       before = create_layout(node.split.before, open, leaves, deferred),
                       after = create_layout(node.split.after, open, leaves, deferred) } }
  end
  local p = node.pane
  leaves[#leaves + 1] = p
  local idx = #leaves
  local options = {}
  if args.shell then options.shell = args.shell end
  if p.cwd and dir_exists(p.cwd) then options.cwd = p.cwd end
  local command
  local key = p.kind == "chat" and (p.app .. ":" .. p.id)
  if not (key and open[key]) then
    local candidate = command_for(p)
    if candidate and (p.kind == "chat" or args.programs ~= false) then command = candidate end
    if key then open[key] = true end
  end
  local has_scrollback = args.scrollback ~= false and p.scrollback and read_scrollback(p.scrollback) ~= nil
  if has_scrollback and deferred then
    -- Replay scrollback before typing the command so the prompt-redraw Enter
    -- never executes initial_input.
    deferred[idx] = { hash = p.scrollback, command = command }
  elseif command then
    options.initial_input = command
  end
  local block = { flavor = SHELL_FLAVOR }
  if p.label then block.label = p.label end
  if next(options) then block.options = options end
  return { block = block }
end

-- Wait briefly for newly created shells to settle, replay their saved screens,
-- and then type any deferred commands without pressing Enter.
local function hydrate_created_panes(session_id, pending, saved_at)
  if #pending == 0 then return 0 end
  rex.session.attach{ session_id = session_id }
  local ready_items, remaining = {}, {}
  for i, item in ipairs(pending) do remaining[i] = item end
  for attempt = 1, 12 do
    local pids = {}
    local proc_by_block = {}
    for _, item in ipairs(remaining) do
      local proc = rex.block.call(TERMINAL, "process", { session_id = session_id, block_id = item.block_id })
      local fg = proc and proc.foreground
      if fg and fg.pid and is_shell(fg) then
        proc_by_block[item.block_id] = fg.pid
        pids[#pids + 1] = fg.pid
      end
    end
    local ttys = tty_map(pids)
    local next_remaining = {}
    for _, item in ipairs(remaining) do
      local pid = proc_by_block[item.block_id]
      if pid and ttys[pid] then
        item.pid = pid
        ready_items[#ready_items + 1] = item
      else
        next_remaining[#next_remaining + 1] = item
      end
    end
    remaining = next_remaining
    if #remaining == 0 or attempt == 12 then break end
    rex.sleep(0.25)
  end
  local replayed = 0
  if #ready_items > 0 then
    replayed = (perform_scrollback(ready_items, saved_at))
  end
  local writes = {}
  for _, item in ipairs(pending) do
    if item.command then
      writes[#writes + 1] = { session_id = session_id, block_id = item.block_id,
                              data = item.command, where = item.where }
    end
  end
  if #writes > 0 then
    if replayed > 0 then rex.sleep(0.2) end
    perform(writes)
  end
  return replayed
end

-- One saved session as a live one: its windows, labels, and focused panes.
-- alongside names it "<label> (restored)" instead of taking the saved name.
local function create_session(s, open, alongside, saved_at)
  if M.is_default_session(s) or #list(s.windows) == 0 then return nil end
  local windows, leaves_by_window, deferred_by_window = {}, {}, {}
  for i, w in ipairs(s.windows) do
    local leaves, deferred = {}, {}
    local window = { layout = create_layout(w.layout, open, leaves, deferred) }
    if w.label then window.window_label = w.label end
    windows[i], leaves_by_window[i], deferred_by_window[i] = window, leaves, deferred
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
  local pending_scrollback = {}
  for i, made_window in ipairs(list(result.initial_windows)) do
    local focused = 1
    local block_ids = list(made_window.block_ids)
    for j, p in ipairs(leaves_by_window[i] or {}) do
      if p.focused then focused = j end
      local def = deferred_by_window[i] and deferred_by_window[i][j]
      if def and block_ids[j] then
        pending_scrollback[#pending_scrollback + 1] = {
          session_id = result.session_id, block_id = block_ids[j],
          hash = def.hash, command = def.command,
          where = tostring(s.label or "session") .. " tab " .. i,
        }
      end
    end
    local block_id = block_ids[focused]
    if block_id then
      rex.session.focus_block{ session_id = result.session_id, block_id = block_id }
      if s.windows[i].active then active_block = block_id end
    end
  end
  if active_block then
    rex.session.focus_block{ session_id = result.session_id, block_id = active_block }
  end
  rex.sleep(TYPE_DELAY)
  local replayed = hydrate_created_panes(result.session_id, pending_scrollback, saved_at)
  return result, nil, replayed
end

local function rebuild(saved, live)
  local open = open_chats(saved, live)
  local made = 0
  for _, s in ipairs(list(saved.sessions)) do
    local result, err = create_session(s, open, false, saved.saved_at)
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
local function merge_session(s, live_session, open, skip_windows, saved_at)
  local added, pending_scrollback = 0, {}
  for wi, w in ipairs(list(s.windows)) do
    if not ((skip_windows and skip_windows[w]) or window_present(w, live_session)) then
      local leaves, deferred = {}, {}
      local request = { session_id = live_session.session_id,
                        layout = create_layout(w.layout, open, leaves, deferred),
                        window_label = w.label, focus = false }
      local result, err = rex.call("session.new_window", request)
      if not result then return added, err, 0 end
      added = added + 1
      local block_ids = list(result.block_ids)
      for j, def in pairs(deferred) do
        if block_ids[j] then
          pending_scrollback[#pending_scrollback + 1] = {
            session_id = live_session.session_id, block_id = block_ids[j],
            hash = def.hash, command = def.command,
            where = tostring(s.label or "session") .. " tab " .. wi,
          }
        end
      end
    end
  end
  local replayed = hydrate_created_panes(live_session.session_id, pending_scrollback, saved_at)
  return added, nil, replayed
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

-- Bring saved sessions back: create the ones with no live match (by session_id
-- or label), and apply on_conflict where a live session matches.
local function restore(saved, live, sessions, on_conflict)
  local live_by_id, live_by_label = {}, {}
  for _, s in ipairs(list(live.sessions)) do
    live_by_id[s.session_id] = s
    if s.label and not live_by_label[s.label] then live_by_label[s.label] = s end
  end
  local function match_live(s)
    return live_by_id[s.session_id] or (s.label and live_by_label[s.label]) or nil
  end
  local conflicts = {}
  for _, s in ipairs(sessions) do
    local lm = match_live(s)
    if lm then conflicts[#conflicts + 1] = { saved = s, live = lm } end
  end
  if on_conflict ~= nil
    and not ({ fill = true, replace = true, alongside = true, merge = true })[on_conflict] then
    error("on_conflict must be fill, replace, alongside, or merge", 0)
  end
  if #conflicts > 0 then
    if on_conflict == nil then
      local names = {}
      for _, c in ipairs(conflicts) do
        names[#names + 1] = '"' .. tostring(c.saved.label or c.live.label or c.saved.session_id) .. '"'
      end
      error("can't restore " .. table.concat(names, ", ") .. ": a live session already matches; " ..
            "pass on_conflict=fill, on_conflict=replace, on_conflict=alongside, or on_conflict=merge", 0)
    end
    if on_conflict == "replace" then
      local busy = {}
      for _, c in ipairs(conflicts) do
        local tab = busy_tab(c.live)
        if tab then
          busy[#busy + 1] = '"' .. tostring(c.saved.label or c.live.label) .. '" has ' .. tab
        end
      end
      if #busy > 0 then error("can't replace " .. table.concat(busy, "; "), 0) end
    end
  end
  local open = open_chats(saved, live)
  local created, replaced, merged, filled, tabs_added, typed, relabeled, replayed = 0, 0, 0, 0, 0, 0, 0, 0
  local problems = {}
  for _, s in ipairs(sessions) do
    local lm = match_live(s)
    local label = tostring(s.label or s.session_id)
    if not lm or on_conflict == "alongside" then
      local result, err, screens = create_session(s, open, lm ~= nil, saved.saved_at)
      if result then
        created = created + 1
        replayed = replayed + (screens or 0)
      else
        problems[#problems + 1] = label .. ": " .. tostring(err)
      end
    elseif on_conflict == "fill" then
      local chats, programs, labels, matched, screens = reopen(
        { saved_at = saved.saved_at, sessions = { s } }, live, false, open)
      rex.session.attach{ session_id = lm.session_id }
      local n, merge_err, merge_screens = merge_session(s, lm, open, matched, saved.saved_at)
      if merge_err then
        problems[#problems + 1] = label .. ": " .. tostring(merge_err)
      else
        filled = filled + 1
        typed = typed + chats + programs
        relabeled = relabeled + labels
        replayed = replayed + (screens or 0) + (merge_screens or 0)
        tabs_added = tabs_added + n
      end
    elseif on_conflict == "replace" then
      -- Build the saved session aside first, so a failure leaves the live one
      -- untouched; then close the live one and hand it the saved name.
      local result, err, screens = create_session(s, open, true, saved.saved_at)
      if not result then
        problems[#problems + 1] = label .. ": " .. tostring(err)
      else
        replayed = replayed + (screens or 0)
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
      local n, merge_err, merge_screens = merge_session(s, lm, open, nil, saved.saved_at)
      if merge_err then
        problems[#problems + 1] = label .. ": " .. tostring(merge_err)
      else
        merged = merged + 1
        tabs_added = tabs_added + n
        replayed = replayed + (merge_screens or 0)
      end
    end
  end
  local parts = {}
  if created > 0 then parts[#parts + 1] = count_text(created, "session") .. " created" end
  if replaced > 0 then parts[#parts + 1] = count_text(replaced, "session") .. " replaced" end
  if filled > 0 then parts[#parts + 1] = count_text(filled, "session") .. " filled" end
  if merged > 0 then parts[#parts + 1] = count_text(merged, "session") .. " merged" end
  if replayed > 0 then parts[#parts + 1] = count_text(replayed, "screen") .. " restored" end
  if typed > 0 then parts[#parts + 1] = count_text(typed, "command") .. " typed" end
  if relabeled > 0 then parts[#parts + 1] = count_text(relabeled, "label") .. " restored" end
  if tabs_added > 0 then parts[#parts + 1] = count_text(tabs_added, "tab") .. " added" end
  local message = "Restore from " .. M.format_local_time(saved.saved_at)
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

local function status_mode()
  local status = rex.call("server.status") or {}
  print("rex-durable " .. M.VERSION .. " (" .. STATE_DIR .. ")")
  print("Rex server: " .. tostring(status.instance_id) .. ", started " .. tostring(status.started_at))
  local snaps = load_snapshots()
  if #snaps == 0 then print("No saves yet.") end
  for i, snap in ipairs(snaps) do
    if i > 5 then break end
    local which = snap.server.instance_id == status.instance_id and "this server" or "an earlier server"
    print(string.format("Save from %s (%s): %s", snap.saved_at, which, (M.summary(snap))))
  end
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
    local snap = read_json(path) or {}
    print(string.format("Checkpoint %s, from %s: %s", basename(path):gsub("%.json$", ""),
                        tostring(snap.saved_at), (M.summary(snap))))
  end
end

local function script_path()
  if args.script then return args.script end
  local info = debug and debug.getinfo and debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then return source:sub(2) end
  error("can't tell where durable.lua is; pass script=/path/to/durable.lua", 0)
end

-- The watcher only saves in the background; restoring always happens manually.
-- Each save runs as its own short `rex do`, so reading every session never
-- touches the watcher's own event subscription.
local function watch()
  local rex_bin = args.rex or "rex"
  local script = script_path()
  local function child(mode)
    local argv = { rex_bin, "--autostart=false" }
    if args.server then argv[#argv + 1] = "--server"; argv[#argv + 1] = args.server end
    for _, word in ipairs({ "do", script, "mode=" .. mode }) do argv[#argv + 1] = word end
    for _, key in ipairs({ "state_dir", "programs", "notify", "scrollback" }) do
      if args[key] ~= nil then argv[#argv + 1] = key .. "=" .. tostring(args[key]) end
    end
    local r, err = rex.exec(argv, { timeout = 300 })
    if not r then log("couldn't run rex: " .. tostring(err)) return end
    io.write(r.stdout or "")
    if not r.ok then io.write(r.stderr or "") end
    io.flush()
  end

  local function tick()
    if rex.call("server.status") then child("save") end
  end

  local pending
  local function soon()
    if pending then return end
    pending = rex.after(SAVE_AFTER_CHANGE, function() pending = nil; tick() end)
  end
  for _, event in ipairs({ "session_created", "session_destroyed", "session_view_changed",
                           "block_created", "block_closed", "terminal.child_exited",
                           "terminal.pwd_changed" }) do
    rex.on(event, soon)
  end
  log("rex-durable " .. M.VERSION .. " watching (save-only); saves in " .. STATE_DIR)
  tick()
  rex.every(SAVE_EVERY, tick)
end

local function main()
  local mode = args.mode or "watch"
  if mode == "watch" then return watch() end
  if mode == "version" then print("rex-durable " .. M.VERSION) return end
  if mode == "status" then return status_mode() end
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
    local current = args.snapshots == true and (rex.call("server.status") or {}).instance_id or nil
    local all = list_checkpoints(args.snapshots == true, current)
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
    local live = collect({ keep_pid = true })
    local chosen = args.session and select_sessions(saved, args.session) or list(saved.sessions)
    restore(saved, live, chosen, args.on_conflict)
    return
  end
  if mode == "reopen" then
    local saved = load_source(args.from)
    local live = collect({ keep_pid = true })
    if not args.from then
      -- The latest save of an earlier server, else the latest save at all.
      saved = previous_snapshot(live.server.instance_id) or saved
    end
    if not saved then print("No save to reopen from.") return end
    print("Typing saved commands from " .. saved.saved_at)
    local chats, programs, relabeled, _, replayed = reopen(saved, live, args.dry_run == true)
    if args.dry_run ~= true then
      local text = string.format("Typed %d chats and %d other programs", chats, programs)
      local extras = {}
      if replayed > 0 then extras[#extras + 1] = count_text(replayed, "screen") .. " restored" end
      if relabeled > 0 then extras[#extras + 1] = count_text(relabeled, "label") .. " restored" end
      if #extras > 0 then text = text .. " (" .. table.concat(extras, ", ") .. ")" end
      tell(text .. ".")
    end
    return
  end
  if mode == "rebuild" then
    local live = collect()
    local saved = args.from and load_source(args.from) or previous_snapshot(live.server.instance_id)
    if not saved then print("No save to rebuild from.") return end
    if not M.is_blank(live) and args.yes ~= true then
      print("This Rex server already has sessions. Use mode=reopen to type commands back into " ..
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

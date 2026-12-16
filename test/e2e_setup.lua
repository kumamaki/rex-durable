-- End-to-end test setup: two sessions with fake chats, a program, and a
-- shell. Run by test/e2e.sh as: rex do test/e2e_setup.lua bin=DIR dir=DIR
-- empty=true leaves every tab an empty shell, the way a restored tab starts.

local bin, dir = rex.args.bin, rex.args.dir
local empty = rex.args.empty == true or rex.args.empty == "true"
local SHELL = "com.superlogical.terminal.shell"
local WRAPPED_CLAUDE = "99999999-8888-4777-8666-555555555555"

local function q(word) return "'" .. word:gsub("'", "'\\''") .. "'" end
local function tab(command)
  local options = { cwd = dir, shell = bin .. "/rdsh" }
  if command and not empty then options.initial_input = command .. "\n" end
  return { block = { flavor = SHELL, options = options } }
end

assert(rex.call("session.create", { label = "work", initial_windows = {
  { layout = { split = { direction = "horizontal", ratio = 0.5,
    before = tab(q(bin .. "/fx") .. " --resume FXA"),
    after = tab(q(bin .. "/codex") .. " resume 11111111-2222-4333-8444-555555555555") } } },
  { layout = tab(q(bin .. "/claude")) },   -- a new conversation, found by its file
  { layout = tab("sleep 4242") },          -- another program
  { layout = tab(nil) },                   -- a plain shell
  { layout = tab(q(bin .. "/fx") .. " --resume FXC") },
  { layout = tab(q(bin .. "/devin")) },    -- the lock is held by its child
  -- Launched the way a `command`-style wrapper does: the chat is a child of
  -- the shell's foreground process.
  { layout = tab("/bin/sh /usr/bin/command " .. q(bin .. "/claude") ..
                 " --resume " .. WRAPPED_CLAUDE) },
  { layout = tab(q(bin .. "/droid")) },    -- its session file is written, not held
  { layout = tab("/bin/sh /usr/bin/command " .. q(bin .. "/agy") ..
                 " --dangerously-skip-permissions"), window_label = not empty and "Launch" or nil },
} }))
assert(rex.call("session.create", { label = "side", initial_windows = {
  { layout = tab(q(bin .. "/fx") .. " --resume FXB") },
} }))
return "ok"

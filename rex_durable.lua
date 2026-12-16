-- rex-durable command palette actions.
--
-- install.sh copies this file next to your Rex config as rex_durable.lua and
-- fills in the two paths below. Load it from ~/.config/rex/init.lua with:
--
--   require("rex_durable")
--
-- Then reload the config (rex config reload) and search the command palette
-- for "durable".

local REX = "@REX@"
local SCRIPT = "@SCRIPT@"
local ALL = "all"

local function rex_do(mode, words)
  local argv = { REX, "--autostart=false", "do", SCRIPT, "mode=" .. mode }
  for _, word in ipairs(words or {}) do argv[#argv + 1] = word end
  return argv
end

local function start(mode, extra)
  local words = { "palette=true" }
  for _, word in ipairs(extra or {}) do words[#words + 1] = word end
  local handle, err = rex.exec.start(rex_do(mode, words), { detach = true })
  if not handle then error("rex-durable: " .. tostring(err), 0) end
end

local function checkpoint_args(scope, name)
  local extra = { "name=" .. name }
  if scope ~= ALL then extra[#extra + 1] = "session=" .. scope end
  return extra
end

local function restore_args(name, scope, on_conflict)
  local extra = { "from=" .. name }
  if scope ~= ALL then extra[#extra + 1] = "session=" .. scope end
  if on_conflict then extra[#extra + 1] = "on_conflict=" .. on_conflict end
  return extra
end

local function session_label(sessions, session_id)
  for _, s in ipairs(sessions or {}) do
    if s.session_id == session_id then return s.label or session_id end
  end
  return session_id
end

local function live_sessions()
  local listing, err = rex.call("session.list")
  if not listing then error("rex-durable: " .. tostring(err), 0) end
  return listing.sessions or {}
end

-- Saved arrangements and background server snapshots, from
-- `rex do durable.lua mode=checkpoints json=true snapshots=true`.
local function sources()
  local r, err = rex.exec(rex_do("checkpoints", { "json=true", "snapshots=true" }), { timeout = 20 })
  if not r then error("rex-durable: " .. tostring(err), 0) end
  if not r.ok then error("rex-durable: " .. tostring(r.stderr or "couldn't list arrangements"), 0) end
  local all = rex.json.decode((r.stdout or ""):gsub("%s+$", ""))
  if type(all) ~= "table" then error("rex-durable: couldn't read the arrangement list", 0) end
  return all
end

-- Saved sessions that match a live session by session_id or label.
local function conflicting_labels(entry, scope, live)
  local by_id, by_label = {}, {}
  for _, s in ipairs(live or {}) do
    if s.session_id then by_id[s.session_id] = s end
    if s.label then by_label[s.label] = s end
  end
  local out = {}
  for _, s in ipairs(entry.sessions or {}) do
    if scope == ALL or s.session_id == scope then
      local hit = (s.session_id and by_id[s.session_id]) or (s.label and by_label[s.label])
      if hit then
        out[#out + 1] = s.label or hit.label or s.session_id
      end
    end
  end
  return out
end

rex.action{
  name = "durable_save_arrangement",
  title = "Save Arrangement…",
  category = "rex-durable",
  keywords = "durable save arrangement checkpoint pin sessions layout tabs agy claude codex devin droid fx",
  run = function()
    if not rex.ui then error("rex-durable: Save Arrangement needs a newer Rex", 0) end
    local sessions = live_sessions()
    local items = { { id = ALL, title = "All sessions", icon = "server" } }
    for _, s in ipairs(sessions) do
      items[#items + 1] = { id = s.session_id, title = s.label or s.session_id,
                            subtitle = s.session_id, icon = "terminal" }
    end
    local scope = rex.ui.pick{ title = "Save arrangement", items = items }
    if scope == nil then return end
    local fallback = scope == ALL and os.date("%Y%m%d-%H%M%S")
      or session_label(sessions, scope)
    local name = rex.ui.input{ title = "Arrangement name", value = fallback,
                              confirm = "Save" }
    if name == nil or name == "" then return end
    start("checkpoint", checkpoint_args(scope, name))
  end,
}

rex.action{
  name = "durable_restore_arrangement",
  title = "Restore Arrangement…",
  category = "rex-durable",
  keywords = "durable restore resume reopen arrangement checkpoint sessions layout tabs programs chats agy claude codex devin droid fx",
  run = function()
    if not rex.ui then error("rex-durable: Restore Arrangement needs a newer Rex", 0) end
    local all = sources()
    if #all == 0 then error("rex-durable: no saved arrangements or snapshots yet; use Save Arrangement…", 0) end
    local items = {}
    for _, c in ipairs(all) do
      local id = c.id or c.name
      local icon = c.kind == "snapshot" and "clock" or "star"
      local when = c.saved_local or c.saved_at
      local detail = c.summary or (tostring(#(c.sessions or {})) .. " sessions")
      items[#items + 1] = { id = id, title = c.name,
        subtitle = when .. " · " .. detail,
        icon = icon }
    end
    local chosen = rex.ui.pick{ title = "Restore arrangement", items = items }
    if chosen == nil then return end
    local entry
    for _, c in ipairs(all) do if (c.id or c.name) == chosen then entry = c break end end
    local scope_items = { { id = ALL, title = "All sessions", icon = "server" } }
    for _, s in ipairs(entry.sessions or {}) do
      scope_items[#scope_items + 1] = { id = s.session_id,
        title = s.label or s.session_id, subtitle = s.session_id, icon = "terminal" }
    end
    local scope = rex.ui.pick{ title = "Restore which sessions", items = scope_items }
    if scope == nil then return end
    local conflicts = conflicting_labels(entry, scope, live_sessions())
    local on_conflict
    if #conflicts > 0 then
      local choice = rex.ui.pick{
        title = "Session" .. (#conflicts > 1 and "s" or "") ..
          " already open: " .. table.concat(conflicts, ", "),
        items = {
          { id = "fill", title = "Fill idle tabs",
            subtitle = "Restore pane screens, tab names, commands, and missing tabs" },
          { id = "merge", title = "Merge missing tabs",
            subtitle = "Add saved tabs the live session lacks" },
          { id = "alongside", title = "Open alongside",
            subtitle = "Restore as a new session" },
          { id = "replace", title = "Replace",
            subtitle = "Close the idle live session and recreate it" },
        } }
      if choice == nil then return end
      on_conflict = choice
    end
    start("restore", restore_args(chosen, scope, on_conflict))
  end,
}

-- For the tests: the one helper with a decision in it.
return { conflicting_labels = conflicting_labels }

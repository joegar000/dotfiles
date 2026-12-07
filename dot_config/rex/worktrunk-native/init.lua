-- Native worktree UI for Rex. Tab registry adapted from rex-worktrunk.
-- Copyright (c) 2026 Zaid Alsaheb; see LICENSE for attribution and permission.
local M = {}
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local TERMINAL_CREATOR = "com.superlogical.terminal"
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local directory = assert(source:match("^(.*)/[^/]+$"), "load this module by its file path")
local function raise(message) error("worktrunk: " .. tostring(message), 0) end
local function normalize_path(path)
  if type(path) ~= "string" then return "" end
  return #path > 1 and path:gsub("/+$", "") or path
end

local function is_trackable(path) return path:sub(1, 1) == "/" and not path:find("%c") end
local function basename(path) return path:match("([^/]+)/*$") or path end
local function is_directory(path)
  local result = rex.exec({ "test", "-d", path }, { timeout = 2 })
  return result and result.ok
end
local function session_label(worktree) return basename(worktree.path) end
local function session_layout(_, worktree)
  return rex.layout.block{ flavor = SHELL_FLAVOR, options = { cwd = worktree.path } }
end
local function focused_terminal_cwd(block_id)
  if not block_id then return nil end
  local process = rex.block.call(TERMINAL_CREATOR, "process", { block_id = block_id })
  if not process then return nil end
  local foreground, child = process.foreground or {}, process.child or {}
  local cwd = foreground.cwd or child.cwd
  if cwd and cwd ~= "" then return cwd end
  return nil
end

-- Keep the existing per-session TSV registry so upgrades preserve tab ownership.
local Registry = {}

function Registry.file(scope)
  local base = os.getenv("XDG_STATE_HOME")
  if not base or base == "" then base = (os.getenv("HOME") or "") .. "/.local/state" end
  assert(scope and scope:match("^session:[%w-]+$"), "invalid session ID")
  return base .. "/rex-worktrunk/tabs/" .. scope
end

function Registry.load(scope)
  local entries = {}
  local f = io.open(Registry.file(scope), "r")
  if not f then return entries end
  for line in f:lines() do
    local fields = {}
    for field in (line .. "\t"):gmatch("([^\t]*)\t") do fields[#fields + 1] = field end
    local path, session, origin, kind = fields[1], fields[2], fields[3], fields[4]
    if path ~= "" and session and session ~= "" then
      entries[path] = {
        session = session,
        origin  = origin ~= "" and origin or nil,
        adopted = kind == "adopted" or nil,
        window  = fields[5] ~= "" and fields[5] or nil,
      }
    end
  end
  f:close()
  return entries
end

-- Write the registry atomically: a temporary file renamed over the old one.
function Registry.save(entries, scope)
  local file = Registry.file(scope)
  -- Unique per writer, so two actions saving at once can't mix their lines.
  local tmp = file .. ".tmp." .. os.time() .. "." .. tostring({}):match("(%x+)$")
  local f = io.open(tmp, "w")
  if not f then
    rex.exec{ "mkdir", "-p", (file:match("^(.*)/")) }
    local err
    f, err = io.open(tmp, "w")
    if not f then raise("can't save the session registry: " .. tostring(err)) end
  end
  local paths = {}
  for path in pairs(entries) do paths[#paths + 1] = path end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local entry = entries[path]
    local line = { path, entry.session }
    if entry.origin or entry.adopted then line[3] = entry.origin or "" end
    if entry.adopted then line[4] = "adopted" end
    if entry.window then
      line[3], line[4], line[5] = entry.origin or "", entry.adopted and "adopted" or "", entry.window
    end
    f:write(table.concat(line, "\t"), "\n")
  end
  f:close()
  local ok, err = os.rename(tmp, file)
  if not ok then
    os.remove(tmp)
    raise("can't save the session registry: " .. tostring(err))
  end
end

function Registry.adopt(entries, path, session_id, window_id)
  if entries[path] then return false end
  for _, entry in pairs(entries) do
    if window_id and entry.window == window_id then return false end
    if not window_id and entry.session == session_id then return false end
  end
  entries[path] = { session = session_id, window = window_id, adopted = true }
  return true
end

local function show_session_in_app(ctx, session_id, window_id, app_id)
  local selection = { session_id = session_id, window_id = window_id }
  if ctx.origin == "key" or ctx.origin == "palette" then
    -- The app ran this action, so it accepts the request as is.
    rex.client.queue("session.select", selection)
    return
  end
  -- Run from the CLI or a script: ask the app(s) viewing this session, else
  -- any app. The app accepts this only with Remote Control on.
  if app_id and app_id ~= "" then
    local _, err = rex.call("client.perform", {
      client_id = app_id, action = "session.select", args = selection,
    })
    if err then error(err, 0) end
    return
  end
  local apps = rex.call("client.list", { kinds = { "app" }, session_id = ctx.session_id })
  if apps == nil or #(apps.clients or {}) == 0 then
    apps = rex.call("client.list", { kinds = { "app" } })
  end
  local last_err
  for _, client in ipairs(apps and apps.clients or {}) do
    local _, err = rex.call("client.perform", {
      client_id = client.client_id,
      action    = "session.select",
      args      = selection,
      origin    = ctx.origin,
    })
    if err == nil then return end
    last_err = err
  end
  error(last_err or "no Rex app is connected", 0)
end

local function tab_state(ctx)
  if not ctx.session_id then raise("tab mode needs an existing session") end
  local view, err = rex.call("session.view", { session_id = ctx.session_id })
  if not view then raise(tostring(err)) end
  local live, here = {}, not ctx.block_id and view.active_window_id or nil
  for _, window in ipairs(view.windows or {}) do
    live[window.window_id] = true
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == ctx.block_id then here = window.window_id end
      end
    end
  end
  local entries, pruned = Registry.load(ctx.session_id), false
  for path, entry in pairs(entries) do
    if not live[entry.window] then entries[path], pruned = nil, true end
  end
  if pruned then Registry.save(entries, ctx.session_id) end
  return entries, live, here, view.active_window_id
end

function M.go(ctx, path, request)
  request = request or {}
  path = normalize_path(path)
  if not is_trackable(path) then raise("not an absolute, recordable path: " .. path) end
  if not is_directory(path) then raise("not a directory: " .. path) end
  local entries, live, here = tab_state(ctx)
  local changed, created = false, false
  local from = request.from and normalize_path(request.from)
  if here and from and is_trackable(from) then
    changed = Registry.adopt(entries, from, ctx.session_id, here)
  end
  local entry = entries[path]
  if not entry then
    local worktree = { path = path, branch = request.branch,
      main = request.main and normalize_path(request.main) }
    local label = session_label(worktree)
    local args = { session_id = ctx.session_id, window_label = label,
      layout = session_layout(label, worktree), focus = false }
    local opened, err = rex.call("session.new_window", args)
    if not opened then raise(tostring(err)) end
    entry = { session = ctx.session_id, window = opened.window_id, origin = here }
    entries[path], changed, created = entry, true, true
  elseif here and here ~= entry.window and not live[entry.origin] then
    entry.origin, changed = here, true
  end
  if changed then Registry.save(entries, ctx.session_id) end
  local focused, err = rex.call("session.focus_window", {
    session_id = ctx.session_id, window_id = entry.window,
  })
  if not focused then raise(tostring(err)) end
  local ok, show_err = pcall(show_session_in_app, ctx, ctx.session_id, entry.window, request.app)
  if not ok then
    raise("tab for " .. path .. " is ready, but the app would not show it: " .. tostring(show_err))
  end
  return { session_id = ctx.session_id, window_id = entry.window, path = path, created = created }
end

function M.close(ctx, path, main, app)
  path = normalize_path(path)
  if not is_trackable(path) then raise("not an absolute, recordable path: " .. path) end
  local entries, live, _, active = tab_state(ctx)
  local entry = entries[path]
  if not entry then return { closed = false } end
  local moved_to
  if not entry.adopted then
    if active == entry.window then
      moved_to = entry.origin
      if not live[moved_to] or moved_to == entry.window then
        moved_to = main and entries[main] and entries[main].window
      end
      if moved_to and moved_to ~= entry.window and live[moved_to] then
        local focused, err = rex.call("session.focus_window", {
          session_id = ctx.session_id, window_id = moved_to,
        })
        if not focused then raise(tostring(err)) end
        show_session_in_app(ctx, ctx.session_id, moved_to, app)
      else
        moved_to = nil
      end
    end
    local closed, err = rex.call("session.close_window", {
      session_id = ctx.session_id, window_id = entry.window,
    })
    if not closed then raise(tostring(err)) end
  end
  entries[path] = nil
  Registry.save(entries, ctx.session_id)
  return { closed = not entry.adopted, session_id = ctx.session_id,
    window_id = entry.window, moved_to = moved_to }
end

local function command(argv, cwd)
  -- GUI-launched Rex may not inherit the terminal's Homebrew PATH.
  local result, err = rex.exec(argv, { cwd = cwd, timeout = 10,
    env = { PATH = (os.getenv("PATH") or "/usr/bin:/bin") .. ":/opt/homebrew/bin" } })
  if not result then raise(err) end
  if not result.ok then raise(result.stderr ~= "" and result.stderr or (argv[1] .. " failed")) end
  return result.stdout
end

local function json(text)
  local value, err = rex.json.decode(text)
  if not value then raise("invalid command output: " .. tostring(err)) end
  return value
end

-- Prompts must run directly inside an action: Lua 5.1 cannot yield through pcall.
local function pick(options)
  local answer, why, detail = rex.ui.pick(options)
  if answer == nil and why ~= "cancelled" then raise(detail or why or "native picker unavailable") end
  return answer
end

local function repository(ctx)
  if ctx.server then raise("this plugin supports repositories on the local Rex server only") end
  if not ctx.session_id or not ctx.block_id then raise("focus a terminal inside a repository first") end
  local cwd = focused_terminal_cwd(ctx.block_id)
  if not cwd then raise("can't determine the focused terminal's working directory") end
  local root = command({ "git", "rev-parse", "--show-toplevel" }, cwd):gsub("\r?\n$", "")
  if not is_trackable(root) then raise("repository path cannot be recorded") end
  local data = json(command({ "wt", "list", "--format=json" }, root))
  local repo = { root = root, worktrees = {} }
  for _, item in ipairs(data.items or data) do
    local tree = item.worktree or item
    if tree.path then
      local entry = { path = tree.path, branch = item.branch,
        main = tree.main or item.is_main, current = tree.current,
        dirty = tree.changes and (tree.changes.modified or tree.changes.staged
          or tree.changes.untracked or tree.changes.conflicted) }
      repo.worktrees[#repo.worktrees + 1] = entry
      if entry.main then repo.main = entry.path end
    end
  end
  if not repo.main then raise("could not identify the main worktree") end
  return repo
end

local function list_rows(repo, removing)
  local rows, by_id, checked_out = {}, {}, {}
  local function add(row, target)
    rows[#rows + 1], by_id[row.id] = row, target
  end
  for _, tree in ipairs(repo.worktrees) do
    if tree.branch then checked_out[tree.branch] = true end
    if not removing or not tree.main then
      add({ id = "tree:" .. tree.path, title = tree.branch or (basename(tree.path) .. " (detached)"),
        subtitle = tree.path, icon = "folder",
        detail = tree.dirty and "changes" or (tree.current and "current" or "worktree") },
        { kind = "path", target = tree.path, branch = tree.branch })
    end
  end
  local remotes, local_refs = {}, {}
  if not removing then
    local refs = command({ "git", "for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes" }, repo.root)
    for ref in refs:gmatch("[^\r\n]+") do
      local name = ref:match("^refs/heads/(.+)$")
      if name then
        local_refs[name] = true
        if not checked_out[name] then
          add({ id = "local:" .. name, title = name, icon = "branch", detail = "branch" },
            { kind = "local", target = name })
        end
      else
        name = ref:match("^refs/remotes/(.+)$")
        if name and not name:match("/HEAD$") then remotes[#remotes + 1] = name end
      end
    end
  end
  table.sort(rows, function(a, b) return a.title == b.title and a.id < b.id or a.title < b.title end)
  table.sort(remotes)
  for _, name in ipairs(remotes) do
    add({ id = "remote:" .. name, title = "remote/" .. name, icon = "globe", detail = "remote" },
      { kind = "remote", target = name, ambiguous = local_refs[name] })
  end
  return rows, by_id
end

local function choose(rows, title, allow_other)
  local candidates, query = rows, ""
  while #candidates > 2000 do
    local why, detail
    query, why, detail = rex.ui.input{ title = "Narrow the worktree list (2,000 row limit)",
      placeholder = "Part of a branch name or path", value = query }
    if query == nil then
      if why ~= "cancelled" then raise(detail or why) end
      return
    end
    candidates = {}
    for _, row in ipairs(rows) do
      if (row.title .. " " .. (row.subtitle or "")):lower():find(query:lower(), 1, true) then
        candidates[#candidates + 1] = row
      end
    end
  end
  return pick{ title = title, placeholder = allow_other and "Filter branches or type a new name" or "Filter worktrees",
    value = query, items = candidates, allow_other = allow_other }
end

-- A terminal owns the long-running command, so hooks outlive the UI action's limit.
local function operate(ctx, repo, mode, target)
  local layer, err = rex.session.new_layer{
    focus = true, bounds = { 0.15, 0.1, 0.7, 0.8 },
    layout = rex.layout.block{ flavor = SHELL_FLAVOR, label = "Worktrunk operation",
      options = { cwd = mode == "remove" and repo.main or repo.root,
        command = { "/bin/bash", directory .. "/worktrunk.sh", mode, target,
          repo.root, repo.main, ctx.block_id, ctx.client_id or "", ctx.session_id } } },
  }
  if not layer then raise(err) end
  return { layer_id = layer.layer_id }
end

function M.open(ctx)
  local repo = repository(ctx)
  local rows, by_id = list_rows(repo, false)
  local answer = choose(rows, "Worktree", true)
  if answer == nil then return end
  local choice = type(answer) == "table" and { kind = "typed", target = answer.text } or by_id[answer]
  if not choice or not choice.target or choice.target == "" then return end
  if choice.ambiguous then raise("remote " .. choice.target .. " conflicts with a local branch of the same name") end
  if choice.target:sub(1, 1) == "-" and not (choice.kind == "typed" and choice.target == "-") then
    raise("branch names beginning with '-' cannot be passed to Worktrunk")
  end
  return operate(ctx, repo, choice.kind, choice.target)
end

function M.open_remove(ctx)
  local repo = repository(ctx)
  local rows, by_id = list_rows(repo, true)
  if #rows == 0 then
    pick{ title = "No removable worktrees", items = { { id = "ok", title = "Only the main worktree exists" } } }
    return
  end
  local answer = choose(rows, "Remove", false)
  if not answer then return end
  local choice = assert(by_id[answer])
  local confirmed = pick{ title = "Remove " .. (choice.branch or basename(choice.target)) .. "?",
    items = {
      { id = "cancel", title = "Cancel", subtitle = choice.target },
      { id = "remove", title = "Remove worktree; keep Git branch", subtitle = choice.target,
        detail = "Includes ignored files" },
    } }
  if confirmed ~= "remove" then return end
  return operate(ctx, repo, "remove", choice.target)
end

function M.setup()
  rex.action{ name = "worktree", title = "Worktree: switch / create…", category = "Worktree",
    keywords = "git worktrunk branch", run = function(ctx) return M.open(ctx) end }
  rex.action{ name = "worktree_remove", title = "Worktree: remove (keep branch)…", category = "Worktree",
    run = function(ctx) return M.open_remove(ctx) end }
  rex.action{ name = "worktree_go", title = "Open Worktree Tab", category = "Worktree",
    args = { path = "string", from = "string?", branch = "string?", main = "string?", app = "string?" },
    run = function(ctx, args) return M.go(ctx, args.path, args) end }
  rex.action{ name = "worktree_close", title = "Close Worktree Tab", category = "Worktree",
    args = { path = "string", main = "string?", app = "string?" },
    run = function(ctx, args) return M.close(ctx, args.path, args.main, args.app) end }
  return M
end

return M


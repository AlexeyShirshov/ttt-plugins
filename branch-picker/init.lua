local ttt = require("ttt")
local automation = require("ttt.automation")
local system = require("ttt.system")

local busy = false
local switching = false
local sort_labels = { date = "date", name = "name", size = "size" }

local function contains_path(directory, path)
  local prefix = directory:gsub("/+$", "") .. "/"
  return directory == path or path:sub(1, #prefix) == prefix
end

local function repository_directory(session)
  local file = session.active_file or ""
  local roots = session.workspaces or {}
  local parent = file:match("^(/.*)/[^/]+$")
  if not parent and file:match("^/[^/]+$") then parent = "/" end
  if parent then
    for _, root in ipairs(roots) do
      if contains_path(root, file) then return parent end
    end
  end
  return roots[1] or parent
end

local function trim(text)
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function split_first(text, sep, max_fields)
  local fields = {}
  local start = 1
  while #fields < max_fields - 1 do
    local at = text:find(sep, start, true)
    if not at then break end
    fields[#fields + 1] = text:sub(start, at - 1)
    start = at + #sep
  end
  fields[#fields + 1] = text:sub(start)
  return fields
end

local function parse_track(track)
  local ahead, behind = 0, 0
  if trim(track) == "[gone]" then return ahead, behind, true end
  for part in trim(track):gmatch("[^,]+") do
    local kind, count = part:match("(%a+)%s+(%d+)")
    if kind == "ahead" then ahead = tonumber(count)
    elseif kind == "behind" then behind = tonumber(count) end
  end
  return ahead, behind, false
end

-- Remote names may contain slashes ("team/origin/topic"), so the longest
-- configured remote matching a prefix wins; without a match the first
-- segment is treated as the remote.
local function split_remote(name, remotes)
  local best_remote, best_local = nil, nil
  for _, remote in ipairs(remotes) do
    if name:sub(1, #remote + 1) == remote .. "/" and (not best_remote or #remote > #best_remote) then
      best_remote, best_local = remote, name:sub(#remote + 2)
    end
  end
  if best_local then return best_remote, best_local end
  local remote, local_name = name:match("^([^/]+)/(.+)$")
  return remote, local_name
end

local function display_size(bytes)
  if not bytes then return "—" end
  if bytes < 1024 then return string.format("%.0f B", bytes) end
  local units = { "KiB", "MiB", "GiB", "TiB", "PiB" }
  for index, unit in ipairs(units) do
    bytes = bytes / 1024
    if bytes < 1024 or index == #units then
      return string.format("%.1f %s", bytes, unit)
    end
  end
end

local function fuzzy_match(query, text)
  local at = 1
  for index = 1, #query do
    local found = text:find(query:sub(index, index), at, true)
    if not found then return false end
    at = found + 1
  end
  return true
end

local function parse_worktrees_z(output)
  local paths = {}
  local worktree = nil
  for field in output:gmatch("[^%z]+") do
    local key, value = field:match("^(%S+) ?(.*)$")
    if key == "worktree" then
      worktree = value
    elseif key == "branch" and worktree then
      local name = value:match("^refs/heads/(.+)$")
      if name then paths[name] = worktree end
    end
  end
  return paths
end

local function parse_worktrees_plain(output)
  local paths = {}
  local worktree = nil
  for line in output:gmatch("[^\n]+") do
    local path = line:match("^worktree (.+)$")
    local name = line:match("^branch refs/heads/(.+)$")
    if path then worktree = path
    elseif name and worktree then paths[name] = worktree end
  end
  return paths
end

local function delta_text(entry)
  if entry.gone then return "upstream gone" end
  if not entry.is_local or (entry.ahead == 0 and entry.behind == 0) then return "—" end
  local parts = {}
  if entry.behind > 0 then parts[#parts + 1] = "↓" .. entry.behind end
  if entry.ahead > 0 then parts[#parts + 1] = "↑" .. entry.ahead end
  return table.concat(parts, " ")
end

local function show_table(entries, directory, remotes)
  local visible = {}
  local selected = nil
  local query = ""
  local type_filter = "all"
  local sort_field, reverse = "date", false
  local panel, closed = nil, false
  local active = {}

  local local_names = {}
  for _, entry in ipairs(entries) do
    if entry.is_local then local_names[#local_names + 1] = entry.name end
  end

  local function compare(a, b)
    local result
    if sort_field == "name" then
      result = a.name < b.name and -1 or a.name > b.name and 1 or 0
    elseif sort_field == "size" then
      result = (b.size or 0) - (a.size or 0)
      if result == 0 then result = a.name < b.name and -1 or a.name > b.name and 1 or 0 end
    else
      result = (b.ts or 0) - (a.ts or 0)
      if result == 0 then result = a.name < b.name and -1 or a.name > b.name and 1 or 0 end
    end
    return result
  end

  local function sorted_copy(list)
    local out = {}
    for index, entry in ipairs(list) do out[index] = entry end
    table.sort(out, function(a, b) return compare(a, b) < 0 end)
    if reverse then
      local lo, hi = 1, #out
      while lo < hi do
        out[lo], out[hi] = out[hi], out[lo]
        lo, hi = lo + 1, hi - 1
      end
    end
    return out
  end

  local function refilter()
    local lowered = query:lower()
    local substring_tier, fuzzy_tier = {}, {}
    for _, entry in ipairs(entries) do
      local type_ok = type_filter == "all"
        or (type_filter == "local" and entry.is_local)
        or (type_filter == "remote" and not entry.is_local)
      if type_ok then
        local name = entry.name:lower()
        if lowered == "" or name:find(lowered, 1, true) then
          substring_tier[#substring_tier + 1] = entry
        elseif fuzzy_match(lowered, name) then
          fuzzy_tier[#fuzzy_tier + 1] = entry
        end
      end
    end
    -- Substring matches keep the active ordering ahead of
    -- subsequence-only fuzzy matches.
    visible = sorted_copy(substring_tier)
    for _, entry in ipairs(sorted_copy(fuzzy_tier)) do
      visible[#visible + 1] = entry
    end
    local found = false
    for _, entry in ipairs(visible) do
      if entry == selected then found = true end
    end
    if not found then selected = visible[1] end
  end

  local function redraw()
    if panel and not closed then
      refilter()
      panel:redraw()
    end
  end

  local function run(binary, args, timeout, callback, stdin)
    if closed then return end
    local opts = { timeout_ms = timeout, max_output_bytes = 512 * 1024, env = { LC_ALL = "C" } }
    if stdin then opts.stdin = stdin end
    local handle
    handle = system.exec_async(binary, args, opts, function(result)
      active[handle] = nil
      if not closed then callback(result) end
    end)
    active[handle] = true
  end

  local function sort_by(field)
    if sort_field == field then
      reverse = not reverse
    else
      sort_field, reverse = field, false
    end
    redraw()
  end

  local function checkout(entry)
    if switching or not entry then return end
    if entry.current then
      ttt.notify("Already on branch: " .. entry.name)
      return
    end
    switching = true
    ttt.close_dialog()
    local function git_async(args, callback)
      system.exec_async("git", args, {
        timeout_ms = 120000, max_output_bytes = 512 * 1024, env = { LC_ALL = "C" },
      }, callback)
    end
    local function done(branch)
      switching = false
      if ttt.refresh_changes then ttt.refresh_changes() end
      ttt.notify("Checked out " .. branch)
    end
    local function failed(detail)
      switching = false
      ttt.notify("Could not switch branch: " .. trim(detail), "error")
    end
    local function switch(args, branch, on_error)
      git_async({ "-C", directory, "switch", unpack(args) }, function(result)
        if result.exit_code == 0 then
          done(branch)
        else
          on_error(result)
        end
      end)
    end
    if entry.is_local then
      switch({ entry.name }, entry.name, function(result) failed(result.stderr) end)
      return
    end
    local remote, base = split_remote(entry.name, remotes)
    if not base then
      failed("unknown remote branch " .. entry.name)
      return
    end
    switch({ "-c", base, "--track", entry.name }, base, function(tracked)
      git_async({ "-C", directory, "show-ref", "--verify", "--quiet", "refs/heads/" .. base }, function(exists)
        local remote_configured = false
        for _, name in ipairs(remotes) do if name == remote then remote_configured = true end end
        if exists.exit_code == 0 or remote_configured then
          -- The tracked attempt already created the branch (for
          -- example a failing post-checkout hook) or the remote is
          -- configured but its refspec does not cover this ref:
          -- keep the original diagnostic instead of masking it.
          failed(tracked.stderr)
        else
          switch({ "-c", base, entry.name }, base, function(result) failed(result.stderr) end)
        end
      end)
    end)
  end

  local function copy_branch(entry)
    if not entry or not ttt.clipboard_write then
      ttt.notify("Copying is not available in this TTT version.", "warn")
      return
    end
    local ok, err = pcall(ttt.clipboard_write, entry.name)
    if ok then
      ttt.notify("Copied branch: " .. entry.name)
    else
      ttt.notify("Could not copy branch: " .. tostring(err), "error")
    end
  end

  local function inspect(entry, done_inspect)
    if entry.worktree_path then
      run("git", { "--no-optional-locks", "-C", entry.worktree_path, "status", "--porcelain" }, 8000, function(result)
        if result.exit_code == 0 then
          entry.worktree_status = result.stdout == "" and "clean" or "dirty"
        else
          entry.worktree_status = "unknown"
        end
        entry.row[5] = entry.worktree_status
        redraw()
      end)
      run("du", { "-sx", "-B1", "--exclude=.git", "--", entry.worktree_path }, 15000, function(result)
        local size = result.stdout:match("^(%d+)\t")
        if size then entry.size = tonumber(size) end
        entry.row[7] = display_size(entry.size)
        redraw()
        done_inspect()
      end)
      return
    end
    local args = { "-C", directory, "rev-list", "--objects", "refs/heads/" .. entry.name }
    if #local_names > 1 then
      args[#args + 1] = "--not"
      for _, name in ipairs(local_names) do
        if name ~= entry.name then args[#args + 1] = "refs/heads/" .. name end
      end
    end
    run("git", args, 15000, function(result)
      if result.exit_code ~= 0 then
        entry.row[7] = "—"
        done_inspect()
        return
      end
      local ids = {}
      for line in result.stdout:gmatch("[^\n]+") do
        local id = line:match("^(%S+)")
        if id then ids[#ids + 1] = id end
      end
      if #ids == 0 then
        entry.size = 0
        entry.row[7] = display_size(0)
        done_inspect()
        return
      end
      run("git", { "-C", directory, "cat-file", "--batch-check=%(objectname) %(objectsize)" },
        15000, function(check)
          local total = 0
          for line in check.stdout:gmatch("[^\n]+") do
            local size = line:match("%S+%s+(%d+)$")
            if size then total = total + tonumber(size) end
          end
          if check.exit_code == 0 then entry.size = total end
          entry.row[7] = display_size(entry.size)
          redraw()
          done_inspect()
        end, table.concat(ids, "\n"))
    end)
  end

  local branch_width = 20
  local delta_width = 10
  for index, entry in ipairs(entries) do
    entry.index = index
    branch_width = math.max(branch_width, #entry.name)
    local delta = delta_text(entry)
    delta_width = math.max(delta_width, #delta)
    entry.worktree_status = "—"
    if entry.is_local and entry.worktree_path then entry.worktree_status = "…" end
    entry.row = {
      entry.current and "✓" or "",
      entry.name,
      entry.is_local and "local" or "remote",
      delta,
      entry.worktree_status,
      entry.date ~= "" and entry.date or "—",
      entry.is_local and "…" or "—",
      entry.subject,
    }
  end

  local opened = ttt.open_dialog({
    title = "Checkout Branch",
    width = 110,
    height = math.min(34, #entries + 9),
    render = function(view)
      panel = view
      refilter()
      view:input({
        placeholder = "Filter branches…",
        autofocus = true,
        value = query,
        on_submit = function() checkout(selected) end,
        on_change = function(text)
          local lowered = text:lower()
          for _, prefix in ipairs({ { "local:", "local" }, { "remote:", "remote" }, { "all:", "all" } }) do
            if lowered:sub(1, #prefix[1]) == prefix[1] then
              type_filter = prefix[2]
              text = text:sub(#prefix[1] + 1)
              break
            end
          end
          query = text
          redraw()
        end,
      })
      local rows, displayed, selected_index = {}, {}, 1
      for index, entry in ipairs(visible) do
        displayed[index] = entry
        rows[index] = entry.row
        if entry == selected then selected_index = index end
      end
      view:table({
        columns = {
          { label = "", width = 1 },
          { label = "Branch", width = branch_width },
          { label = "Type", width = 6 },
          { label = "Upstream", width = delta_width },
          { label = "Worktree", width = 8 },
          { label = "Date", width = 10 },
          { label = "Size", width = 10, align = "right" },
          { label = "Subject" },
        },
        rows = rows,
        selected = selected_index,
        on_select = function(index)
          selected = displayed[index]
          redraw()
        end,
        on_activate = function(index) checkout(displayed[index]) end,
        node_menu = {
          { label = "Checkout branch", command = "checkout" },
          { label = "Copy branch", command = "copy_branch" },
        },
        on_command = function(command, index)
          if command == "checkout" then
            checkout(displayed[index])
          elseif command == "copy_branch" then
            copy_branch(displayed[index])
          end
        end,
      })
      local direction = (sort_field ~= "name") ~= reverse and "descending" or "ascending"
      view:label({
        text = string.format("Sort: %s %s · %s · Enter switches", sort_labels[sort_field], direction, type_filter),
        style = "muted",
      })
      view:hstack({
        gap = 1,
        render = function(actions)
          for _, filter in ipairs({ "all", "local", "remote" }) do
            actions:button({
              label = filter:sub(1, 1):upper() .. filter:sub(2),
              style = type_filter == filter and "inverse" or "filled",
              on_click = function()
                type_filter = filter
                redraw()
              end,
            })
          end
          for _, field in ipairs({ "date", "name", "size" }) do
            local label = field == "date" and "D date" or field == "name" and "N name" or "S size"
            actions:button({
              label = label,
              style = sort_field == field and "inverse" or "filled",
              on_click = function() sort_by(field) end,
            })
          end
        end,
      })
    end,
    on_close = function()
      closed = true
      for handle in pairs(active) do handle:cancel() end
    end,
  })
  if not opened then return end

  local next_index = 1
  local function next_entry()
    while next_index <= #entries do
      local entry = entries[next_index]
      next_index = next_index + 1
      if entry.is_local then
        inspect(entry, next_entry)
        return
      end
    end
  end
  for _ = 1, math.min(4, #entries) do next_entry() end
end

local function show_picker()
  if busy or switching then return end
  busy = true
  automation.run("session", "", function(session, err)
    local directory = session and repository_directory(session)
    if err or not directory then
      busy = false
      ttt.notify("Open a Git project to pick a branch.", "warn")
      return
    end

    local refs_result, current, remotes, worktree_paths
    local remaining = 4
    local function ready()
      remaining = remaining - 1
      if remaining > 0 then return end
      busy = false
      if not refs_result or refs_result.exit_code ~= 0 then
        local detail = refs_result and trim(refs_result.stderr) or "git failed"
        ttt.notify("Could not list branches: " .. detail, "error")
        return
      end
      remotes = remotes or {}
      local entries = {}
      local seen = {}
      for line in refs_result.stdout:gmatch("[^\n]+") do
        local fields = split_first(line, "\t", 6)
        local refname = fields[1] or ""
        local local_name = refname:match("^refs/heads/(.+)$")
        local remote_name = refname:match("^refs/remotes/(.+)$")
        local name = local_name or remote_name
        if name then
          local entry = {
            name = name,
            is_local = local_name ~= nil,
            upstream = trim(fields[2] or ""),
            ts = tonumber(fields[4]),
            date = trim(fields[5] or ""),
            subject = trim(fields[6] or ""):gsub("%c", " "),
          }
          entry.ahead, entry.behind, entry.gone = parse_track(fields[3] or "")
          if local_name then
            entry.current = name == current
            seen[name] = true
            entries[#entries + 1] = entry
          else
            local _, base = split_remote(name, remotes)
            if base and base ~= "HEAD" and not seen[base] then
              entries[#entries + 1] = entry
            end
          end
        end
      end
      if #entries == 0 then
        ttt.notify("No branches found.", "warn")
        return
      end
      for _, entry in ipairs(entries) do
        if entry.is_local and worktree_paths then
          entry.worktree_path = worktree_paths[entry.name]
        end
      end
      show_table(entries, directory, remotes)
    end

    local exec_opts = { timeout_ms = 10000, max_output_bytes = 2 * 1024 * 1024, env = { LC_ALL = "C" } }
    system.exec_async("git", {
      "-C", directory, "for-each-ref",
      "--format=%(refname)%09%(upstream:short)%09%(upstream:track)%09%(committerdate:unix)%09%(committerdate:short)%09%(subject)",
      "refs/heads/", "refs/remotes/",
    }, exec_opts, function(result)
      refs_result = result
      ready()
    end)
    system.exec_async("git", { "-C", directory, "symbolic-ref", "-q", "HEAD" }, exec_opts, function(result)
      if result.exit_code == 0 then
        current = trim(result.stdout):match("^refs/heads/(.+)$")
      end
      ready()
    end)
    system.exec_async("git", { "-C", directory, "remote" }, exec_opts, function(result)
      remotes = {}
      if result.exit_code == 0 then
        for line in result.stdout:gmatch("[^\n]+") do
          local name = trim(line)
          if name ~= "" then remotes[#remotes + 1] = name end
        end
      end
      ready()
    end)
    local worktree_args = { "-C", directory, "worktree", "list", "--porcelain", "-z" }
    local function worktrees_done(result)
      if result.exit_code ~= 0 and result.stderr:find("unknown switch", 1, true) then
        worktree_args[#worktree_args] = nil
        system.exec_async("git", worktree_args, exec_opts, function(plain)
          worktree_paths = plain.exit_code == 0 and parse_worktrees_plain(plain.stdout) or {}
          ready()
        end)
        return
      end
      worktree_paths = result.exit_code == 0 and parse_worktrees_z(result.stdout) or {}
      ready()
    end
    system.exec_async("git", worktree_args, exec_opts, worktrees_done)
  end)
end

ttt.register({
  commands = { { id = "gitBranches.pick", title = "Checkout Branch", handler = show_picker } },
  keybindings = { { key = "ctrl+k g", command = "gitBranches.pick" } },
})

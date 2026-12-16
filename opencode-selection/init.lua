local ttt = require("ttt")
local editor = require("ttt.editor")
local json = require("ttt.json")
local system = require("ttt.system")

local new_session = "new"

-- HTTP client for the OpenCode V1 transport (see api_v1 below). The module
-- table is empty when the network.http permission is not granted, and the
-- require itself fails on TTT versions without the network API.
local ok_net, net = pcall(require, "ttt.net")
if not ok_net or type(net) ~= "table" then net = nil end

-- Binary used for every API call. Starts as a PATH lookup; ensure_opencode
-- replaces it with ~/.opencode/bin/opencode (with the user's approval) when
-- "opencode" is not on the PATH of the shell that launched TTT.
local resolved_bin = "opencode"

-- Transport flavour of the resolved binary: "v2" talks `opencode api` to
-- the V2 background service; "v1" talks HTTP to a local `opencode serve`
-- process spawned for the occasion (V1 has no `api` command).
local opencode_mode = "v2"

local function url_encode(value)
  return (value:gsub("[^%w%-%._~]", function(char)
    return string.format("%%%02X", char:byte())
  end))
end

local function url_decode(value)
  value = value:gsub("%+", " ")
  return (value:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function parse_query(query)
  local params = {}
  if type(query) ~= "string" or query == "" then return params end
  for pair in query:gmatch("[^&]+") do
    local key, value = pair:match("^([^=]*)=(.*)$")
    if key then params[url_decode(key)] = url_decode(value) end
  end
  return params
end

local function first_line(text)
  if type(text) ~= "string" then return "" end
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= "" then return trimmed end
  end
  return ""
end

local function truncate(text, limit)
  if #text <= limit then return text end
  local cut = limit
  while cut > 1 do
    local b = text:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  return text:sub(1, cut) .. "…"
end

-- Standard base64. crypto.base64_encode where available; the pure-Lua
-- fallback keeps older TTT versions (no helper) working for the short
-- Basic-auth credentials built below.
local function base64_encode(data)
  if crypto and crypto.base64_encode then return crypto.base64_encode(data) end
  local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local out, i = {}, 1
  while i <= #data do
    local a = data:byte(i)
    local b = data:byte(i + 1)
    local c = data:byte(i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    out[#out + 1] = chars:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
      .. chars:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
      .. (b and chars:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "=")
      .. (c and chars:sub(n % 64 + 1, n % 64 + 1) or "=")
    i = i + 3
  end
  return table.concat(out)
end

-- Turns a failed CLI run into a message worth showing. The CLI prints the
-- server's error body (JSON with a "message") on stdout and its own failure
-- ("HTTP 404 Not Found", a spawn error, a stack trace's first line) on
-- stderr; either is far more actionable than guessing at the cause.
local function api_error(result)
  if result.timed_out then return "OpenCode timed out." end
  local detail
  if type(result.stdout) == "string" and result.stdout ~= "" then
    local ok, decoded = pcall(json.decode, result.stdout)
    if ok and type(decoded) == "table" then
      detail = decoded
      if type(decoded.message) == "string" and decoded.message ~= "" then
        return decoded.message, decoded
      end
    end
  end
  local line = truncate(first_line(result.stderr), 180)
  if line ~= "" then return "OpenCode request failed: " .. line, detail end
  if detail and type(detail._tag) == "string" then
    return "OpenCode request failed: " .. detail._tag, detail
  end
  return "OpenCode request failed. Check that opencode is on TTT's PATH and its service is available.", detail
end

-- Diagnostics go to TTT's OUTPUT panel (prefixed [opencode-selection]);
-- the plugin never logs selection or prompt text, only paths and errors.
local function plog(level, message)
  if ttt.log then pcall(ttt.log, level, message) end
end

-- The directory TTT was launched from, or nil when $PWD is unusable.
-- (Up here because the V1 server spawn below uses it as its cwd.)
local function process_cwd()
  local ok, pwd = pcall(system.env, "PWD")
  if ok and type(pwd) == "string" and pwd:sub(1, 1) == "/" then return pwd end
  return nil
end

-- OpenCode V1 transport -----------------------------------------------------
-- V1 (1.x) has no `api` command, but the same binary serves an HTTP API
-- (`opencode serve`). ensure_v1_server spawns one on a random loopback
-- port with a random password (OPENCODE_SERVER_PASSWORD) and talks to it
-- through ttt.net; api_v1 translates the dialog's V2-shaped requests
-- onto the V1 endpoints and shapes the replies back. The server is
-- reused across calls and killed by TTT when the plugin is unloaded.

local v1_proc, v1_base, v1_password
local v1_starting = nil

local function v1_headers()
  return {
    Authorization = "Basic " .. base64_encode("opencode:" .. tostring(v1_password)),
    ["Content-Type"] = "application/json",
  }
end

local function ensure_v1_server(done)
  if v1_base then done(true); return end
  if v1_starting then
    v1_starting[#v1_starting + 1] = done
    return
  end
  if not (net and net.get_async and net.post_async) then
    done(false, "OpenCode V1 support needs TTT's HTTP API (the network.http permission for 127.0.0.1). Reinstall or re-approve the plugin, or upgrade OpenCode to V2.")
    return
  end
  if not system.spawn then
    done(false, "OpenCode V1 was found, but this TTT version cannot spawn a local OpenCode server. Upgrade TTT, or upgrade OpenCode to V2.")
    return
  end

  v1_starting = { done }
  v1_password = (crypto.random_bytes and crypto.random_bytes(16)) or crypto.uuid()
  -- A random ephemeral-range port: V1 treats --port 0 as its default
  -- (4096), which a running V1 TUI/server may already hold.
  local port_seed = (crypto.random_bytes and crypto.random_bytes(2)) or crypto.uuid():gsub("%D", ""):sub(-4)
  local v1_port = tostring(20000 + ((tonumber(port_seed, 16) or 0) % 20000))
  local stdout_buf, stderr_tail = "", ""
  local settled = false

  local function finish(ok, err)
    if settled then return end
    settled = true
    local callbacks = v1_starting
    v1_starting = nil
    if not ok then v1_base, v1_proc, v1_password = nil, nil, nil end
    for _, cb in ipairs(callbacks or {}) do cb(ok, err) end
  end

  local function schedule(fn)
    if ttt.set_timeout then ttt.set_timeout(500, fn) else fn() end
  end

  local poll_health
  poll_health = function(attempts)
    if settled then return end
    net.get_async(v1_base .. "/global/health", { headers = v1_headers() }, function(resp)
      if settled then return end
      if resp and resp.status == 200 then
        plog("info", "OpenCode V1 server ready at " .. v1_base)
        finish(true)
      elseif attempts > 0 then
        schedule(function() poll_health(attempts - 1) end)
      else
        finish(false, "The OpenCode V1 server at " .. tostring(v1_base) .. " did not become ready. " .. truncate(first_line(stderr_tail), 120))
      end
    end)
  end

  local proc, spawn_err = system.spawn(resolved_bin, {
    args = { "serve", "--hostname", "127.0.0.1", "--port", v1_port },
    cwd = process_cwd(),
    env = { OPENCODE_SERVER_PASSWORD = v1_password },
    on_stdout = function(chunk)
      stdout_buf = stdout_buf .. chunk
      local port = stdout_buf:match("listening on http://127%.0%.0%.1:(%d+)")
      if port and not settled and not v1_base then
        v1_base = "http://127.0.0.1:" .. port
        poll_health(40)
      end
    end,
    on_stderr = function(chunk)
      stderr_tail = (stderr_tail .. chunk):sub(-512)
    end,
    on_exit = function(code)
      if v1_starting and not settled then
        finish(false, "The OpenCode V1 server exited (code " .. tostring(code) .. ") before listening: " .. truncate(first_line(stderr_tail), 180))
      elseif v1_base then
        plog("warn", "OpenCode V1 server exited (code " .. tostring(code) .. "); the next request starts a new one")
        v1_base, v1_proc, v1_password = nil, nil, nil
      end
    end,
  })
  if not proc then
    finish(false, "The OpenCode V1 server could not be started: " .. tostring(spawn_err))
    return
  end
  v1_proc = proc
  plog("info", "starting OpenCode V1 server with " .. resolved_bin)
  if ttt.set_timeout then
    ttt.set_timeout(30000, function()
      if not settled then
        if v1_proc then pcall(function() v1_proc:kill() end) end
        finish(false, "The OpenCode V1 server did not start listening within 30 seconds. " .. truncate(first_line(stderr_tail), 120))
      end
    end)
  end
end

-- One V1 HTTP round trip. done(decoded, err, detail, status): decoded is
-- the JSON body (nil for empty bodies such as 204), err/detail mirror the
-- V2 transport's (message, decoded-error-table) so callers stay shared.
local function v1_request(method, path, body, done)
  local url = v1_base .. path
  local function on_response(resp)
    if not resp or resp.status == 0 or resp.error then
      local err = "OpenCode request failed: " .. truncate(tostring(resp and resp.error or "no response"), 180)
      plog("error", resolved_bin .. " " .. method .. " " .. path .. " failed: " .. err)
      done(nil, err)
      return
    end
    if resp.status >= 400 then
      local detail, message
      local ok, decoded = pcall(json.decode, resp.body or "")
      if ok and type(decoded) == "table" then
        detail = decoded
        message = (type(decoded.data) == "table" and decoded.data.message) or decoded.message
      end
      local err = (type(message) == "string" and message ~= "")
        and message or ("OpenCode request failed (HTTP " .. resp.status .. ").")
      plog("error", resolved_bin .. " " .. method .. " " .. path .. " failed (HTTP " .. resp.status .. "): " .. err)
      done(nil, err, detail, resp.status)
      return
    end
    local decoded
    if resp.body and resp.body ~= "" then
      local ok, parsed = pcall(json.decode, resp.body)
      if ok then decoded = parsed end
    end
    done(decoded, nil, nil, resp.status)
  end
  if method == "get" then
    net.get_async(url, { headers = v1_headers() }, on_response)
  else
    net.post_async(url, { headers = v1_headers(), body = json.encode(body or {}) }, on_response)
  end
end

-- dialog session id -> V1 instance directory, learned from list/create
-- replies; prompt_async needs it to address the right instance.
local v1_session_dirs = {}
-- Limit of the last full session-list query: the dialog's Load-more
-- request carries only our cursor token, so the page size is remembered.
local v1_last_limit = 50

local function api_v1(method, path, body, done)
  local route, query = path:match("^([^?]+)%??(.*)$")
  local params = parse_query(query)

  if method == "get" and route == "/api/location" then
    local directory = params["location[directory]"] or ""
    v1_request("get", "/project/current?directory=" .. url_encode(directory), nil, function(project, err)
      if type(project) ~= "table" or type(project.id) ~= "string" then
        if err then done(nil, err) else done(nil, "Location not found.", { _tag = "LocationNotFoundError" }) end
        return
      end
      -- V1 instances are per-directory, so the requested directory is the
      -- project directory here (not the git worktree root).
      done({ project = { id = project.id, directory = directory } })
    end)
    return
  end

  if method == "get" and route == "/api/session" then
    local limit = tonumber(params.limit) or v1_last_limit
    local start = tonumber(params.cursor) or 0
    v1_last_limit = limit
    -- /experimental/session lists across instance directories (the plain
    -- /session list is per-directory); fetch one extra row to know
    -- whether a next page exists, and mint the cursor as a plain offset.
    local q = "/experimental/session?limit=" .. (limit + 1) .. "&start=" .. start
    if params.parentID == "null" then q = q .. "&roots=true" end
    if params.archived == "false" then q = q .. "&archived=false" end
    v1_request("get", q, nil, function(sessions, err, detail)
      if type(sessions) ~= "table" then
        done(nil, err or "OpenCode returned no session list.", detail)
        return
      end
      local data = {}
      for _, session in ipairs(sessions) do
        if #data >= limit then break end
        if type(session) == "table" and type(session.id) == "string" then
          if type(session.directory) == "string" then v1_session_dirs[session.id] = session.directory end
          data[#data + 1] = {
            id = session.id,
            title = session.title,
            projectID = session.projectID,
            location = { directory = session.directory },
          }
        end
      end
      local cursor = {}
      if #sessions > limit then cursor.next = tostring(start + limit) end
      done({ data = data, cursor = cursor })
    end)
    return
  end

  if method == "post" and route == "/api/session" then
    local directory = (type(body.location) == "table" and body.location.directory) or ""
    local payload = {}
    if body.title then payload.title = body.title end
    v1_request("post", "/session?directory=" .. url_encode(directory), payload, function(session, err, detail)
      if type(session) ~= "table" or type(session.id) ~= "string" then
        done(nil, err or "OpenCode did not confirm session creation.", detail)
        return
      end
      if type(session.directory) == "string" then v1_session_dirs[session.id] = session.directory end
      done({ data = {
        id = session.id,
        title = session.title,
        projectID = session.projectID,
        location = { directory = session.directory },
      } })
    end)
    return
  end

  local prompt_sid = method == "post" and route:match("^/api/session/([^/]+)/prompt$")
  if prompt_sid then
    local sid = url_decode(prompt_sid)
    local text = body.text or (type(body.prompt) == "table" and body.prompt.text) or ""
    local payload = { parts = { { type = "text", text = text } } }
    if type(body.id) == "string" and body.id ~= "" then payload.messageID = body.id end
    if #json.encode(payload) > 100 * 1024 then
      done(nil, "Selection and prompt are too large. Try a smaller selection.")
      return
    end
    local q = "/session/" .. url_encode(sid) .. "/prompt_async"
    if v1_session_dirs[sid] then q = q .. "?directory=" .. url_encode(v1_session_dirs[sid]) end
    v1_request("post", q, payload, function(_, err, detail)
      if err then done(nil, err, detail); return end
      done({ data = { id = sid } })
    end)
    return
  end

  done(nil, "Unsupported OpenCode V1 request: " .. method .. " " .. path)
end

local function api_v2(method, path, body, done)
  local args = { "api", method, path }
  if body then
    local data = json.encode(body)
    -- Linux limits a single command-line argument independently of argv as a whole.
    if #data > 100 * 1024 then
      done(nil, "Selection and prompt are too large. Try a smaller selection.")
      return
    end
    args[#args + 1] = "--data"
    args[#args + 1] = data
  end

  system.exec_async(resolved_bin, args, { timeout_ms = 20000, max_output_bytes = 2 * 1024 * 1024 }, function(result)
    if result.exit_code ~= 0 then
      local err, detail = api_error(result)
      plog("error", resolved_bin .. " " .. method .. " " .. path .. " failed (exit " .. tostring(result.exit_code) .. "): " .. err)
      done(nil, err, detail)
      return
    end
    local ok, response = pcall(json.decode, result.stdout)
    if not ok or type(response) ~= "table" then
      done(nil, "OpenCode returned an invalid response.")
      return
    end
    done(response)
  end)
end

local function api(method, path, body, done)
  if opencode_mode == "v1" then
    api_v1(method, path, body, done)
  else
    api_v2(method, path, body, done)
  end
end

-- True when the binary could not be started at all (TTT reports spawn
-- failures with exit_code -1 and the OS error on stderr), as opposed to the
-- CLI running and the request failing.
local function spawn_not_found(result)
  if result.timed_out or result.cancelled then return false end
  local stderr = result.stderr or ""
  return stderr:find("executable file not found", 1, true) ~= nil
    or stderr:find("no such file or directory", 1, true) ~= nil
end

-- OpenCode V1 (1.x) has no `api` subcommand: invoked with one it prints
-- its help text (logo, then "opencode completion") to stderr and exits 1.
local function looks_like_v1(result)
  local text = (result.stdout or "") .. "\n" .. (result.stderr or "")
  return text:find("opencode completion", 1, true) ~= nil
    or text:find("generate shell completion script", 1, true) ~= nil
end

local function binary_version(binary, cb)
  local handle = system.exec_async(binary, { "--version" },
    { timeout_ms = 10000, max_output_bytes = 64 * 1024 }, function(result)
      cb(result.exit_code == 0 and first_line(result.stdout) or "")
    end)
  if handle == nil then cb("") end
end

-- Classifies a binary by its --version output: V1 prints a bare "1.18.35",
-- V2 prints "opencode v2.5.1". cb(kind, version) with kind "v1", "v2",
-- "missing" (could not be started) or "unknown" (unparseable output --
-- callers fall back to probing the `api` command, as before).
local function classify_binary(binary, cb)
  local handle = system.exec_async(binary, { "--version" },
    { timeout_ms = 10000, max_output_bytes = 64 * 1024 }, function(result)
      if spawn_not_found(result) then
        cb("missing", "")
        return
      end
      local version = result.exit_code == 0 and first_line(result.stdout) or ""
      local major = tonumber(version:match("(%d+)%.%d+%.%d+"))
      if major == 1 then
        cb("v1", version)
      elseif major and major >= 2 then
        cb("v2", version)
      else
        cb("unknown", version)
      end
    end)
  if handle == nil then cb("unknown", "") end
end

local opencode_resolved = false

-- Resolves the OpenCode binary before the dialog opens: request_exec shows
-- TTT's own approval dialog, which cannot be shown while ours is up. PATH
-- is tried first. A V2 binary is used through `opencode api`; a V1 binary
-- (no `api` command) is used through a spawned local server (api_v1), with
-- a V2 binary at the official install location under ~/.opencode/bin
-- preferred when approval for it is granted. done(bin) on success,
-- done(nil, message) when no usable binary exists; `why` explains the
-- PATH failure for that final message.
local function ensure_opencode(done)
  if opencode_resolved then
    done(resolved_bin)
    return
  end

  local function use_v2(binary)
    resolved_bin = binary
    opencode_mode = "v2"
    opencode_resolved = true
    plog("info", "using OpenCode V2 at " .. binary)
    done(binary)
  end

  local function use_v1(binary)
    resolved_bin = binary
    opencode_mode = "v1"
    ensure_v1_server(function(ok, err)
      if ok then
        opencode_resolved = true
        plog("info", "using OpenCode V1 at " .. binary)
        done(binary)
      else
        opencode_mode = "v2"
        done(nil, err)
      end
    end)
  end

  -- Probes the V2 `api` command. cb("v2") also covers "the binary runs but
  -- the request failed" (a service/HTTP failure then surfaces on the real
  -- request, as before); cb("v1") means it answered with V1 help text.
  local function probe_v2(binary, cb)
    local handle, exec_err = system.exec_async(binary, { "api", "get", "/api/info" },
      { timeout_ms = 15000, max_output_bytes = 1024 * 1024 }, function(result)
        if result.exit_code == 0 or not (spawn_not_found(result) or looks_like_v1(result)) then
          cb("v2")
        elseif spawn_not_found(result) then
          cb("missing")
        else
          cb("v1")
        end
      end)
    if handle == nil then
      done(nil, "OpenCode could not be started: " .. tostring(exec_err))
    end
  end

  -- Offers ~/.opencode/bin/opencode for approval. on_unavailable(message)
  -- runs when the candidate cannot be used (no $HOME, no approval support,
  -- denied, or not startable); message is the full report for the caller.
  local function try_candidate(why, on_unavailable)
    local function unavailable(reason)
      local message = why .. reason
      plog("warn", message)
      on_unavailable(message)
    end
    local ok_home, home = pcall(system.env, "HOME")
    if not ok_home or type(home) ~= "string" or home == "" then
      unavailable("$HOME is not set, so the usual install location cannot be probed. Add opencode to the PATH of the shell that launches TTT.")
      return
    end
    local candidate = home:gsub("/+$", "") .. "/.opencode/bin/opencode"
    local hint = "Add ~/.opencode/bin to the PATH of the shell that launches TTT."
    if not system.request_exec then
      unavailable("TTT cannot approve a binary by path. " .. hint)
      return
    end
    plog("warn", why .. "Trying " .. candidate .. " instead.")
    local asked, req_err = system.request_exec(candidate, function(granted)
      if not granted then
        unavailable("Access to " .. candidate .. " was denied. " .. hint)
        return
      end
      local function candidate_failed_to_start()
        unavailable("The approved binary at " .. candidate .. " could not be started. " .. hint)
      end
      classify_binary(candidate, function(kind)
        if kind == "v1" then
          use_v1(candidate)
        elseif kind == "missing" then
          candidate_failed_to_start()
        else
          probe_v2(candidate, function(cls)
            if cls == "v2" then
              use_v2(candidate)
            elseif cls == "missing" then
              candidate_failed_to_start()
            else
              use_v1(candidate)
            end
          end)
        end
      end)
    end)
    if asked == nil then
      unavailable("Access to " .. candidate .. " could not be requested: " .. tostring(req_err) .. ". " .. hint)
    end
  end

  local function try_candidate_or_fail(why)
    try_candidate(why, function(message) done(nil, message) end)
  end

  -- PATH already gave a usable V1 binary: a candidate V2 is preferred,
  -- but any candidate failure just falls back to that V1 binary.
  local function try_candidate_or_path_v1(why)
    try_candidate(why, function(message)
      plog("warn", message .. " Falling back to the V1 binary on PATH.")
      use_v1("opencode")
    end)
  end

  local function path_v1_why(version)
    return "OpenCode V2 is preferred, but `opencode` on TTT's PATH is V1" .. (version ~= "" and " (version " .. version .. ")" or "") .. ", which has no `api` command. "
  end

  classify_binary("opencode", function(kind, version)
    if kind == "v2" then
      probe_v2("opencode", function(cls)
        if cls == "v2" then
          use_v2("opencode")
        elseif cls == "missing" then
          try_candidate_or_fail("OpenCode was not found on TTT's PATH. ")
        else
          try_candidate_or_path_v1(path_v1_why(version))
        end
      end)
    elseif kind == "v1" then
      try_candidate_or_path_v1(path_v1_why(version))
    elseif kind == "missing" then
      try_candidate_or_fail("OpenCode was not found on TTT's PATH. ")
    else
      -- Unparseable --version: fall back to probing `api` (the pre-V1
      -- behaviour), classifying a help-text answer as V1.
      probe_v2("opencode", function(cls)
        if cls == "v2" then
          use_v2("opencode")
        elseif cls == "missing" then
          try_candidate_or_fail("OpenCode was not found on TTT's PATH. ")
        else
          binary_version("opencode", function(v)
            try_candidate_or_path_v1(path_v1_why(v))
          end)
        end
      end)
    end
  end)
end

local function read_clipboard()
  if not ttt.clipboard_read then return "" end
  local ok, text = pcall(ttt.clipboard_read)
  return ok and text or ""
end

-- Widgets that own their selection (Markdown Preview's markdown widget)
-- are not reached by editor.copy, but a manual Ctrl+C does copy them.
-- Remember what the last Ctrl+C copied in this session so Ctrl+K A in a
-- panel can use it: capture the clipboard shortly after the keypress
-- (the host copy lands after this listener runs) and keep it only if it
-- actually changed.
local last_copied = nil
local ok_events, events = pcall(require, "ttt.events")
if ok_events and events and events.on and ttt.set_timeout then
  local function capture(before, attempt)
    ttt.set_timeout(attempt == 1 and 100 or 150, function()
      local now = read_clipboard()
      if now ~= before and now:find("%S") then
        last_copied = now
      elseif attempt < 3 then
        capture(before, attempt + 1)
      end
    end)
  end
  events.on("key.press", function(ev)
    if ev.key == "Ctrl-C" then capture(read_clipboard(), 1) end
    return false
  end)
end

local function ask_selection_inner(from_clipboard)
  local path = editor.file_path()
  local directory, source, selection, kind
  if from_clipboard then
    selection = read_clipboard()
    if not selection:find("%S") then
      ttt.notify("Clipboard is empty — copy text first (Ctrl+C), then Ctrl+K V.", "warn")
      return
    end
    if editor.line_count() > 0 and path and path:sub(1, 1) == "/" then
      directory = path:match("^(.*)/[^/]+$")
      if directory == "" then directory = "/" end
    end
    source = "clipboard"
    kind = " (copied text)"
  elseif editor.line_count() == 0 then
    -- Not a buffer tab (Markdown Preview, a diff or another panel): its
    -- selection lives in the panel, not the editor buffer. Do not consult
    -- editor.selection() here at all: for content tabs the editor pane
    -- keeps the previous buffer tab's selection object, so it can report
    -- a stale source fragment (with ActiveCursor at 0,0). Instead,
    -- editor.copy puts the panel selection on the clipboard (like Ctrl+C);
    -- read it back. Widgets that own their selection (Markdown Preview's
    -- markdown widget) are not reached by editor.copy — for those, fall
    -- back to the text the user's last Ctrl+C copied in this session.
    -- The line_count check is what keeps this out of buffer tabs, where
    -- editor.copy with no selection would copy the whole current line
    -- instead.
    local before = read_clipboard()
    if ttt.exec_command then ttt.exec_command("editor.copy") end
    local copied = read_clipboard()
    if copied ~= before and copied:find("%S") then
      selection = copied
      source = tostring(path) .. " (panel selection)"
      kind = ""
    elseif last_copied and copied == last_copied then
      -- editor.copy could not reach the selection (e.g. Markdown
      -- Preview), but the user's last Ctrl+C in this session copied it
      -- and the clipboard still holds exactly that text.
      selection = copied
      source = "clipboard"
      kind = " (copied text)"
    else
      ttt.notify("No selection copied. Select text, copy it with Ctrl+C, then press Ctrl+K A.", "warn")
      return
    end
  else
    local range = editor.selection()
    selection = range.active and editor.selection_text() or ""
    if selection == "" then
      ttt.notify("Select text in the editor first. In panels, use Ctrl+K A there, or copy text (Ctrl+C) and use Ctrl+K V.", "warn")
      return
    end
    if not path or path:sub(1, 1) ~= "/" then
      ttt.notify("Give the file a path before asking OpenCode.", "warn")
      return
    end
    directory = path:match("^(.*)/[^/]+$")
    if directory == "" then directory = "/" end
    source = string.format("%s:%d:%d–%d:%d",
      path, range.start_line, range.start_col, range.end_line, range.end_col)
    kind = " (editor buffer)"
  end
  -- Panel/clipboard modes do not know the source file. Fall back to the
  -- directory TTT was launched from so the dialog can still offer a new
  -- session in that project; if it does not resolve (see below), the
  -- dialog drops back to listing recent sessions across projects.
  local guessed = false
  if not directory then
    directory = process_cwd()
    guessed = directory ~= nil
  end
  local new_title = "TTT: " .. editor.file_name():gsub("%c", " ")
  local items = directory and { { id = new_session, label = "New session in this project" } } or {}
  local labels = directory and { [new_session] = items[1].label } or {}
  -- New session is the default target: typing a prompt and pressing
  -- Enter (or Ctrl+Enter, which the input widget also treats as submit)
  -- creates it without first picking a session in the list.
  local prompt, selected, cursor, project = "", directory and new_session or nil, nil, nil
  -- The session title comes from the user's prompt (first non-empty
  -- line, whitespace collapsed, truncated), not the file name.
  local function session_title()
    for line in (prompt .. "\n"):gmatch("(.-)\n") do
      local t = line:gsub("%c", " "):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
      if t ~= "" then
        local runes, cut = 0, nil
        for i = 1, #t do
          local b = t:byte(i)
          if b < 0x80 or b >= 0xC0 then
            runes = runes + 1
            if runes == 81 then cut = i; break end
          end
        end
        if cut then t = t:sub(1, cut - 1) .. "…" end
        return t
      end
    end
    return new_title
  end
  local panel, request, closing
  local new_session_id, new_session_created
  local loading, sending = true, false
  local listed = false
  local status = directory and "Loading project sessions…" or "Loading sessions…"

  local function update(message)
    status = message
    if panel and not closing then panel:redraw() end
  end

  local function load_page()
    loading = true
    update(directory and "Loading project sessions…" or "Loading sessions…")
    -- Without a project (panel selection) list recent sessions across
    -- projects; the badge shows each session's directory.
    local query = project and ("/api/session?project=" .. url_encode(project.id) .. "&archived=false&parentID=null&limit=50")
      or "/api/session?archived=false&parentID=null&limit=50"
    if cursor then query = "/api/session?cursor=" .. url_encode(cursor) end
    api("get", query, nil, function(response, err)
      if closing then return end
      loading = false
      if not response or type(response.data) ~= "table" then
        update(err or "OpenCode returned no session list.")
        return
      end
      listed = true
      for _, session in ipairs(response.data) do
        if (not project or session.projectID == project.id) and type(session.id) == "string" and not labels[session.id] then
          local title = session.title or "Untitled session"
          local location = session.location and session.location.directory
          local badge = (project and location == project.directory and "this project") or location
          labels[session.id] = title:gsub("%c", " ")
          items[#items + 1] = { id = session.id, label = labels[session.id], badge = badge }
        end
      end
      local next_cursor = response.cursor and response.cursor.next
      cursor = type(next_cursor) == "string" and next_cursor ~= cursor and next_cursor or nil
      if not selected and items[1] then selected = items[1].id end
      update(selected and ("To: " .. labels[selected]) or "Choose a session, then Send.")
    end)
  end

  local function submit()
    if sending or loading then return end
    if (directory and not project) or not selected or (selected == new_session and not project)
        or not prompt:find("%S") then
      update("Choose a session and enter a prompt.")
      return
    end
    local text = prompt .. "\n\nSelected text from " .. source .. kind .. ":\n" .. selection
    if selected == new_session and not new_session_id then
      new_session_id = "ses_ttt_" .. crypto.uuid()
    end
    if not request or request.target ~= selected or request.text ~= text then
      request = {
        target = selected,
        text = text,
        session_id = selected == new_session and new_session_id or selected,
        message_id = "msg_ttt_" .. crypto.uuid(),
      }
    end
    local draft = request
    local payload = { id = draft.message_id, text = text, delivery = "queue" }
    if #json.encode(payload) > 100 * 1024 then
      update("Selection and prompt are too large. Try a smaller selection.")
      return
    end
    sending = true
    update("Sending to OpenCode…")

    local function send()
      api("post", "/api/session/" .. url_encode(draft.session_id) .. "/prompt", payload, function(response, err)
        sending = false
        if not response or type(response.data) ~= "table" then
          update((err or "OpenCode did not confirm receipt.") .. " Send again to retry this draft.")
          return
        end
        if not closing then ttt.close_dialog() end
        ttt.notify("Sent to OpenCode: " .. draft.session_id)
      end)
    end

    if selected ~= new_session or new_session_created then
      send()
      return
    end
    local session = { id = draft.session_id, title = session_title(), location = { directory = project.directory } }
    api("post", "/api/session", session, function(response, err)
      if not response or type(response.data) ~= "table" or type(response.data.id) ~= "string" or response.data.id == "" then
        sending = false
        update((err or "OpenCode did not confirm session creation.") .. " Send again to retry.")
        return
      end
      if response.data.id ~= draft.session_id then
        -- V1 assigns the session id server-side (the requested one is
        -- ignored); adopt the server's id so the prompt below targets
        -- the session that was actually created.
        plog("info", "OpenCode assigned session " .. response.data.id .. " (requested " .. draft.session_id .. ")")
        draft.session_id = response.data.id
      end
      new_session_created = true
      send()
    end)
  end

  local opened = ttt.open_dialog({
    title = "Ask OpenCode",
    width = 96,
    height = 24,
    on_close = function() closing = true end,
    render = function(view)
      panel = view
      view:label(source)
      view:input({
        margin_top = 1,
        placeholder = "What should OpenCode do with the selected text?",
        autofocus = true,
        wrap = true,
        max_rows = 4,
        on_change = function(text) prompt = text end,
        on_submit = submit,
      })
      view:label({ text = status, margin_top = 1 })
      -- height = 1: an hstack without a fixed height measures as a grow
      -- child and would split the dialog's spare height with the list,
      -- pushing the sessions far below the buttons.
      view:hstack({ gap = 2, height = 1, margin_top = 1, render = function(actions)
        actions:button({ label = "Send", on_click = submit })
        if cursor then
          actions:button({ label = "Load more", on_click = function()
            if not loading and not sending then load_page() end
          end })
        end
      end })
      if project or listed then
        view:list({
          margin_top = 1,
          items = items,
          active = selected,
          badge_right = true,
          on_select = function(node)
            if sending then return end
            selected = node.id
            update("To: " .. labels[selected])
          end,
        })
      end
    end,
  })
  if not opened then return end

  if not directory then
    -- Panel selection with no launch directory either: list recent
    -- sessions across projects, with no new-session entry.
    load_page()
    return
  end
  api("get", "/api/location?location%5Bdirectory%5D=" .. url_encode(directory), nil, function(response, err, detail)
    if closing then return end
    if not response or type(response.project) ~= "table"
        or type(response.project.id) ~= "string" or type(response.project.directory) ~= "string" then
      local location_missing = (detail and detail._tag == "LocationNotFoundError")
        or (err and err:find("Location not found", 1, true))
      if guessed or location_missing then
        -- The directory is not an OpenCode location (the launch directory
        -- never became a project, or the file's directory no longer exists,
        -- e.g. a deleted worktree): drop the new-session entry and list
        -- recent sessions instead.
        plog("warn", "location not found for " .. directory .. "; listing recent sessions instead")
        directory = nil
        for i = #items, 1, -1 do
          if items[i].id == new_session then table.remove(items, i) end
        end
        labels[new_session] = nil
        selected = nil
        load_page()
        return
      end
      loading = false
      update(err or "OpenCode could not resolve this project.")
      return
    end
    project = response.project
    load_page()
  end)
end

local function ask_selection(from_clipboard)
  ensure_opencode(function(bin, err)
    if not bin then
      ttt.notify(err or "OpenCode is not available.", "error")
      return
    end
    ask_selection_inner(from_clipboard)
  end)
end

ttt.register({
  commands = {
    { id = "opencode.askSelection", title = "Ask about selection", handler = function() ask_selection(false) end },
    { id = "opencode.askClipboard", title = "Ask about clipboard", handler = function() ask_selection(true) end },
  },
  keybindings = {
    { key = "ctrl+k a", command = "opencode.askSelection" },
    { key = "ctrl+k v", command = "opencode.askClipboard" },
  },
})

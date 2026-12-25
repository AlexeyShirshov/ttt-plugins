local ttt = require("ttt")
local editor = require("ttt.editor")
local json = require("ttt.json")
local storage = require("ttt.storage")
local system = require("ttt.system")

local new_session = "new"

-- HTTP client for the OpenCode V1 transport (see api_v1 below). The module
-- table is empty when the network.http permission is not granted, and the
-- require itself fails on TTT versions without the network API.
local ok_net, net = pcall(require, "ttt.net")
if not ok_net or type(net) ~= "table" then net = nil end

local ok_term, terminal = pcall(require, "ttt.terminal")
if not ok_term or type(terminal) ~= "table" then terminal = nil end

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

-- Basic auth for an explicitly configured OpenCode V1 server.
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

-- Diagnostics go to TTT's OUTPUT panel (prefixed [ask-ai]);
-- the plugin never logs selection or prompt text, only paths and errors.
local function plog(level, message)
  if ttt.log then pcall(ttt.log, level, message) end
end

-- The directory TTT was launched from, or nil when $PWD is unusable.
local function process_cwd()
  local ok, pwd = pcall(system.env, "PWD")
  if ok and type(pwd) == "string" and pwd:sub(1, 1) == "/" then return pwd end
  return nil
end

-- OpenCode V1 transport -----------------------------------------------------
-- V1 uses the HTTP API of an already-running TUI/server. Starting a new
-- process can load a different provider configuration, even for the same
-- saved session, so there is no fallback to spawning `opencode serve`.
local v1_base, v1_password, v1_user
local v1_starting = nil

local function env_value(name)
  local ok, value = pcall(system.env, name)
  if ok and type(value) == "string" and value ~= "" then return value end
end

local function v1_explicit_url()
  return env_value("ASK_AI_OPENCODE_URL")
end

local function v1_headers()
  local headers = { ["Content-Type"] = "application/json" }
  if v1_password then headers.Authorization = "Basic " .. base64_encode(v1_user .. ":" .. v1_password) end
  return headers
end

-- Map listening IPv4 loopback sockets to OpenCode processes of this user.
-- Do not probe unrelated listeners or read credentials from other processes.
local v1_discover_ports = [[
import json, os, shutil, sys

ports = set()
cli = shutil.which("opencode")
cli = os.path.realpath(cli) if cli else None
if sys.platform.startswith("linux"):
    with open("/proc/net/tcp", encoding="ascii") as table:
        listeners = {}
        for line in table:
            fields = line.split()
            if len(fields) > 9 and fields[3] == "0A" and fields[1].startswith("0100007F:"):
                listeners["socket:[{}]".format(fields[9])] = int(fields[1].split(":")[1], 16)
    if listeners:
        for entry in os.scandir("/proc"):
            if not entry.name.isdecimal():
                continue
            try:
                if entry.stat().st_uid != os.geteuid():
                    continue
                exe = os.readlink(entry.path + "/exe").split(" (deleted)", 1)[0]
                if exe != cli and os.path.basename(exe) not in ("opencode", "opencode.exe"):
                    continue
                with os.scandir(entry.path + "/fd") as fds:
                    for fd in fds:
                        try:
                            port = listeners.get(os.readlink(fd.path))
                            if port:
                                ports.add(port)
                        except OSError:
                            pass
            except OSError:
                pass
print(json.dumps(sorted(ports)))
]]

local function ensure_v1_server(done)
  if v1_starting then
    v1_starting[#v1_starting + 1] = done
    return
  end
  if not (net and net.get_async and net.post_async) then
    done(false, "OpenCode V1 support needs TTT's HTTP API (the network.http permission for 127.0.0.1). Reinstall or re-approve the plugin, or upgrade OpenCode to V2.")
    return
  end
  v1_starting = { done }
  local function finish(base, err, password, user)
    local callbacks = v1_starting
    v1_starting = nil
    if base and v1_base ~= base then plog("info", "Connected to running OpenCode V1 at " .. base) end
    v1_base, v1_password, v1_user = base, password, user
    for _, cb in ipairs(callbacks or {}) do cb(base ~= nil, err) end
  end

  local function health(base, password, user, cb)
    local headers = password and { Authorization = "Basic " .. base64_encode(user .. ":" .. password) } or {}
    local settled = false
    local function report(ok, status)
      if settled then return end
      settled = true
      cb(ok, status)
    end
    local _, err = net.get_async(base .. "/global/health", { headers = headers }, function(resp)
      local ok, decoded = pcall(json.decode, resp and resp.body or "")
      report(resp and resp.status == 200 and ok and type(decoded) == "table" and decoded.healthy == true
        and type(decoded.version) == "string" and decoded.version:match("^1%."), resp and resp.status)
    end)
    if err then report(false) end
    if ttt.set_timeout then ttt.set_timeout(3000, function() report(false) end) end
  end

  local configured = v1_explicit_url()
  if configured then
    local port = tonumber(configured:match("^http://127%.0%.0%.1:(%d+)/?$"))
    if not port or port < 1 or port > 65535 then
      finish(nil, "ASK_AI_OPENCODE_URL must be http://127.0.0.1:<port>.")
      return
    end
    local base = "http://127.0.0.1:" .. port
    local password, user = env_value("OPENCODE_SERVER_PASSWORD"), env_value("OPENCODE_SERVER_USERNAME") or "opencode"
    health(base, password, user, function(ok, status)
      if ok then finish(base, nil, password, user)
      elseif status == 401 then
        finish(nil, "OpenCode rejected authentication at " .. base .. ". Set the server password in TTT's environment.")
      else finish(nil, "No working OpenCode V1 API at " .. base .. ". Check that the OpenCode instance is listening there.") end
    end)
    return
  end

  local standard_base = "http://127.0.0.1:4096"
  local no_server = "OpenCode V1 did not answer at " .. standard_base .. ". Check the running O3/OpenCode instance."
  local function probe_standard()
    health(standard_base, nil, nil, function(ok, status)
      if ok then finish(standard_base)
      elseif status == 401 then
        finish(nil, "OpenCode at " .. standard_base .. " requires authentication. Set ASK_AI_OPENCODE_URL and OPENCODE_SERVER_PASSWORD in TTT's environment.")
      else finish(nil, no_server) end
    end)
  end
  local handle = system.exec_async("python3", { "-c", v1_discover_ports },
    { timeout_ms = 2500, max_output_bytes = 8192 }, function(result)
      local ok, ports = pcall(json.decode, result.stdout or "")
      if result.exit_code ~= 0 or not ok or type(ports) ~= "table" then
        probe_standard()
        return
      end
      local bases, seen = {}, {}
      for _, port in ipairs(ports) do
        if type(port) == "number" and port >= 1 and port <= 65535 and port % 1 == 0 and not seen[port] then
          bases[#bases + 1], seen[port] = "http://127.0.0.1:" .. port, true
        end
      end
      if #bases == 0 then probe_standard(); return end
      local pending, matches, protected = #bases, {}, false
      for _, base in ipairs(bases) do
        health(base, nil, nil, function(healthy, status)
          if healthy then matches[#matches + 1] = base end
          if status == 401 then protected = true end
          pending = pending - 1
          if pending ~= 0 then return end
          if #matches == 1 and not protected then finish(matches[1])
          elseif #matches > 1 or protected then
            finish(nil, "OpenCode server selection requires ASK_AI_OPENCODE_URL (and OPENCODE_SERVER_PASSWORD if protected).")
          elseif not seen[4096] then probe_standard()
          else finish(nil, no_server) end
        end)
      end
    end)
  if not handle then probe_standard() end
end

-- One V1 HTTP round trip. done(decoded, err, detail, status): decoded is
-- the JSON body (nil for empty bodies such as 204), err/detail mirror the
-- V2 transport's (message, decoded-error-table) so callers stay shared.
local function v1_request(method, path, body, done)
  local base, headers = v1_base, v1_headers()
  local url = base .. path
  local retried = false
  local function on_response(resp)
    if not resp or resp.status == 0 or resp.error then
      local raw = first_line(tostring(resp and resp.error or "no response"))
      local reason = raw:match('^%S+ "[^"]*": (.+)$') or raw
      local timeout = reason:lower():find("timeout", 1, true) or reason:lower():find("deadline exceeded", 1, true)
      local err
      if timeout then
        -- Initializing a project can exceed TTT's HTTP timeout. Retry only
        -- the read against the same server, never a session creation or send.
        if method == "get" and path:match("^/project/current%?") and not retried then
          retried = true
          plog("warn", "OpenCode project lookup timed out at " .. base .. "; retrying once")
          net.get_async(url, { headers = headers }, on_response)
          return
        end
        err = "OpenCode timed out at " .. base .. ". Check the server and try again."
      elseif reason:lower():find("connection refused", 1, true) then
        err = "OpenCode is not listening at " .. base .. ". Keep the O3/OpenCode server open."
      else
        err = "OpenCode at " .. base .. ": " .. truncate(reason, 140)
      end
      plog("error", resolved_bin .. " " .. method .. " " .. path .. " failed: " .. truncate(raw, 350))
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
    net.get_async(url, { headers = headers }, on_response)
  else
    net.post_async(url, { headers = headers, body = json.encode(body or {}) }, on_response)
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
    local session_path = "/session/" .. url_encode(sid)
    local query_string = v1_session_dirs[sid] and ("?directory=" .. url_encode(v1_session_dirs[sid])) or ""
    -- prompt_async can return 204 before OpenCode notices that a session
    -- was removed. Check that the selected session still exists first.
    v1_request("get", session_path .. query_string, nil, function(session, err, detail, status)
      if status == 404 then
        v1_session_dirs[sid] = nil
        done(nil, "This OpenCode session no longer exists. Choose another session.",
          { _tag = "SelectedSessionMissing" })
        return
      end
      if err or type(session) ~= "table" or session.id ~= sid then
        done(nil, err or "OpenCode could not verify the selected session.", detail)
        return
      end
      v1_request("post", session_path .. "/prompt_async" .. query_string, payload, function(_, send_err, send_detail)
        if send_err then done(nil, send_err, send_detail); return end
        done({ data = { id = sid } })
      end)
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
-- is tried first unless an explicit V1 URL is set. V2 uses `opencode api`;
-- V1 connects to the running server. Recheck V1 each time a dialog opens.
local function ensure_opencode(done)
  local function use_v1(binary)
    ensure_v1_server(function(ok, err)
      if ok then
        resolved_bin = binary
        opencode_mode = "v1"
        done(binary)
      else
        done(nil, err)
      end
    end)
  end

  if v1_explicit_url() or opencode_mode == "v1" then
    use_v1(resolved_bin)
    return
  end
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

  classify_binary("opencode", function(kind)
    if kind == "v2" then
      probe_v2("opencode", function(cls)
        if cls == "v2" then
          use_v2("opencode")
        elseif cls == "missing" then
          try_candidate_or_fail("OpenCode was not found on TTT's PATH. ")
        else
          use_v1("opencode")
        end
      end)
    elseif kind == "v1" then
      use_v1("opencode")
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
          use_v1("opencode")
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
-- Remember what the last Ctrl+C copied in this session so Ask AI: Selection
-- can use it in a panel: capture the clipboard shortly after the keypress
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

local function capture_selection(from_clipboard)
  local path = editor.file_path()
  local directory, source, selection, kind
  if from_clipboard then
    selection = read_clipboard()
    if not selection:find("%S") then
      ttt.notify("Clipboard is empty. Copy text first, then run Ask AI: Clipboard.", "warn")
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
      ttt.notify("No selection copied. Select and copy text, then run Ask AI: Clipboard.", "warn")
      return
    end
  else
    local range = editor.selection()
    selection = range.active and editor.selection_text() or ""
    if selection == "" then
      ttt.notify("Select text in the editor first, or copy text and run Ask AI: Clipboard.", "warn")
      return
    end
    if not path or path:sub(1, 1) ~= "/" then
      ttt.notify("Give the file a path before asking about its selection.", "warn")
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
  return {
    directory = directory,
    guessed = guessed,
    source = source,
    filename = editor.file_name(),
    context = "\n\nSelected text from " .. source .. kind .. ":\n" .. selection,
  }
end

local function ask_opencode(selection)
  local directory, guessed, source = selection.directory, selection.guessed, selection.source
  local new_title = "TTT: " .. selection.filename:gsub("%c", " ")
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
    local text = prompt .. selection.context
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
      api("post", "/api/session/" .. url_encode(draft.session_id) .. "/prompt", payload, function(response, err, detail)
        sending = false
        if not response or type(response.data) ~= "table" then
          if detail and detail._tag == "SelectedSessionMissing" then
            request, selected = nil, nil
            if draft.target == new_session then
              new_session_id, new_session_created = nil, nil
            else
              labels[draft.target] = nil
              for i, item in ipairs(items) do
                if item.id == draft.target then table.remove(items, i); break end
              end
            end
            update(err)
            return
          end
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

-- Claude's own registry includes foreground sessions from other terminals.
-- Query all directories: the selected file may be below a session's cwd.
local function list_claude_agent_rows(done)
  local handle, err = system.exec_async("claude", { "agents", "--json" },
    { timeout_ms = 5000, max_output_bytes = 512 * 1024 }, function(result)
      if result.timed_out then done(nil, "Claude session lookup timed out."); return end
      if result.exit_code ~= 0 then
        local detail = truncate(first_line(result.stderr), 110)
        done(nil, "Claude session lookup failed (exit " .. tostring(result.exit_code) .. "). " .. detail)
        return
      end
      local output = result.stdout or ""
      local ok, rows = pcall(json.decode, output)
      if not ok or type(rows) ~= "table" or not output:match("^%s*%[") then
        done(nil, "Claude did not return a session list. Check that your version supports claude agents --json.")
        return
      end
      done(rows)
    end)
  if not handle then done(nil, "Could not list Claude sessions: " .. truncate(first_line(err), 110)) end
end

local function query_codex_sessions(live, home, done)
  if not (system.spawn and ttt.set_timeout) then
    done(nil, "Codex session lookup needs TTT's process API.")
    return
  end
  local proc, buffer, stderr, finished = nil, "", "", false
  local rows, loaded
  local function complete()
    if not rows or (live and not loaded) then return end
    local result, saved, seen = {}, {}, {}
    for _, row in ipairs(rows) do
      if type(row) == "table" and type(row.id) == "string" then saved[row.id] = row end
    end
    for _, id in ipairs(loaded or {}) do
      if type(id) == "string" and not seen[id] then
        local row = saved[id] or { id = id }
        row.loaded = true
        result[#result + 1], seen[id] = row, true
      end
    end
    for _, row in ipairs(rows) do
      if type(row) == "table" and type(row.id) == "string" and not seen[row.id] then
        result[#result + 1], seen[row.id] = row, true
      end
    end
    return result
  end
  local function finish(rows, err)
    if finished then return end
    finished = true
    if proc then pcall(function() proc:kill() end) end
    done(rows, err)
  end
  local function write(message)
    if not proc:write(json.encode(message) .. "\n") then finish(nil, "Could not write to the Codex app-server.") end
  end
  local err
  proc, err = system.spawn("codex", {
    args = live and { "app-server", "proxy" } or { "app-server", "--listen", "stdio://" },
    env = home and { CODEX_HOME = home } or nil,
    on_stdout = function(chunk)
      if finished then return end
      buffer = buffer .. chunk
      if #buffer > 2 * 1024 * 1024 then finish(nil, "Codex session list was too large."); return end
      while not finished do
        local eol = buffer:find("\n", 1, true)
        if not eol then break end
        local ok, reply = pcall(json.decode, buffer:sub(1, eol - 1))
        buffer = buffer:sub(eol + 1)
        if ok and type(reply) == "table" and (reply.id == 1 or reply.id == 2 or reply.id == 3) then
          if reply.id == 3 then
            -- Older daemon versions may not support listing loaded threads.
            loaded = type(reply.result) == "table" and type(reply.result.data) == "table" and reply.result.data or {}
          elseif type(reply.result) ~= "table" then
            local detail = type(reply.error) == "table" and reply.error.message or ""
            finish(nil, "Codex session lookup failed. " .. truncate(first_line(detail), 110))
          elseif reply.id == 1 then
            write({ method = "initialized" })
            if not finished then
              write({ id = 2, method = "thread/list", params = {
                limit = 50, sourceKinds = { "cli", "vscode", "exec", "appServer", "unknown" },
              } })
            end
            if live and not finished then write({ id = 3, method = "thread/loaded/list", params = { limit = 50 } }) end
          elseif type(reply.result.data) == "table" then
            rows = reply.result.data
          else
            finish(nil, "Codex did not return a session list.")
          end
          if not finished then
            local result = complete()
            if result then finish(result) end
          end
        end
      end
    end,
    on_stderr = function(chunk) stderr = (stderr .. chunk):sub(-1024) end,
    on_exit = function(code) finish(nil, "Codex app-server exited (" .. tostring(code) .. "). " .. truncate(first_line(stderr), 110)) end,
  })
  if not proc then finish(nil, "Could not list Codex sessions: " .. truncate(first_line(err), 110)); return end
  ttt.set_timeout(live and 3000 or 8000, function()
    if rows then loaded = loaded or {}; finish(complete())
    else finish(nil, "Codex session lookup timed out.") end
  end)
  write({ id = 1, method = "initialize", params = { clientInfo = { name = "ask-ai", version = "0.5.0" } } })
end

local function query_codex_home(home, done)
  -- Peek at the already-running daemon without starting or restarting it.
  -- Standalone Codex sessions still have saved history in the same CODEX_HOME.
  query_codex_sessions(true, home, function(rows)
    if rows and #rows > 0 then done(rows); return end
    query_codex_sessions(false, home, done)
  end)
end

-- The editor and the Codex TUI can be launched with different CODEX_HOME
-- values. Only return Codex directories, never the process environment.
local codex_home_discovery = [[
import json, os, sys

homes = set()
default = os.path.realpath(os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"))
if sys.platform.startswith("linux"):
    for entry in os.scandir("/proc"):
        if not entry.name.isdecimal():
            continue
        try:
            if entry.stat().st_uid != os.geteuid():
                continue
            exe = os.path.basename(os.readlink(entry.path + "/exe"))
            if exe not in ("codex", "codex.exe", "codex-x86_64-unknown-linux-musl", "codex-aarch64-unknown-linux-musl"):
                continue
            home = None
            user_home = None
            with open(entry.path + "/environ", "rb") as f:
                for field in f.read().split(b"\x00"):
                    if field.startswith(b"CODEX_HOME="):
                        home = os.fsdecode(field[len(b"CODEX_HOME="):])
                    elif field.startswith(b"HOME="):
                        user_home = os.fsdecode(field[len(b"HOME="):])
            home = home or (os.path.join(user_home, ".codex") if user_home else None)
            if not home:
                continue
            if not os.path.isabs(home):
                home = os.path.join(os.readlink(entry.path + "/cwd"), home)
            home = os.path.realpath(home)
            if home != default and os.path.isdir(home):
                homes.add(home)
        except OSError:
            continue
print(json.dumps(sorted(homes)[:4]))
]]

local function list_codex_sessions(done)
  query_codex_home(nil, function(rows, err)
    if rows and #rows > 0 then done(rows); return end
    local handle = system.exec_async("python3", { "-c", codex_home_discovery },
      { timeout_ms = 3000, max_output_bytes = 32 * 1024 }, function(result)
        local ok, homes = pcall(json.decode, result.stdout or "")
        if result.exit_code ~= 0 or not ok or type(homes) ~= "table" or #homes == 0 then
          done(rows, err)
          return
        end
        local pending, combined, by_home = #homes, {}, {}
        for i, home in ipairs(homes) do
          query_codex_home(home, function(found)
            by_home[i] = found
            pending = pending - 1
            if pending ~= 0 then return end
            for j = 1, #homes do
              for _, row in ipairs(by_home[j] or {}) do
                row.codex_home = homes[j]
                combined[#combined + 1] = row
              end
            end
            plog("info", "Codex lookup found " .. #combined .. " session(s) in alternate Codex homes")
            done(#combined > 0 and combined or rows, err)
          end)
        end
      end)
    if not handle then done(rows, err) end
  end)
end

-- Discover private Claude inboxes on Linux even when the CLI registry is
-- empty. Match the socket to a live Claude executable, and verify its owner
-- and identity again before sending. Claude applies its own inbound policy.
local claude_peer_helper = [[
import json, os, re, shutil, socket, stat, struct, sys

uid = os.geteuid()
root = "/tmp/cc-socks-{}".format(uid)
cli = shutil.which("claude")
cli = os.path.realpath(cli) if cli else None

def is_private(info, kind):
    return kind(info.st_mode) and info.st_uid == uid and not info.st_mode & 0o077

def process_path(pid):
    return "/proc/{}".format(pid)

def is_claude(pid):
    proc = process_path(pid)
    exe = os.readlink(proc + "/exe").split(" (deleted)", 1)[0]
    return os.stat(proc).st_uid == uid and (exe == cli
            or os.path.basename(exe) in {"claude", "claude.exe", "claude-code"}
            or bool(re.search(r"/claude/versions/[0-9]+\.[0-9]+\.[0-9]+$", exe)))

if sys.argv[1] == "discover":
    rows = []
    try:
        if sys.platform.startswith("linux") and is_private(os.lstat(root), stat.S_ISDIR):
            with open("/proc/net/unix", encoding="utf-8", errors="replace") as table:
                listeners = set()
                for line in table:
                    fields = line.split(maxsplit=7)
                    if len(fields) == 8 and fields[3:6] == ["00010000", "0001", "01"]:
                        listeners.add(fields[7].rstrip("\n"))
            with os.scandir(root) as entries:
                for entry in entries:
                    match = re.fullmatch(r"([1-9][0-9]*)\.sock", entry.name)
                    if not match:
                        continue
                    pid = int(match[1])
                    try:
                        info = entry.stat(follow_symlinks=False)
                        if entry.path not in listeners or not is_private(info, stat.S_ISSOCK) or not is_claude(pid):
                            continue
                        cwd = os.readlink(process_path(pid) + "/cwd")
                    except OSError:
                        continue
                    rows.append({"pid": pid, "kind": "interactive", "cwd": cwd,
                                 "peer": entry.path, "identity": "{}:{}".format(info.st_dev, info.st_ino)})
    except OSError:
        pass
    print(json.dumps(sorted(rows, key=lambda row: row["pid"], reverse=True)[:100]))
    sys.exit(0)

path, identity = sys.argv[2:4]
match = re.fullmatch(re.escape(root) + r"/([1-9][0-9]*)\.sock", path)
if not match:
    sys.exit("Expected a local Claude inbox owned by your user.")
expected_pid = int(match[1])
payload = sys.stdin.buffer.read()
try:
    endpoint = os.lstat(path)
    if not is_private(os.lstat(root), stat.S_ISDIR) or not is_private(endpoint, stat.S_ISSOCK):
        sys.exit("The Claude inbox is not a private socket owned by your user.")
    if identity and identity != "{}:{}".format(endpoint.st_dev, endpoint.st_ino):
        sys.exit("This Claude session has changed. Reopen Ask AI to refresh the list.")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
        peer.settimeout(3)
        peer.connect(path)
        if sys.platform.startswith("linux"):
            size = struct.calcsize("iII")
            pid, owner, _ = struct.unpack("iII", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, size))
            if pid != expected_pid or owner != uid or not is_claude(pid):
                sys.exit("The socket no longer belongs to the expected Claude process.")
        peer.sendall(payload)
except OSError as error:
    sys.exit(error.strerror or type(error).__name__)
]]

local function list_claude_sessions(done)
  list_claude_agent_rows(function(rows, cli_error)
    local function merge(peers, discovery_error)
      if not rows and not peers then done(nil, cli_error or discovery_error); return end
      local sessions = rows or {}
      local by_pid = {}
      for _, row in ipairs(sessions) do
        if type(row) == "table" and type(row.pid) == "number" then by_pid[row.pid] = row end
      end
      for _, peer in ipairs(peers or {}) do
        local row = by_pid[peer.pid]
        if row then
          row.peer, row.identity = peer.peer, peer.identity
        else
          sessions[#sessions + 1] = peer
        end
      end
      done(sessions, #sessions == 0 and (cli_error or discovery_error) or nil)
    end
    local handle = system.exec_async("python3", { "-c", claude_peer_helper, "discover" },
      { timeout_ms = 3500, max_output_bytes = 128 * 1024 }, function(result)
        if result.exit_code == 0 then
          local ok, decoded = pcall(json.decode, result.stdout or "")
          if ok and type(decoded) == "table" then merge(decoded); return end
        end
        merge(nil, "Local Claude inbox discovery failed. Check that python3 is on TTT's PATH.")
      end)
    if not handle then merge(nil, "Local Claude inbox discovery needs python3 permission.") end
  end)
end

local function ask_terminal(selection, name, binary)
  local prompt, session, status = "", "", nil
  local panel, closed, sending
  local looking_up = true
  local live_count, new_selected = 0, false
  local sessions, items, selected = {}, {}, nil
  local session_status = "Looking up " .. name .. " sessions…"
  local function show(message)
    status = message
    panel:redraw()
  end
  local function request_text()
    if not prompt:find("%S") then show("Enter a prompt."); return end
    local text = prompt .. selection.context
    if text:find("\0", 1, true) then show("Selection and prompt must not contain NUL bytes."); return end
    return text
  end

  local function copy_prompt()
    local text = request_text()
    if not text then return end
    local ok = pcall(ttt.clipboard_write, text)
    if not ok then show("Could not copy the prompt to the clipboard."); return end
    ttt.close_dialog()
    ttt.notify("Prompt copied. Paste it into your open " .. name .. " chat.")
  end

  local function submit()
    if sending then return end
    if binary == "claude" and looking_up and not session:find("%S") then
      show("Still looking up Claude sessions…")
      return
    end
    if live_count > 1 and not selected and not new_selected and not session:find("%S") then
      show("Choose a Claude session from the list.")
      return
    end
    local text = request_text()
    if not text then return end
    local target = sessions[selected]
    if #text > 100 * 1024 then
      show("Selection and prompt are too large. Try a smaller selection.")
      return
    end
    local id = session:match("^%s*(.-)%s*$")
    local peer = binary == "claude" and ((target and target.peer) or (not target and id:match("^uds:(.*)$")))
    if peer then
      if not peer:match("^/tmp/cc%-socks%-%d+/[1-9]%d*%.sock$") then
        show("Paste the local Claude Peer address from /status.")
        return
      end
      sending = true
      show("Writing to the Claude inbox…")
      local handle, err = system.exec_async("python3", { "-c", claude_peer_helper, "send", peer, (target and target.identity) or "" }, {
        stdin = json.encode({ type = "user", message = { role = "user", content = text } }) .. "\n",
        timeout_ms = 5000, max_output_bytes = 4096,
      }, function(result)
        sending = false
        if result.exit_code == 0 and not result.timed_out and not result.cancelled then
          if not closed then ttt.close_dialog() end
          ttt.notify("Written to the Claude inbox. Check the open chat for receipt.")
          plog("info", "Wrote a prompt to the local Claude inbox")
        else
          plog("warn", "Claude inbox write failed")
          local detail = result.timed_out and "Timed out; check the chat before retrying."
            or truncate(first_line(result.stderr), 120)
          if not closed then show("Claude inbox write failed. " .. detail) end
        end
      end)
      if not handle then
        sending = false
        show("Could not start python3 for Claude inbox: " .. truncate(first_line(err), 100))
      end
      return
    end
    local queue_id = target and target.queue_id
    local queue_home = target and target.codex_home
    if binary == "codex" and not target and id ~= "" then
      if not id:match("^[%x]+%-%x+%-%x+%-%x+%-%x+$") or #id ~= 36 then
        show("Enter the Codex session UUID from /status.")
        return
      end
      queue_id = id
      for _, row in pairs(sessions) do
        if row.queue_id == id then queue_home = row.codex_home; break end
      end
    end
    if queue_id then
      sending = true
      show("Queueing prompt in Codex…")
      plog("info", "Queueing a prompt in a Codex session")
      local handle, err = system.exec_async("codex", {
        "queue", "--thread=" .. queue_id, "--message=" .. text,
      }, { env = queue_home and { CODEX_HOME = queue_home } or nil,
        timeout_ms = 15000, max_output_bytes = 64 * 1024 }, function(result)
        sending = false
        if result.exit_code == 0 and not result.timed_out and not result.cancelled and not result.truncated then
          if not closed then ttt.close_dialog() end
          ttt.notify("Prompt queued in Codex.")
          plog("info", "Codex accepted the queued prompt")
        else
          local reason = result.timed_out and "Codex queue timed out; check the session before retrying."
            or ("Codex did not confirm queueing (exit " .. tostring(result.exit_code) .. "). " .. truncate(first_line(result.stderr), 150))
          plog("warn", "Codex did not confirm queueing")
          if not closed then show(reason) end
        end
      end)
      if not handle then
        sending = false
        show("Could not start codex queue: " .. truncate(first_line(err), 110))
      end
      return
    end
    if target and not target.attach_id then
      show("This chat is already open. Copy the prompt and paste it in that Claude session.")
      return
    end
    if not (terminal and terminal.spawn and terminal.focus) then
      show("Opening a tab needs terminal.control permission. You can still copy the prompt.")
      return
    end
    local cwd = (target and target.cwd) or selection.directory
    if not cwd then
      show("Open a saved file or launch TTT from the project directory to open a tab.")
      return
    end
    if not target and id:find("%c") then show("Enter a session ID without control characters."); return end
    -- The separator prevents user text from being parsed as CLI options.
    local args = { "--", text }
    if target then
      args = { "attach", target.attach_id }
    elseif id ~= "" then
      args = { "--resume=" .. id, "--", text }
    end
    -- TTT closes terminal tabs when their process exits. Keep the CLI's
    -- error visible until Enter; run only the fixed wrapper as shell code.
    local wrapper = [[
trace() {
  case ${ASK_AI_TRACE_FILE:-} in
    /*) (umask 077; printf '%s provider=%s %s\n' "$(date -u +%FT%TZ)" "$provider" "$1" >> "$ASK_AI_TRACE_FILE") 2>/dev/null ;;
  esac
}
provider=$1
mode=$2
shift 2
trace "event=launch mode=$mode"
if command -v "$provider" >/dev/null 2>&1; then
  trace 'event=binary-found'
else
  trace 'event=binary-not-found'
fi
if [ "$provider" = claude ] && [ -n "$CLAUDECODE" ]; then
  trace 'event=claudecode-env-present'
fi
"$@"
status=$?
trace "event=exit code=$status"
if [ "$status" -ne 0 ]; then
  printf '\n%s exited with code %s. Press Enter to close this tab.\n' "$provider" "$status"
  IFS= read -r line
fi
exit "$status"
]]
    local mode = target and "attach" or (id == "" and "new" or "resume")
    local command = { "-c", wrapper, "ask-ai", binary, mode, binary }
    for _, arg in ipairs(args) do command[#command + 1] = arg end
    if target and not pcall(ttt.clipboard_write, text) then
      show("Could not copy the prompt to the clipboard.")
      return
    end
    plog("info", "Launching " .. name .. " in a terminal tab (mode: " .. mode .. ")")
    local tab, err = terminal.spawn({
      shell = "sh",
      args = command,
      cwd = cwd,
      label = name,
      location = "editor",
    })
    if not tab then
      plog("error", "Could not open a terminal tab for " .. name .. ": " .. truncate(first_line(err), 140))
      show("Could not start " .. name .. ": " .. truncate(first_line(err), 140) .. " (check TTT's PATH and the project directory)")
      return
    end
    ttt.close_dialog()
    if target then ttt.notify("Prompt copied. Paste it into the attached Claude session.") end
    if not terminal.focus(tab) then ttt.notify(name .. " opened in a terminal tab. Select its tab to continue.", "warn") end
  end

  local opened = ttt.open_dialog({
    title = "Ask " .. name,
    width = 96,
    height = 26,
    on_close = function() closed = true end,
    render = function(view)
      panel = view
      view:label(selection.source)
      view:input({
        margin_top = 1,
        placeholder = "What should " .. name .. " do with the selected text?",
        autofocus = true,
        wrap = true,
        max_rows = 4,
        on_change = function(text) prompt = text end,
        on_submit = submit,
      })
      view:label({ text = binary == "claude" and "Peer address (uds:…) or saved session ID (optional)"
        or "Codex session ID to queue a prompt (optional)", margin_top = 1 })
      view:input({ on_change = function(text)
        session = text
        selected = nil
        new_selected = false
        show(nil)
      end, on_submit = submit })
      view:label({ text = status or "", margin_top = 1 })
      view:hstack({ gap = 2, height = 1, margin_top = 1, render = function(actions)
        local target = sessions[selected]
        local launch_label = binary == "claude" and session:match("^%s*uds:") and "Send to Claude inbox" or "Open in new tab"
        if binary == "codex" and session:find("%S") then launch_label = "Queue in Codex" end
        local label = not target and launch_label or (target.peer and "Send to Claude" or (target.queue_id and "Queue in Codex"
          or (target.attach_id and "Attach and copy prompt" or "Copy for selected chat")))
        actions:button({ label = label, on_click = target and not (target.peer or target.attach_id or target.queue_id) and copy_prompt or submit })
        actions:button({ label = "Copy prompt for open chat", on_click = copy_prompt })
      end })
      if session_status then view:label({ text = session_status, margin_top = 1 }) end
      if #items > 0 then
        view:list({ items = items, active = selected or new_session, badge_right = true, on_select = function(node)
          selected = sessions[node.id] and node.id or nil
          new_selected = node.id == new_session
          local target = sessions[selected]
          show(target and (target.peer and "Send the prompt to this open Claude session."
            or (target.queue_id and "Queue the prompt in the selected Codex session."
            or (target.attach_id and "Attach, then paste the copied prompt." or "Copy the prompt and paste it in the open Claude chat."))) or nil)
        end })
      end
    end,
  })
  if not opened then return end
  local list_sessions = binary == "codex" and list_codex_sessions or list_claude_sessions
  list_sessions(function(rows, err)
    if closed then return end
    looking_up = false
    if not rows then
      session_status = err
      plog("warn", name .. " session lookup failed")
    else
      items = { { id = new_session, label = "New session or enter a session ID above" } }
      local sole_live
      for _, row in ipairs(rows) do
        local queue_id = binary == "codex" and type(row) == "table" and type(row.id) == "string"
          and row.id:match("^[%w_-]+$") or nil
        if type(row) == "table" and (queue_id or row.kind == "interactive" or row.kind == "background") then
          local attach_id = row.kind == "background" and type(row.id) == "string" and row.id:match("^%x+$") or nil
          local peer = binary == "claude" and type(row.peer) == "string" and row.peer or nil
          local cwd = type(row.cwd) == "string" and row.cwd:sub(1, 1) == "/" and not row.cwd:find("%c") and row.cwd or nil
          local key = tostring(#items)
          local label = first_line(row.name)
          if label == "" and queue_id then label = first_line(row.preview) end
          if label == "" and not queue_id then label = first_line(row.sessionId ~= nil and row.sessionId or row.id) end
          if label == "" then label = (cwd and cwd:match("([^/]+)$")) or (queue_id and ("Codex " .. queue_id:sub(1, 8))) or (name .. " session") end
          local kind = queue_id and (row.loaded and "live" or "Codex") or (peer and "live" or row.kind)
          sessions[key] = { attach_id = attach_id, queue_id = queue_id, cwd = cwd, peer = peer,
            identity = row.identity, codex_home = row.codex_home }
          if peer then live_count, sole_live = live_count + 1, key end
          items[#items + 1] = { id = key, label = truncate(label:gsub("%c", " "), 100),
            badge = kind .. (cwd and " · " .. cwd or "") }
        end
      end
      local count = #items - 1
      if live_count == 1 and not session:find("%S") then
        selected = sole_live
        status = "Open Claude session selected. Press Enter to send."
      elseif live_count > 1 then
        status = "Choose an open Claude session, then press Enter to send."
      end
      session_status = count == 0 and (err or (name .. " reports no " .. (binary == "claude" and "active " or "") .. "sessions."))
        or name .. " sessions"
      if count == 0 then items = {} end
      plog("info", name .. " session lookup returned " .. count .. " session(s)")
    end
    panel:redraw()
  end)
end

local assistant_names = { opencode = "OpenCode", codex = "Codex", claude = "Claude Code" }
local assistant_key = "default_assistant"

local function choose_assistant(current, source, on_choose)
  ttt.open_dialog({
    title = "Choose an assistant",
    width = 60,
    height = 8,
    render = function(view)
      view:label(source or (current and ("Current default: " .. assistant_names[current]) or "Choose your default assistant."))
      view:hstack({ gap = 2, height = 1, margin_top = 1, render = function(actions)
        for _, binary in ipairs({ "opencode", "codex", "claude" }) do
          local name = assistant_names[binary]
          actions:button({ label = name, on_click = function()
            local saved = pcall(storage.set, assistant_key, binary)
            ttt.close_dialog()
            if not saved then ttt.notify("Could not save the default assistant. Check that Ask AI has the storage permission.", "warn") end
            if on_choose then
              on_choose(binary)
            elseif saved then
              ttt.notify("Default assistant: " .. name .. ". Use Ask AI: Selection or Ask AI: Clipboard to start.")
            end
          end })
        end
      end })
    end,
  })
end

local function default_assistant()
  local binary = storage.get(assistant_key)
  if assistant_names[binary] then return binary end
end

local function ask_selection(from_clipboard)
  local selection = capture_selection(from_clipboard)
  if not selection then return end

  local function start(binary)
    if binary ~= "opencode" then
      ask_terminal(selection, assistant_names[binary], binary)
      return
    end
    ensure_opencode(function(bin, err)
      if not bin then
        ttt.notify(err or "OpenCode is not available.", "error")
        return
      end
      ask_opencode(selection)
    end)
  end

  local binary = default_assistant()
  if binary then start(binary) else choose_assistant(nil, selection.source, start) end
end

ttt.register({
  commands = {
    { id = "ask-ai.askSelection", title = "Ask AI: Selection", handler = function() ask_selection(false) end },
    { id = "ask-ai.askClipboard", title = "Ask AI: Clipboard", handler = function() ask_selection(true) end },
    { id = "ask-ai.changeAssistant", title = "Ask AI: Change assistant", handler = function() choose_assistant(default_assistant()) end },
  },
})

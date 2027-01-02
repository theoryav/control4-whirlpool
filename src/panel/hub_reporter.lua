-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  hub_reporter.lua - add-on that lets any THEORY driver report to the Driver Hub agent.
  Version 1.1.0. Self-contained (no other libraries). Safe when no hub is installed:
  every call becomes a no-op until a hub is found.

  HOW TO ADD IT TO A DRIVER
  1. Copy this file next to driver.lua and add it to the .c4z (zip root).
  2. At the top of driver.lua:      require('hub_reporter')
  3. In OnDriverLateInit:
       HubReporter.Setup({
         name    = 'Example Bridge',          -- shown to Claude
         version = DRIVER_VERSION,
         actions = {                              -- optional
           { id = 'zone_report', label = 'Print Zone Report', readonly = true,
             description = 'State of every zone, raw frames, no secrets',
             run = function(args) return BuildZoneReport() end },   -- return text (or text, false on failure)
         },
         state = function() return { zones = 2, online = true } end, -- optional snapshot for get_state
         capturePrint = true,                     -- optional: also forward print() lines while the hub listens
       })
  4. Anywhere:
       HubReporter.Log('info', 'Connected to zone 2')      -- levels: debug, info, warn, error
       HubReporter.Report('Zone Report', longText)          -- e.g. at the end of a Composer report action
       HubReporter.PushState()                              -- after a state change, if you gave state()

  Setup() hooks ExecuteCommand for you (HUB_* commands are handled and not passed on).
  Actions may also finish later: return nil, then call HubReporter.ActionResult(ctx, text, ok)
  with the ctx passed as the 2nd argument to run(args, ctx).

  Nothing is sent while the hub's MCP server is off, except registration and reports/
  action results. The hub masks secrets, but don't put passwords or tokens in logs anyway.
]]

HubReporter = HubReporter or {}
local H = HubReporter
H.ADDON_VERSION = '1.1.0'
H.HUB_FILES = { 'driver_hub.c4z' }
H.HUB_PROXY = 'driver_hub'
H.CHUNK = 6000

H.hub = H.hub or nil
H.capture = H.capture or false
H.queue = H.queue or {}
H.cfg = H.cfg or nil

local function devId() local id = 0; pcall(function() id = C4:GetDeviceID() end); return tonumber(id) or 0 end

-- tiny JSON encoder (strings, numbers, booleans, flat/nested tables)
local function esc(s)
  return '"' .. tostring(s):gsub('[%c"\\]', function(c)
    local m = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
    return m[c] or string.format('\\u%04x', c:byte())
  end) .. '"'
end
local function enc(v, d)
  d = d or 0
  if d > 20 then return 'null' end
  local t = type(v)
  if t == 'string' then return esc(v) end
  if t == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then return 'null' end
    if math.floor(v) == v and math.abs(v) < 1e15 then return string.format('%d', v) end
    return string.format('%.10g', v)
  end
  if t == 'boolean' then return v and 'true' or 'false' end
  if t ~= 'table' then return 'null' end
  local n, isArr = 0, true
  for k in pairs(v) do n = n + 1; if type(k) ~= 'number' then isArr = false end end
  local out = {}
  if isArr and n > 0 and n == #v then
    for i = 1, #v do out[i] = enc(v[i], d + 1) end
    return '[' .. table.concat(out, ',') .. ']'
  end
  for k, val in pairs(v) do
    if type(val) ~= 'function' then out[#out + 1] = esc(tostring(k)) .. ':' .. enc(val, d + 1) end
  end
  return '{' .. table.concat(out, ',') .. '}'
end
H.Encode = enc

-- tiny JSON decoder for the ARGS object (flat or nested)
local function dec(s)
  local f = nil
  pcall(function() if C4 and C4.JsonDecode then f = function(x) return C4:JsonDecode(x) end end end)
  if f then local ok, r = pcall(f, s); if ok and type(r) == 'table' then return r end end
  return {}
end

function H.FindHub()
  if H.hub then return H.hub end
  local found = nil
  local function scan(t)
    for k, v in pairs(t or {}) do
      local cand = tonumber(k) or tonumber(v)
      if cand and cand ~= devId() and (not found or cand < found) then found = cand end
    end
  end
  for _, f in ipairs(H.HUB_FILES) do pcall(function() scan(C4:GetDevicesByC4iName(f)) end) end
  if not found then pcall(function() scan(C4:GetProxyDevicesByName(H.HUB_PROXY)) end) end
  H.hub = found
  return found
end

local function send(cmd, params)
  local hub = H.FindHub()
  if not hub then return false end
  params = params or {}
  params.DEVICE = tostring(devId())
  local ok = pcall(function() C4:SendToDevice(hub, cmd, params) end)
  return ok
end

local function sendChunked(cmd, base, text)
  text = tostring(text or '')
  local parts = math.max(1, math.ceil(#text / H.CHUNK))
  local rid = tostring(os.time()) .. tostring(math.random(1000, 9999))
  for i = 1, parts do
    local p = {}
    for k, v in pairs(base) do p[k] = v end
    p.RID = rid; p.PART = tostring(i); p.PARTS = tostring(parts)
    p.DATA = text:sub((i - 1) * H.CHUNK + 1, i * H.CHUNK)
    send(cmd, p)
  end
end

function H.Register()
  if not H.cfg then return end
  local acts = {}
  for _, a in ipairs(H.cfg.actions or {}) do
    acts[#acts + 1] = { id = a.id, label = a.label or a.id, description = a.description or '', readonly = a.readonly == true, kind = a.kind }
  end
  local file = nil
  pcall(function() file = C4:GetDriverFileName() end)
  send('HUB_REGISTER', { DATA = enc({ name = H.cfg.name, version = tostring(H.cfg.version or '?'),
    file = file, addon = H.ADDON_VERSION, actions = acts }) })
end

local function flush()
  if #H.queue == 0 then return end
  local batch = H.queue
  H.queue = {}
  if H.capture then send('HUB_LOG', { DATA = enc(batch) }) end
end

function H.Log(level, text)
  if not H.capture or not H.hub then return end
  H.queue[#H.queue + 1] = { os.time(), tostring(level or 'info'), tostring(text or ''):sub(1, 4000) }
  if #H.queue >= 50 then flush(); return end
  if not H.flushTimer then
    H.flushTimer = C4:SetTimer(1500, function() H.flushTimer = nil; flush() end)
  end
end

function H.Report(title, text)
  sendChunked('HUB_REPORT', { TITLE = tostring(title or 'Report') }, text)
end

function H.PushState()
  if not H.cfg or not H.cfg.state then return end
  local ok, st = pcall(H.cfg.state)
  if ok and type(st) == 'table' then send('HUB_STATE', { DATA = enc(st) }) end
end

function H.ActionResult(ctx, text, ok)
  if not ctx then return end
  sendChunked('HUB_ACTION_RESULT', { REQ = ctx.req, ACTION = ctx.action, OK = (ok == false) and '0' or '1' }, text)
end

local function runAction(params)
  local ctx = { req = params.REQ, action = params.ACTION }
  local action = nil
  for _, a in ipairs((H.cfg and H.cfg.actions) or {}) do if a.id == params.ACTION then action = a end end
  if not action or not action.run then
    H.ActionResult(ctx, 'Unknown action ' .. tostring(params.ACTION), false)
    return
  end
  local ok, text, good = pcall(action.run, dec(params.ARGS or '{}'), ctx)
  if not ok then H.ActionResult(ctx, 'Action failed: ' .. tostring(text), false); return end
  if text ~= nil then H.ActionResult(ctx, text, good) end
end

-- returns true when the command was for the add-on
function H.Handle(cmd, params)
  if type(cmd) ~= 'string' or cmd:sub(1, 4) ~= 'HUB_' then return false end
  params = params or {}
  if params.HUB and tonumber(params.HUB) then H.hub = tonumber(params.HUB) end
  if cmd == 'HUB_HELLO' then
    H.capture = params.CAPTURE == '1'
    H.Register(); H.PushState()
  elseif cmd == 'HUB_CAPTURE' then
    H.capture = params.ON == '1'
    if H.capture then H.PushState() else H.queue = {} end
  elseif cmd == 'HUB_RUN_ACTION' then
    runAction(params)
  elseif cmd == 'HUB_GET_STATE' then
    H.PushState()
  end
  return true
end

function H.Setup(cfg)
  H.cfg = cfg or {}
  -- the updater add-on (if included) offers its check/install actions through the hub too
  if TheoryUpdater and TheoryUpdater.AddHubActions and TheoryUpdater.cfg and not TheoryUpdater.cfg.noHubActions then
    H.cfg.actions = TheoryUpdater.AddHubActions(H.cfg.actions or {})
  end
  -- hook ExecuteCommand so drivers don't have to
  if not H.hooked and type(ExecuteCommand) == 'function' then
    local orig = ExecuteCommand
    ExecuteCommand = function(cmd, params)
      if H.Handle(cmd, params) then return end
      return orig(cmd, params)
    end
    H.hooked = true
  elseif not H.hooked then
    ExecuteCommand = function(cmd, params) H.Handle(cmd, params) end
    H.hooked = true
  end
  if cfg.capturePrint and not H.printHooked then
    local origPrint = print
    print = function(...)
      origPrint(...)
      if H.capture then
        local parts = {}
        for i = 1, select('#', ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        H.Log('debug', table.concat(parts, ' '))
      end
    end
    H.printHooked = true
  end
  H.hub = nil
  H.FindHub()
  H.Register()
  -- check in every 10 minutes so a restarted hub learns about us
  if H.timer then pcall(function() H.timer:Cancel() end) end
  H.timer = C4:SetTimer(600000, function() H.hub = nil; H.Register() end, true)
end

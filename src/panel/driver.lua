-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Whirlpool Oven Control for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  A full-screen oven page for one range or wall oven, with both ovens of a
  double oven on the same page, instead of the thermostat-based Whirlpool Oven
  driver. Each oven light has a RELAY connection: bind a relay-controlled light
  driver to it to have the oven light in the lighting interface (optional). Talks to the cloud through
  the Whirlpool Cloud Agent, which this driver finds automatically.
]]

DRIVER_VERSION = "2027.01.01.2"
UPDATE_REPO = "theoryav/control4-whirlpool"

require("hub_reporter")
require("theory_updater")
AGENT_C4Z = "whirlpool_cloud_agent.c4z"

PAGE_PROXY = 5001
PAGE_URL = "controller://driver/whirlpool_oven_control/index.html"
CAVS = { "U", "L" }
CAV_WORD = { U = "Upper", L = "Lower" }
LIGHT_RELAY = { U = 400, L = 410 }   -- RELAY connections for a relay-controlled light driver
BUTTONS = { U = { toggle = 300, on = 301, off = 302 }, L = { toggle = 310, on = 311, off = 312 } }

-- Cook modes and setpoint ranges in F. code = CycleSetCommonMode. Convect Pastry sets
-- CycleSetConvectBakeFood, Proof / Rapid Proof set CycleSetBreadProof (mode 0), the Probe modes
-- are Bake / Convect Bake / Convect Roast with a probe target (captured from a KitchenAid double
-- oven, Nov 2026). Temperatures are sent as set (no convect conversion). upper = how the Upper
-- cavity does it when different: on that oven its Convect Bake / Convect Roast are
-- CycleSetEasyConvectFood 3 / 4 with mode 0.
MODES = {
  { name = "Bake",                code = "2",  min = 175, max = 500 },
  { name = "Convect Bake",        code = "6",  min = 175, max = 500, upper = { code = "0", easy = "3" } },
  { name = "Convect Roast",       code = "16", min = 175, max = 500, upper = { code = "0", easy = "4" } },
  { name = "Convect Pastry",      code = "0",  min = 175, max = 500, food = "2" },
  { name = "Probe Bake",          code = "2",  min = 175, max = 500, probe = true },
  { name = "Probe Convect Bake",  code = "6",  min = 175, max = 500, probe = true },
  { name = "Probe Convect Roast", code = "16", min = 175, max = 500, probe = true },
  { name = "Broil",               code = "8",  min = 450, max = 550 },
  { name = "Convect Broil",       code = "9",  min = 450, max = 550 },
  { name = "Air Fry",             code = "41", min = 300, max = 500 },
  { name = "Keep Warm",           code = "24", min = 150, max = 200 },
  { name = "Proof",               code = "0",  min = 100, max = 100, proof = "1" },
  { name = "Rapid Proof",         code = "0",  min = 110, max = 110, proof = "2" },
  -- only while Sabbath mode is on (the oven then offers just this mode)
  { name = "Sabbath Bake",        code = "5",  min = 175, max = 500, sabbath = true },
}
PROBE_MIN, PROBE_MAX = 130, 185
MAX_COOK_TIME = 43140          -- 11 h 59 min
WHEN_DONE = { ["Hold Temperature"] = "1", ["Keep Warm"] = "2", ["Turn Off"] = "3" }
DONE_NAME = { ["1"] = "Hold Temperature", ["2"] = "Keep Warm", ["3"] = "Turn Off" }
local STATE_TEXT = { ["0"] = "Off", ["1"] = "Preheating", ["2"] = "Cooking", ["3"] = "Sabbath (idle)", ["4"] = "Not present" }

S = { agent = nil, said = "", apps = {}, signedIn = false, online = false, sabbath = "", remote = "", live = false }
-- per oven (cavity) state
C = {}
for _, c in ipairs(CAVS) do
  C[c] = { cav = c, st = {}, present = false, connected = false, mode = "Off", lastMode = "Bake",
    setpoint = 350, probeTarget = 160, cookTime = 0, lightLevel = nil, lightOnline = nil }
end

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------
local function Prop(n) return (Properties and Properties[n]) or "" end

DEBUG_MINUTES = 10
DEBUG_ON = false
local debugTimer = nil

function Dbg(...)
  if not DEBUG_ON then return end
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  print("[Whirlpool Oven Control] " .. table.concat(t, " "))
  if HubReporter then HubReporter.Log("debug", table.concat(t, " ")) end
end

function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Whirlpool Oven Control] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
    end)
  elseif was then
    print("[Whirlpool Oven Control] Debug Mode Off")
  end
end

local shown = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if shown[n] == v then return end
  shown[n] = v
  C4:UpdateProperty(n, v)
end

local vars = {}
local function SetVar(n, v)
  v = tostring(v)
  if vars[n] == v then return end
  vars[n] = v
  C4:SetVariable(n, v)
end

-- alert: the oven or the cloud refused something (shows the Needs attention tile icon for 2 minutes);
-- a command this driver refused itself only shows in Last Error and on the page
function SetError(msg, cav, alert)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  Dbg("ERROR:", msg)
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
  for _, c in ipairs(CAVS) do
    if not cav or cav == c then C[c].lastError = { text = tostring(msg), at = os.time(), alert = alert } end
  end
  if UpdateIcon then pcall(UpdateIcon) end
  if alert then C4:SetTimer(121000, function() pcall(UpdateIcon) end) end
  if PublishPage then pcall(PublishPage) end
end

local lastCommands = {}
function LogCommand(cmd, params)
  local parts = {}
  for k, v in pairs(params or {}) do
    if type(v) ~= "table" then parts[#parts + 1] = tostring(k) .. "=" .. tostring(v) end
  end
  table.sort(parts)
  table.insert(lastCommands, 1, os.date("%H:%M:%S") .. " " .. cmd .. (#parts > 0 and (" {" .. table.concat(parts, ", ") .. "}") or ""))
  while #lastCommands > 10 do table.remove(lastCommands) end
  SetProp("Last Commands Received", table.concat(lastCommands, " | "))
end

local function Fire(e) C4:FireEvent(e) end
local function C10ToF(v)
  local n = tonumber(v)
  if not n or n <= 0 or n >= 65000 then return nil end
  return math.floor(n / 10 * 9 / 5 + 32 + 0.5)
end
local function FToC10(f) return math.floor((f - 32) * 5 / 9 * 10 + 0.5) end

function OvenName(c)
  local n = Prop(CAV_WORD[c] .. " Oven Name")
  if n == "" then n = CAV_WORD[c] .. " Oven" end
  return n
end
-- which oven an event, variable or command means: "Upper"/"Lower" or the oven's own name
function CavFrom(v)
  v = tostring(v or ""):lower()
  for _, c in ipairs(CAVS) do
    if v == c:lower() or v == CAV_WORD[c]:lower() or v == (CAV_WORD[c] .. " oven"):lower() or v == OvenName(c):lower() then return c end
  end
  return nil
end
local function EventName(c, e) return CAV_WORD[c] .. " Oven " .. e end
local function VarName(c, n) return CAV_WORD[c]:upper() .. "_" .. n end

---------------------------------------------------------------------------
-- modes
---------------------------------------------------------------------------
function ModeByName(name)
  name = tostring(name or ""):lower()
  for _, m in ipairs(MODES) do if m.name:lower() == name then return m end end
end

function Spec(c, m)
  if c == "U" and m.upper then
    local e = {}
    for k, v in pairs(m) do e[k] = v end
    for k, v in pairs(m.upper) do e[k] = v end
    return e
  end
  return m
end

function ModeByCode(code)
  for _, m in ipairs(MODES) do
    if m.code == tostring(code) and not m.food and not m.proof and not m.probe then return m end
  end
end

function DetectMode(st)
  if st.proof ~= "" and st.proof ~= "0" then
    for _, m in ipairs(MODES) do if m.proof == st.proof then return m end end
  end
  if st.easy and st.easy ~= "" and st.easy ~= "0" then
    for _, m in ipairs(MODES) do
      if not m.probe and (m.easy == st.easy or (m.upper and m.upper.easy == st.easy)) then return m end
    end
  end
  if st.food ~= "" and st.food ~= "0" and (st.mode == "0" or st.mode == "") then
    for _, m in ipairs(MODES) do if m.food == st.food then return m end end
  end
  if C10ToF(st.probeTarget) then
    for _, m in ipairs(MODES) do if m.probe and m.code == st.mode then return m end end
  end
  return ModeByCode(st.mode)
end

-- "<Upper|Lower> Mode - <name>" Yes/No properties pick each oven's modes
function ModeOn(c, m) return Prop(CAV_WORD[c] .. " Mode - " .. m.name) ~= "No" end
function EnabledModes(c)
  local list = {}
  if S.sabbath == "1" then return { ModeByName("Sabbath Bake") } end
  for _, m in ipairs(MODES) do if ModeOn(c, m) and not m.sabbath then list[#list + 1] = m end end
  if #list == 0 then for _, m in ipairs(MODES) do if not m.sabbath then list[#list + 1] = m end end end
  return list
end
function WhenDone(c, m) return WHEN_DONE[Prop(CAV_WORD[c] .. " When Done - " .. m.name)] or "1" end

-- show only the When Done properties of each oven's modes, and hide the Lower oven's settings on a single oven
function ShowProps()
  for _, c in ipairs(CAVS) do
    local on = {}
    for _, m in ipairs(EnabledModes(c)) do on[m.name] = true end
    local hideAll = c == "L" and S.said ~= "" and S.single == true
    for _, m in ipairs(MODES) do
      if not m.sabbath then
        pcall(C4.SetPropertyAttribs, C4, CAV_WORD[c] .. " Mode - " .. m.name, hideAll and 1 or 0)
        pcall(C4.SetPropertyAttribs, C4, CAV_WORD[c] .. " When Done - " .. m.name, (on[m.name] and not hideAll) and 0 or 1)
      end
    end
  end
end

---------------------------------------------------------------------------
-- status from the agent (both ovens of the appliance)
---------------------------------------------------------------------------
function ApplyStatus(p)
  S.lastStatus = p
  S.online = p.ONLINE ~= "0"
  S.live = p.LIVE == "1"
  local prevSabbath = S.sabbath
  S.sabbath = p.SABBATH or ""
  S.remote = p.REMOTE or ""
  local anyConnected = false
  for _, c in ipairs(CAVS) do
    local o = C[c]
    local function f(k) return p[c .. "_" .. k] or "" end
    local prev = o.st
    local st = {
      state = f("STATE"), mode = f("MODE"), temp = f("TEMP"), target = f("TARGET"),
      light = f("LIGHT"), door = f("DOOR"), food = f("FOOD"), easy = f("EASY"), proof = f("PROOF"),
      probeIn = f("PROBE_IN"), probeTarget = f("PROBE_TARGET"), probeTemp = f("PROBE_TEMP"), probeDisplay = f("PROBE_DISPLAY"),
      cookSet = f("COOKTIME_SET"), cookLeft = f("COOKTIME_LEFT"), cookState = f("COOKTIME_STATE"),
    }
    -- a light just switched from here: keep showing the asked-for state until the oven confirms (or the wait ends)
    local lw = o.lightWant
    if lw then
      if st.light == lw.value then o.lightWant = nil
      elseif os.time() < lw.untilT then st.light = lw.value end
    end
    o.st = st
    o.present = st.state ~= "" and st.state ~= "4"
    local connected = S.online and o.present
    if connected ~= o.connected then
      o.connected = connected
      if o.present then Fire(EventName(c, connected and "Online" or "Offline")) end
    end
    if connected then anyConnected = true end

    local cooking = st.state == "1" or st.state == "2"
    local m = DetectMode(st)
    local mode = "Off"
    if cooking then mode = m and m.name or (ModeByName(o.mode) and o.mode or "Bake"); o.lastMode = mode end
    if o.expect and os.time() < o.expect.untilT and mode ~= o.expect.mode then mode = o.expect.mode end
    o.mode = mode
    o.unknown = cooking and not m
    local target = C10ToF(st.target)
    if target and cooking and not (o.expect and os.time() < o.expect.untilT) then o.setpoint = target end
    o.tempF = cooking and C10ToF(st.temp) or nil
    -- probe
    local plugged = st.probeIn == "1"
    o.probeF = plugged and (C10ToF(st.probeDisplay) or C10ToF(st.probeTemp)) or nil
    local pt = C10ToF(st.probeTarget)
    if pt and cooking and not (o.expect and os.time() < o.expect.untilT) then o.probeTarget = math.floor(pt / 5 + 0.5) * 5 end
    local probeMode = ModeByName(mode) and ModeByName(mode).probe
    if probeMode and o.probeF and o.probeF >= o.probeTarget then
      if not o.probeFired then o.probeFired = true; Fire(EventName(c, "Probe Target Reached")) end
    elseif not probeMode then o.probeFired = nil end
    -- cook time
    local set, left = tonumber(st.cookSet) or 0, tonumber(st.cookLeft) or 0
    local wasRunning = o.cookRunning
    o.cookRunning = cooking and (st.cookState == "1" or left > 0)
    -- cook time finished: the timer ran out (the oven then holds, keeps warm or turns off)
    if wasRunning and not o.cookRunning and (tonumber(prev.cookLeft) or 0) > 0 and (tonumber(prev.cookLeft) or 0) <= 120 then
      o.done = os.time()
      Fire(EventName(c, "Cook Time Complete"))
    end
    if o.done and ((prev.state ~= "1" and prev.state ~= "2" and cooking and not wasRunning and o.cookRunning)
      or (st.door == "1" and prev.door == "0") or os.time() - o.done > 1800) then o.done = nil end
    if not (o.holdExpect and os.time() < o.holdExpect) then o.cookTime = (cooking and set > 0) and set or 0 end

    -- events
    if o.present and prev.state ~= nil then
      if prev.state == "1" and st.state == "2" then Fire(EventName(c, "Preheat Complete")) end
      if prev.state ~= "1" and prev.state ~= "2" and cooking then Fire(EventName(c, "Cooking Started")) end
      if (prev.state == "1" or prev.state == "2") and st.state == "0" then Fire(EventName(c, "Turned Off")) end
      if prev.door ~= nil and prev.door ~= st.door and st.door ~= "" then Fire(EventName(c, st.door == "1" and "Door Opened" or "Door Closed")) end
      if prev.light ~= nil and prev.light ~= st.light and st.light ~= "" then Fire(EventName(c, st.light == "1" and "Light On" or "Light Off")) end
      if prev.probeIn ~= nil and prev.probeIn ~= st.probeIn and st.probeIn ~= "" then Fire(EventName(c, plugged and "Probe Plugged In" or "Probe Removed")) end
    end

    -- variables
    SetVar(VarName(c, "COOK_MODE"), mode)
    SetVar(VarName(c, "OVEN_STATE"), o.present and (STATE_TEXT[st.state] or "Unknown") or "Not present")
    SetVar(VarName(c, "TARGET_TEMP_F"), o.setpoint)
    SetVar(VarName(c, "CURRENT_TEMP_F"), o.tempF or 0)
    SetVar(VarName(c, "IS_COOKING"), cooking and "1" or "0")
    SetVar(VarName(c, "IS_PREHEATING"), st.state == "1" and "1" or "0")
    SetVar(VarName(c, "LIGHT_ON"), st.light == "1" and "1" or "0")
    SetVar(VarName(c, "DOOR_OPEN"), st.door == "1" and "1" or "0")
    SetVar(VarName(c, "PROBE_PLUGGED"), plugged and "1" or "0")
    SetVar(VarName(c, "PROBE_TEMP_F"), o.probeF or 0)
    SetVar(VarName(c, "PROBE_TARGET_F"), o.probeTarget)
    SetVar(VarName(c, "COOK_TIME_LEFT_MIN"), o.cookRunning and math.ceil(left / 60) or math.ceil(((cooking and set) or 0) / 60))
    local summary = "Not present"
    if o.present then
      summary = (connected and (STATE_TEXT[st.state] or ("Unknown (" .. st.state .. ")")) or "Offline")
      if cooking then summary = summary .. ", " .. mode .. " " .. o.setpoint .. " F" .. (o.tempF and (" (now " .. o.tempF .. " F)") or "") end
      if o.unknown then summary = summary .. " - unrecognised cook mode " .. st.mode end
      summary = summary .. ", door " .. (st.door == "1" and "open" or "closed") .. ", light " .. (st.light == "1" and "on" or "off")
    end
    SetProp(CAV_WORD[c] .. " Oven", summary)
    UpdateLeds(c)
  end
  local single = not C.L.present and C.U.present
  if single ~= S.single then S.single = single; ShowProps() end
  SetVar("IS_ONLINE", anyConnected and "1" or "0")
  SetVar("SABBATH", S.sabbath == "1" and "1" or "0")
  SetVar("REMOTE_START", S.remote == "1" and "1" or "0")
  if S.sabbath ~= prevSabbath and (S.sabbath == "1" or prevSabbath == "1") then
    Fire(S.sabbath == "1" and "Sabbath Mode On" or "Sabbath Mode Off")
    ShowProps()
  end
  SetProp("Sabbath Mode", S.sabbath == "1" and "On" or (S.sabbath == "0" and "Off" or "-"))
  SetProp("Remote Start", S.remote == "1" and "On" or (S.remote == "0" and "Off" or "-"))
  SetProp("Live Updates", S.live and "Connected" or "Polling (live updates down)")
  SetProp("Status", anyConnected and "Connected" or (S.online and "Ovens not reported" or "Oven offline"))
  UpdateIcon()
  PublishPage()
end

-- tile icon: the most active oven (cooking if either is cooking)
ICON_TEXT = { off = "Off", preheat = "Preheating", cooking = "Cooking", done = "Cook time done", door = "Door open", error = "Needs attention", offline = "Offline" }
function UpdateIcon()
  local any, icon = false, "off"
  local rank = { off = 1, door = 2, done = 3, preheat = 4, cooking = 5, error = 6 }
  for _, c in ipairs(CAVS) do
    local o, st = C[c], C[c].st
    if o.present and o.connected then
      any = true
      local i = "off"
      if o.unknown or (o.lastError and o.lastError.alert and os.time() - o.lastError.at < 120) then i = "error"
      elseif st.state == "2" then i = "cooking"
      elseif st.state == "1" then i = "preheat"
      elseif o.done then i = "done"
      elseif st.door == "1" then i = "door" end
      if rank[i] > rank[icon] then icon = i end
    end
  end
  if not any then icon = "offline" end
  if icon ~= S.icon then
    S.icon = icon
    C4:SendToProxy(PAGE_PROXY, "ICON_CHANGED", { icon = icon, icon_description = ICON_TEXT[icon] })
  end
end

---------------------------------------------------------------------------
-- commands to the agent
---------------------------------------------------------------------------
function Send(c, action, params)
  if not S.agent then SetError("Whirlpool Cloud Agent not found", c); Fire("Command Failed"); return end
  if S.said == "" then SetError("Choose an oven in the Oven property", c); Fire("Command Failed"); return end
  local p = { DEVICE = tostring(C4:GetDeviceID()), OVEN = S.said .. ":" .. c, ACTION = action }
  for k, v in pairs(params or {}) do p[k] = v end
  S.lastCmdCav = c
  Dbg("Command", c, action)
  C4:SendToDevice(S.agent, "WH_COMMAND", p, true)
end

function Clamp(f, m)
  f = math.floor((tonumber(f) or m.min) / 5 + 0.5) * 5
  if f < m.min then f = m.min end
  if f > m.max then f = m.max end
  return f
end

function Offered(c, name)
  for _, m in ipairs(EnabledModes(c)) do if m.name:lower() == tostring(name or ""):lower() then return m end end
end

-- start (or restart) a cook with everything the oven needs
function StartCook(c, modeName, f, opts)
  opts = opts or {}
  local o = C[c]
  if not o.present then SetError(OvenName(c) .. " is not on this oven", c); Fire("Command Failed"); return end
  local m = Offered(c, modeName)
  if not m then SetError("Mode not offered on " .. OvenName(c) .. ": " .. tostring(modeName), c); Fire("Command Failed"); return end
  f = Clamp(f or o.setpoint, m)
  if opts.probe and m.probe then
    local pt = math.floor(tonumber(opts.probe) / 5 + 0.5) * 5
    o.probeTarget = math.max(PROBE_MIN, math.min(PROBE_MAX, pt))
  end
  if opts.cookTime ~= nil then
    local secs = math.floor(tonumber(opts.cookTime) or 0)
    if secs > 0 then secs = math.floor(math.max(60, math.min(MAX_COOK_TIME, secs)) / 60) * 60 else secs = 0 end
    o.cookTime = secs
    o.holdExpect = os.time() + 20
  end
  if opts.whenDone and WHEN_DONE[opts.whenDone] then SetWhenDone(c, m, opts.whenDone) end
  o.mode, o.lastMode, o.setpoint = m.name, m.name, f
  o.expect = { mode = m.name, untilT = os.time() + 20 }
  local sp, st = Spec(c, m), o.st
  local function set(v) return v and v ~= "" and v ~= "0" end
  local attrs = { "CycleSetCommonMode=" .. sp.code, "CycleSetTargetTemp=" .. FToC10(f) }
  if sp.food or set(st.food) then attrs[#attrs + 1] = "CycleSetConvectBakeFood=" .. (sp.food or "0") end
  if sp.easy or set(st.easy) then attrs[#attrs + 1] = "CycleSetEasyConvectFood=" .. (sp.easy or "0") end
  if sp.proof or set(st.proof) then attrs[#attrs + 1] = "CycleSetBreadProof=" .. (sp.proof or "0") end
  if sp.probe or C10ToF(st.probeTarget) then
    attrs[#attrs + 1] = "CycleSetMeatProbeTargetTemp=" .. (sp.probe and FToC10(o.probeTarget) or 0)
  end
  attrs[#attrs + 1] = "OpSetCookTimeCompleteAction=" .. WhenDone(c, m)
  if (o.cookTime or 0) > 0 then
    attrs[#attrs + 1] = "TimeSetCookTimeSet=" .. o.cookTime
  elseif set(st.cookSet) or (tonumber(st.cookLeft) or 0) > 0 then
    attrs[#attrs + 1] = "TimeSetCookTimeSet=0"
  end
  Send(c, "SET", { ATTRS = table.concat(attrs, ";"), START = "1", WHAT = "Start " .. m.name })
  PublishPage()
end

function OvenOff(c)
  local o = C[c]
  o.mode, o.cookTime = "Off", 0
  o.expect = { mode = "Off", untilT = os.time() + 20 }
  Send(c, "STOP")
  PublishPage()
end

function Light(c, on)
  local o = C[c]
  if on == nil then on = o.st.light ~= "1" end
  o.st.light = on and "1" or "0"
  local want = { value = o.st.light, untilT = os.time() + 10 }
  o.lightWant = want
  C4:SetTimer(10500, function()
    if o.lightWant ~= want then return end
    o.lightWant = nil
    local reported = S.lastStatus and S.lastStatus[c .. "_LIGHT"] or ""
    if reported ~= want.value then
      -- the oven never confirmed: show its real state again
      o.st.light = reported
      SetVar(VarName(c, "LIGHT_ON"), reported == "1" and "1" or "0")
      UpdateLeds(c); ReportLight(c)
      SetError(OvenName(c) .. " light did not respond", c)
      PublishPage()
    end
  end)
  SetVar(VarName(c, "LIGHT_ON"), on and "1" or "0")
  UpdateLeds(c)
  Send(c, "LIGHT", { VALUE = on and "1" or "0" })
  PublishPage()
end

function SetWhenDone(c, m, v)
  if not WHEN_DONE[v] then return false end
  local n = CAV_WORD[c] .. " When Done - " .. m.name
  if Properties then Properties[n] = v end
  C4:UpdateProperty(n, v)
  return true
end

function SabbathControl() return Prop("Sabbath Control") == "Allow On/Off" end
function Sabbath(on)
  if not SabbathControl() then
    SetError("Sabbath mode is status only - set Sabbath Control to Allow On/Off to switch it from Control4")
    return
  end
  if on == nil then on = S.sabbath ~= "1" end
  Send("U", "SYS", { ATTRS = "Sys_OperationSetSabbathModeEnabled=" .. (on and "1" or "0"), WHAT = "Sabbath mode" })
end

---------------------------------------------------------------------------
-- oven lights: one light_v2 device per oven, plus keypad buttons
---------------------------------------------------------------------------
local function Hex(v)
  local r, g, b = tostring(v or ""):match("(%d+)%s*,%s*(%d+)%s*,%s*(%d+)")
  if r then return string.format("%02x%02x%02x", tonumber(r), tonumber(g), tonumber(b)) end
  return nil
end

function SendColors(binding)
  local on = Hex(Prop("LED On Color")) or "ffffff"
  local off = Hex(Prop("LED Off Color")) or "000000"
  C4:SendToProxy(binding, "BUTTON_COLORS", { ON_COLOR = { COLOR_STR = on }, OFF_COLOR = { COLOR_STR = off } }, "NOTIFY")
end

local function Led(binding, on) C4:SendToProxy(binding, "MATCH_LED_STATE", { STATE = on and "1" or "0" }) end

function UpdateLeds(c)
  local on = C[c].st.light == "1"
  Led(BUTTONS[c].toggle, on)
  Led(BUTTONS[c].on, on)
  Led(BUTTONS[c].off, not on)
  ReportLight(c)
end

-- relay feedback: closed = light on, opened = light off
function ReportLight(c, force)
  local o = C[c]
  local level = (o.st.light == "1") and "1" or "0"
  if level == o.lightLevel and not force then return end
  o.lightLevel = level
  local on = level == "1"
  C4:SendToProxy(LIGHT_RELAY[c], on and "CLOSED" or "OPENED", {}, "NOTIFY")
  C4:SendToProxy(LIGHT_RELAY[c], on and "STATE_CLOSED" or "STATE_OPENED", {}, "NOTIFY")
end


local lastRelay = {}
function RelayCommand(c, cmd)
  if cmd == "CLOSE" then Light(c, true)
  elseif cmd == "OPEN" then Light(c, false)
  elseif cmd == "TOGGLE" or cmd == "TRIGGER" then
    -- a TRIGGER is a short close then open; treat it as one toggle
    local now = os.time()
    if lastRelay[c] and now - lastRelay[c] < 1 then return end
    lastRelay[c] = now
    Light(c, nil)
  elseif cmd == "GET_STATE" or cmd == "GET_RELAY_STATE" then ReportLight(c, true) end
end

local function ButtonCav(id)
  for _, c in ipairs(CAVS) do
    for kind, b in pairs(BUTTONS[c]) do if b == id then return c, kind end end
  end
end

---------------------------------------------------------------------------
-- the page (proxy 5001): reads the PANEL_STATE variable (and DataToUI), sends
-- C4.sendCommand("PANEL", '{"action":..,"target":"U"|"L"}')
---------------------------------------------------------------------------
local function JsonStr(s)
  s = tostring(s == nil and "" or s)
  s = s:gsub('[%c"\\]', function(ch)
    if ch == '"' then return '\\"' elseif ch == "\\" then return "\\\\" end
    return string.format("\\u%04x", ch:byte())
  end)
  return '"' .. s .. '"'
end
local function JsonBool(b) return b and "true" or "false" end
local function JsonNum(n) return n and tostring(n) or "null" end

function OvenJson(c)
  local o, st = C[c], C[c].st
  local cooking = st.state == "1" or st.state == "2"
  local modes = {}
  for _, m in ipairs(EnabledModes(c)) do
    modes[#modes + 1] = "{" .. table.concat({ '"name":' .. JsonStr(m.name), '"min":' .. m.min, '"max":' .. m.max,
      '"probe":' .. JsonBool(m.probe), '"done":' .. JsonStr(DONE_NAME[WhenDone(c, m)]) }, ",") .. "}"
  end
  local set, left = tonumber(st.cookSet) or 0, tonumber(st.cookLeft) or 0
  local err = o.lastError and (os.time() - o.lastError.at < 60) and o.lastError.text or ""
  local text
  if S.said == "" then text = "No oven chosen"
  elseif st.state == nil then text = "Connecting"
  elseif not o.connected then text = S.online and "Not connected" or "Oven offline"
  else text = STATE_TEXT[st.state] or "Unknown" end
  local both = C.U.present and C.L.present
  local lowerLeft = Prop("Lower Oven Side") ~= "Right"
  local side = not both and "R" or ((c == "L") == lowerLeft and "L" or "R")
  return "{" .. table.concat({
    '"id":' .. JsonStr(c), '"name":' .. JsonStr(OvenName(c)), '"side":' .. JsonStr(side), '"double":' .. JsonBool(both),
    '"connected":' .. JsonBool(o.connected), '"text":' .. JsonStr(text),
    '"cooking":' .. JsonBool(cooking), '"preheating":' .. JsonBool(st.state == "1"),
    '"mode":' .. JsonStr(cooking and o.mode or ""), '"lastMode":' .. JsonStr(o.lastMode),
    '"setpoint":' .. JsonNum(o.setpoint), '"temp":' .. JsonNum(o.tempF),
    '"modes":[' .. table.concat(modes, ",") .. "]",
    '"probeMin":' .. PROBE_MIN, '"probeMax":' .. PROBE_MAX, '"probeTarget":' .. JsonNum(o.probeTarget),
    '"probeIn":' .. JsonBool(st.probeIn == "1"), '"probeTemp":' .. JsonNum(o.probeF),
    '"cookSet":' .. ((cooking and set > 0) and set or 0), '"cookLeft":' .. ((cooking and left > 0) and left or 0),
    '"cookRunning":' .. JsonBool(o.cookRunning), '"finished":' .. JsonBool(o.done ~= nil), '"maxCook":' .. MAX_COOK_TIME,
    '"light":' .. (st.light == "1" and "true" or (st.light == "0" and "false" or "null")),
    '"door":' .. (st.door == "1" and "true" or (st.door == "0" and "false" or "null")),
    '"sabbath":' .. JsonBool(S.sabbath == "1"), '"sabbathControl":' .. JsonBool(SabbathControl()),
    '"remote":' .. (S.remote == "1" and "true" or (S.remote == "0" and "false" or "null")),
    '"error":' .. JsonStr(err),
  }, ",") .. "}"
end

-- page state: the first oven's fields at the top level, the other oven in "others"
function PageBody()
  local list = {}
  for _, c in ipairs(CAVS) do if C[c].present or (c == "U" and not C.L.present) then list[#list + 1] = c end end
  if #list == 0 then list = { "U" } end
  local first = OvenJson(list[1]):sub(2, -2)
  local others = {}
  for i = 2, #list do others[#others + 1] = OvenJson(list[i]) end
  return first .. ',"others":[' .. table.concat(others, ",") .. "]"
end

function PublishPage(force)
  local body = PageBody()
  if not force and body == S.pageBody then return end
  S.pageBody = body
  S.pageSeq = (S.pageSeq or 0) + 1
  local json = '{"v":1,"seq":' .. S.pageSeq .. "," .. body .. "}"
  S.pageJson = json
  pcall(C4.SetVariable, C4, "PANEL_STATE", json)
  pcall(C4.SendDataToUI, C4, "PANEL_STATE", { json = json })
end

local function PGet(t, k)
  if t[k] ~= nil then return t[k] end
  k = k:lower()
  for key, v in pairs(t) do if tostring(key):lower() == k then return v end end
  return nil
end

-- the Navigator can hand JSON booleans over as strings ("True"/"False")
local function Truthy(v)
  if v == true then return true end
  v = tostring(v or ""):lower()
  return v == "true" or v == "1" or v == "on" or v == "yes"
end

function PageCommand(tParams)
  local action = PGet(tParams, "ACTION")
  if not action then
    for _, v in pairs(tParams) do
      if type(v) == "string" and v:find('"action"') then
        local ok, t = pcall(C4.JsonDecode, C4, v)
        if ok and type(t) == "table" then tParams = t; action = PGet(t, "ACTION") end
      end
    end
  end
  action = tostring(action or ""):upper()
  S.pageSeen = os.date("%Y-%m-%d %H:%M:%S") .. " " .. action
  if action == "LOG" then
    local text = tostring(PGet(tParams, "TEXT") or "")
    S.pageLog = S.pageLog or {}
    table.insert(S.pageLog, os.date("%H:%M:%S") .. " " .. text)
    while #S.pageLog > 20 do table.remove(S.pageLog, 1) end
    if HubReporter then pcall(HubReporter.Log, "info", "Page: " .. text) end
    return
  end
  if action == "GET_STATE" or action == "" then PublishPage(true); return end
  LogCommand("Page " .. action, tParams)
  local c = CavFrom(PGet(tParams, "TARGET"))
  if action == "SABBATH" then
    Sabbath(Truthy(PGet(tParams, "ON")))
  elseif action == "REFRESH" then
    Send("U", "REFRESH")
  elseif not c then
    -- an oven command must say which oven; never guess
    SetError("Page command without an oven: " .. action)
  elseif action == "START" then
    StartCook(c, PGet(tParams, "MODE"), tonumber(PGet(tParams, "TEMP")),
      { probe = tonumber(PGet(tParams, "PROBE")), cookTime = tonumber(PGet(tParams, "COOKTIME")) or 0, whenDone = PGet(tParams, "WHENDONE") })
  elseif action == "STOP" then OvenOff(c)
  elseif action == "LIGHT" then
    Light(c, Truthy(PGet(tParams, "ON")))
  elseif action == "WHEN_DONE" then
    local m = ModeByName(PGet(tParams, "MODE"))
    if not (m and SetWhenDone(c, m, tostring(PGet(tParams, "VALUE") or ""))) then SetError("When Done not understood", c) end
  else
    SetError("Unknown page command " .. action, c)
  end
  PublishPage()
end

---------------------------------------------------------------------------
-- agent link and oven list
---------------------------------------------------------------------------
function FindAgent()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, AGENT_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do local id = tonumber(k); if id then return id end end
  end
end

function Hello()
  S.agent = S.agent or FindAgent()
  if not S.agent then
    SetProp("Bridge", "Not found - add the Whirlpool Cloud Agent")
    SetProp("Status", "Whirlpool Cloud Agent not found")
    return
  end
  SetProp("Bridge", "Whirlpool Cloud Agent (device " .. S.agent .. ")")
  C4:SendToDevice(S.agent, "WH_HELLO", { DEVICE = tostring(C4:GetDeviceID()), OVEN = S.said ~= "" and (S.said .. ":U") or "" }, true)
end

-- the agent lists cavities ("Name - Upper Oven [SAID:U]"); this driver picks the appliance
function ReceiveList(p)
  if tonumber(p.BRIDGE) then S.agent = tonumber(p.BRIDGE) end
  if p.LOADED == "0" then
    if S.said ~= "" and not C.U.connected and not C.L.connected then SetProp("Status", "Waiting for the Whirlpool Cloud Agent to sign in...") end
    return
  end
  S.signedIn = p.SIGNED_IN == "1"
  local names, order, current = {}, {}, nil
  S.apps = {}
  for line in tostring(p.ITEMS or ""):gmatch("[^|]+") do
    local said = line:match("%[([^%]:]+):%a%]$")
    if said and not names[said] then
      local name = line:gsub("%s*%[[^%]]+%]$", ""):gsub(" %- Upper Oven$", ""):gsub(" %- Lower Oven$", "")
      names[said] = name
      order[#order + 1] = name
      S.apps[name] = said
      if said == S.said then current = name end
    end
  end
  if #order == 0 then
    C4:UpdatePropertyList("Oven", "(none found)", "(none found)")
    SetProp("Status", S.signedIn and "No ovens on the account" or "Sign in on the Whirlpool Cloud Agent")
    return
  end
  if not current and S.said == "" and #order == 1 then
    current = order[1]
    S.said = S.apps[current]
    C4:PersistSetValue("Oven", S.said)
    Hello()
  end
  if current and p.LINKED == "0" then Hello() end
  if not current then order[#order + 1] = "(choose an oven)"; current = "(choose an oven)" end
  C4:UpdatePropertyList("Oven", table.concat(order, ","), current)
  if S.said == "" then SetProp("Status", "Choose an oven in the Oven property") end
  PublishPage()
end

---------------------------------------------------------------------------
-- the page tile shows under Comfort once per device (a later choice in Composer is left alone)
---------------------------------------------------------------------------
ShowPanel = { status = "Not run" }
function ShowPanel.run()
  local tile, room
  pcall(function()
    local t = C4:GetBoundConsumerDevices(0, PAGE_PROXY)
    if type(t) == "table" then for k in pairs(t) do tile = tonumber(k) break end end
  end)
  pcall(function() room = tonumber(C4:RoomGetId()) end)
  if not tile then ShowPanel.status = "Page tile not found"; return false end
  if not room or room == 0 then ShowPanel.status = "Room not found"; return false end
  pcall(function()
    C4:SendToDevice(room, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "OrderedComfortList", DEVICE_ID = tile, IS_HIDDEN = false })
  end)
  ShowPanel.status = "Sent to room " .. room .. " for tile " .. tile
  return true
end
function ShowPanel.firstInit()
  if C4:PersistGetValue("ComfortShown") == "1" then ShowPanel.status = "Shown once already (left as set in Composer)"; return end
  if ShowPanel.run() then C4:PersistSetValue("ComfortShown", "1") end
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
local lastPress = {}
function ReceivedFromProxy(idBinding, strCommand, tParams)
  tParams = tParams or {}
  if idBinding == PAGE_PROXY then Dbg("Page tile", strCommand); return end
  LogCommand(idBinding .. ":" .. strCommand, tParams)
  for _, c in ipairs(CAVS) do
    if idBinding == LIGHT_RELAY[c] then
      local ok, err = pcall(RelayCommand, c, strCommand)
      if not ok then SetError(strCommand .. ": " .. tostring(err), c) end
      return
    end
  end
  local c, kind = ButtonCav(idBinding)
  if c then
    if strCommand == "DO_PUSH" then
      local now = os.time()
      if lastPress[idBinding] and now - lastPress[idBinding] < 1 then return end
      lastPress[idBinding] = now
      if kind == "toggle" then Light(c, nil) elseif kind == "on" then Light(c, true) else Light(c, false) end
    elseif strCommand == "REQUEST_BUTTON_COLORS" then
      SendColors(idBinding); UpdateLeds(c)
    end
  end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  local c = ButtonCav(idBinding)
  if bIsBound and c then
    C4:SetTimer(500, function() SendColors(idBinding); UpdateLeds(c) end)
  elseif bIsBound and (idBinding == LIGHT_RELAY.U or idBinding == LIGHT_RELAY.L) then
    C4:SetTimer(500, function() for _, x in ipairs(CAVS) do ReportLight(x, true) end end)
  end
end

local function CmdCav(p)
  local c = CavFrom(p.Oven)
  if not c then SetError("Unknown oven: " .. tostring(p.Oven)) end
  return c
end

local USER_CMDS = {
  ["Start Cook"] = function(p)
    local c = CmdCav(p); if not c then return end
    local mins = tonumber(p["Cook Time Minutes"]) or 0
    StartCook(c, p["Cook Mode"], tonumber(p["Temperature F"]), { cookTime = mins * 60 })
  end,
  ["Oven Off"] = function(p) local c = CmdCav(p); if c then OvenOff(c) end end,
  ["Light On"] = function(p) local c = CmdCav(p); if c then Light(c, true) end end,
  ["Light Off"] = function(p) local c = CmdCav(p); if c then Light(c, false) end end,
  ["Toggle Light"] = function(p) local c = CmdCav(p); if c then Light(c, nil) end end,
  ["Set Probe Target"] = function(p)
    local c = CmdCav(p); if not c then return end
    local f = tonumber(p["Temperature F"]); if not f then return end
    C[c].probeTarget = math.max(PROBE_MIN, math.min(PROBE_MAX, math.floor(f / 5 + 0.5) * 5))
    local m = ModeByName(C[c].mode)
    if m and m.probe then StartCook(c, m.name, C[c].setpoint) end
    PublishPage()
  end,
  ["Sabbath Mode On"] = function() Sabbath(true) end,
  ["Sabbath Mode Off"] = function() Sabbath(false) end,
  ["Refresh Status"] = function() Send("U", "REFRESH") end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "WH_STATUS" then
    if tParams.SAID == S.said then ApplyStatus(tParams) end
    return
  elseif strCommand == "WH_OVEN_LIST" then
    ReceiveList(tParams); return
  elseif strCommand == "WH_ERROR" then
    SetError(tParams.MESSAGE, S.lastCmdCav, true); Fire("Command Failed"); return
  elseif strCommand == "PANEL" or strCommand == "GET_STATE" then
    if strCommand == "GET_STATE" then tParams.ACTION = "GET_STATE" end
    PageCommand(tParams); return
  end
  LogCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "Refresh" then S.agent = nil; Hello(); Send("U", "REFRESH")
    elseif a == "UpperOff" then OvenOff("U")
    elseif a == "LowerOff" then OvenOff("L") end
    return
  end
  local fn = USER_CMDS[strCommand]
  if fn then fn(tParams) end
end

function UIRequest(strCommand, tParams)
  ExecuteCommand(strCommand, tParams or {})
  return ""
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Oven" then
    local said = S.apps[v]
    if said and said ~= S.said then
      S.said = said
      C4:PersistSetValue("Oven", said)
      for _, c in ipairs(CAVS) do C[c].st, C[c].present, C[c].connected = {}, false, false end
      Hello()
    end
  elseif strProperty:match("Mode %- ") or strProperty:match("When Done %- ") or strProperty == "Sabbath Control"
    or strProperty:match("Oven Name$") or strProperty == "Lower Oven Side" then
    ShowProps()
    PublishPage()
  elseif strProperty == "LED On Color" or strProperty == "LED Off Color" then
    for _, c in ipairs(CAVS) do
      for _, b in pairs(BUTTONS[c]) do SendColors(b) end
      UpdateLeds(c)
    end
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  local vlist = { { "IS_ONLINE", "0", "BOOL" }, { "SABBATH", "0", "BOOL" }, { "REMOTE_START", "0", "BOOL" }, { "PANEL_STATE", "{}", "STRING" } }
  for _, c in ipairs(CAVS) do
    for _, v in ipairs({ { "COOK_MODE", "Off", "STRING" }, { "OVEN_STATE", "", "STRING" }, { "TARGET_TEMP_F", "0", "NUMBER" },
      { "CURRENT_TEMP_F", "0", "NUMBER" }, { "IS_COOKING", "0", "BOOL" }, { "IS_PREHEATING", "0", "BOOL" }, { "LIGHT_ON", "0", "BOOL" },
      { "DOOR_OPEN", "0", "BOOL" }, { "PROBE_PLUGGED", "0", "BOOL" }, { "PROBE_TEMP_F", "0", "NUMBER" }, { "PROBE_TARGET_F", "160", "NUMBER" },
      { "COOK_TIME_LEFT_MIN", "0", "NUMBER" } }) do
      vlist[#vlist + 1] = { VarName(c, v[1]), v[2], v[3] }
    end
  end
  for _, v in ipairs(vlist) do C4:AddVariable(v[1], v[2], v[3], true, false) end
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  shown["Debug Mode"] = nil
  local said = C4:PersistGetValue("Oven")
  if type(said) == "string" then S.said = said end
  SetProp("Status", "Looking for the Whirlpool Cloud Agent...")
  SetProp("Last Commands Received", "")
  ShowProps()
  for _, c in ipairs(CAVS) do ReportLight(c, true) end
  C4:SendToProxy(PAGE_PROXY, "ICON_CHANGED", { icon = "offline", icon_description = "Connecting" })
  S.icon = "offline"
  PublishPage(true)
  C4:SetTimer(3000, function() Hello() end)
  C4:SetTimer(3500, function() C4:SendToProxy(PAGE_PROXY, "URL_CHANGED", { url = PAGE_URL }) end)
  C4:SetTimer(5000, function() ShowPanel.firstInit() end)
  C4:SetTimer(300000, function() Hello() end, true)
  HubSetup()
end

---------------------------------------------------------------------------
-- Driver Hub (read-only report for Claude) and GitHub updates
---------------------------------------------------------------------------
function ControlReport()
  local lines = {
    "Whirlpool Oven Control " .. DRIVER_VERSION,
    "Status: " .. Prop("Status") .. "   Bridge: " .. Prop("Bridge"),
    "Remote Start: " .. Prop("Remote Start") .. "   Sabbath: " .. Prop("Sabbath Mode") .. "   Live Updates: " .. Prop("Live Updates"),
  }
  for _, c in ipairs(CAVS) do
    local o, names = C[c], {}
    for _, m in ipairs(EnabledModes(c)) do names[#names + 1] = m.name end
    lines[#lines + 1] = OvenName(c) .. " (" .. CAV_WORD[c]:lower() .. "): " .. Prop(CAV_WORD[c] .. " Oven")
    if o.present then
      lines[#lines + 1] = "  raw: mode " .. tostring(o.st.mode) .. ", state " .. tostring(o.st.state) .. ", food " .. tostring(o.st.food)
        .. ", easy " .. tostring(o.st.easy) .. ", proof " .. tostring(o.st.proof) .. ", target " .. tostring(o.st.target)
      lines[#lines + 1] = "  modes: " .. table.concat(names, ", ")
    end
  end
  lines[#lines + 1] = "Last Error: " .. Prop("Last Error")
  lines[#lines + 1] = "Last Commands: " .. Prop("Last Commands Received")
  lines[#lines + 1] = "Page: last state " .. (S.pageJson and (#S.pageJson .. " bytes") or "none yet") .. ", last message from page " .. (S.pageSeen or "none yet")
  lines[#lines + 1] = "Page tile: " .. tostring(ShowPanel.status)
  if S.pageLog and #S.pageLog > 0 then lines[#lines + 1] = "Page log: " .. table.concat(S.pageLog, " | ") end
  return table.concat(lines, "\n")
end

function HubSetup()
  pcall(HubReporter.Setup, {
    name = "Whirlpool Oven Control",
    version = DRIVER_VERSION,
    actions = {
      { id = "control_report", label = "Oven Control Report", readonly = true,
        description = "Both ovens: state, modes, raw cloud values, page status",
        run = function() return ControlReport() end },
      { id = "panel_state", label = "Page State", readonly = true,
        description = "The JSON state last sent to the oven page",
        run = function() return S.pageJson or "(nothing sent yet)" end },
    },
    state = function()
      return { upper = C.U.mode, lower = C.L.mode, connected = C.U.connected or C.L.connected, sabbath = Prop("Sabbath Mode") }
    end,
  })
  pcall(TheoryUpdater.Setup, { repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.agent then C4:SendToDevice(S.agent, "WH_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true) end
end

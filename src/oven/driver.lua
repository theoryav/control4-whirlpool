--[[
  Whirlpool Oven for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  One oven cavity on the thermostat proxy. Cook modes are the HVAC modes,
  the setpoint is the oven temperature (F), and the oven light can be driven
  from a keypad or switch button binding. Talks to the cloud through the
  Whirlpool Cloud Agent, which this driver finds automatically.
  The oven light is a second proxy (light_v2), so it shows up as its own
  light in Composer and the Control4 lighting interface.
]]

DRIVER_VERSION = "2026.12.30.4"
UPDATE_REPO = "theoryav/control4-whirlpool"

require("hub_reporter")
require("theory_updater")
AGENT_C4Z = "whirlpool_cloud_agent.c4z"
OVEN_C4Z = "whirlpool_oven.c4z"

local PROXY = 5001
local LIGHT_PROXY = 5002
PANEL_PROXY = 5003          -- oven page tile (web view)
PANEL_URL = "controller://driver/whirlpool_oven/index.html"
local BTN_TOGGLE, BTN_ON, BTN_OFF = 300, 301, 302
local LIGHT_BUTTONS = { BTN_TOGGLE, BTN_ON, BTN_OFF }
local SETPOINT_DELAY = 1500    -- ms; arrow presses are gathered into one command

-- Cook modes and setpoint ranges in F. code = CycleSetCommonMode. Some modes are not just a mode code:
-- Convect Pastry sets CycleSetConvectBakeFood, Proof / Rapid Proof set CycleSetBreadProof (mode 0),
-- the Probe modes are Bake / Convect Bake / Convect Roast with a probe target
-- (captured from a KitchenAid double oven, Nov 2026). Temperatures are sent as set (no convect conversion).
-- upper = how the Upper cavity does it when different: on that oven its Convect Bake / Convect Roast
-- are CycleSetEasyConvectFood 3 / 4 with mode 0.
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

-- hold = the oven's cook time (1 min to 11 h 59 min)
HOLDS = {
  { "15 Minutes", 900 }, { "30 Minutes", 1800 }, { "45 Minutes", 2700 }, { "1 Hour", 3600 },
  { "1 Hour 30 Minutes", 5400 }, { "2 Hours", 7200 }, { "3 Hours", 10800 }, { "4 Hours", 14400 },
  { "6 Hours", 21600 }, { "8 Hours", 28800 }, { "11 Hours 59 Minutes", 43140 },
}
MAX_COOK_TIME = 43140
local holdNames = { "Off" }
for _, h in ipairs(HOLDS) do holdNames[#holdNames + 1] = h[1] end
holdNames[#holdNames + 1] = "Hold Until"
HOLD_MODES = table.concat(holdNames, ",")

local STATE_TEXT = { ["0"] = "Off", ["1"] = "Preheating", ["2"] = "Cooking", ["3"] = "Sabbath (idle)", ["4"] = "Not present" }

S = {
  agent = nil, oven = "", items = {}, signedIn = false,
  st = {},                  -- last status for this cavity
  mode = "Off", hvacState = "Off", holdMode = "Off",
  probeTarget = 160,        -- F, used by the Probe modes
  lastMode = "Bake",        -- cook mode used by "Heat" and the range while off
  setpoint = 350,           -- F
  pendingSetpoint = nil, setpointTimer = nil,
}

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
  print("[Whirlpool Oven] " .. table.concat(t, " "))
  if HubReporter then HubReporter.Log("debug", table.concat(t, " ")) end
end

function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Whirlpool Oven] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
    end)
  elseif was then
    print("[Whirlpool Oven] Debug Mode Off")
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

function SetError(msg)
  S.lastError = { text = tostring(msg), at = os.time() }
  if PublishPage then pcall(PublishPage) end
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  Dbg("ERROR:", msg)
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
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

local function Notify(cmd, params)
  C4:SendToProxy(PROXY, cmd, params or {}, "NOTIFY")
end

local function C10ToF(v)
  local n = tonumber(v)
  if not n or n == 0 or n >= 60000 then return nil end   -- 65359 = "no value" while a cycle ends
  return math.floor(n / 10 * 9 / 5 + 32 + 0.5)
end

local function FToC10(f) return math.floor((f - 32) * 5 / 9 * 10 + 0.5) end
local function FToC(f) return math.floor((f - 32) * 5 / 9 + 0.5) end

function ModeByName(name)
  name = tostring(name or ""):lower()
  for _, m in ipairs(MODES) do if m.name:lower() == name then return m end end
end

-- the mode as this cavity runs it
function Spec(m)
  if (S.oven:match(":(%a)$") or "U") == "U" and m.upper then
    local e = {}
    for k, v in pairs(m) do e[k] = v end
    for k, v in pairs(m.upper) do e[k] = v end
    return e
  end
  return m
end

-- plain mode-code modes only (not the food / proof / probe variants)
function ModeByCode(code)
  for _, m in ipairs(MODES) do
    if m.code == tostring(code) and not m.food and not m.proof and not m.probe then return m end
  end
end

-- which mode the oven is in, from its status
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

function IsProbeMode(name) local m = ModeByName(name); return m and m.probe or false end

-- the "Mode - <name>" Yes/No properties pick the modes shown for this oven
function ModeOn(m) return Prop("Mode - " .. m.name) ~= "No" end
function EnabledModes()
  local list = {}
  for _, m in ipairs(MODES) do if ModeOn(m) and not m.sabbath then list[#list + 1] = m end end
  if #list == 0 then for _, m in ipairs(MODES) do if not m.sabbath then list[#list + 1] = m end end end
  return list
end

function SabbathOn() return (S.st or {}).sabbath == "1" end

function HvacModes()
  local names = { "Off" }
  if SabbathOn() then return "Off,Sabbath Bake" end
  for _, m in ipairs(EnabledModes()) do names[#names + 1] = m.name end
  return table.concat(names, ",")
end

-- "When Done" per mode = OpSetCookTimeCompleteAction (1 hold temperature, 2 keep warm, 3 turn off)
WHEN_DONE = { ["Hold Temperature"] = "1", ["Keep Warm"] = "2", ["Turn Off"] = "3" }
function WhenDone(m) return WHEN_DONE[Prop("When Done - " .. m.name)] or "1" end

-- show only the When Done properties of the modes this oven has
function ShowWhenDone()
  local on = {}
  for _, m in ipairs(EnabledModes()) do on[m.name] = true end
  for _, m in ipairs(MODES) do
    pcall(C4.SetPropertyAttribs, C4, "When Done - " .. m.name, on[m.name] and 0 or 1)
  end
end

function ProbeEnabled()
  for _, m in ipairs(EnabledModes()) do if m.probe then return true end end
  return false
end

local function Cavity() return S.oven:match(":(%a)$") or "U" end

---------------------------------------------------------------------------
-- proxy state
---------------------------------------------------------------------------
function ActiveMode()
  return ModeByName(S.mode) or ModeByName(S.lastMode) or MODES[1]
end

function Clamp(f, m)
  m = m or ActiveMode()
  f = math.floor(f / 5 + 0.5) * 5
  if f < m.min then f = m.min end
  if f > m.max then f = m.max end
  return f
end

function SendRange()
  local m = ActiveMode()
  Notify("DYNAMIC_CAPABILITIES_CHANGED", {
    SINGLE_SETPOINT_MIN_F = m.min, SINGLE_SETPOINT_MAX_F = m.max, SINGLE_SETPOINT_RESOLUTION_F = 5,
    SINGLE_SETPOINT_MIN_C = FToC(m.min), SINGLE_SETPOINT_MAX_C = FToC(m.max), SINGLE_SETPOINT_RESOLUTION_C = 1,
    HEAT_SETPOINT_MIN_F = m.min, HEAT_SETPOINT_MAX_F = m.max, HEAT_SETPOINT_RESOLUTION_F = 5,
    HEAT_SETPOINT_MIN_C = FToC(m.min), HEAT_SETPOINT_MAX_C = FToC(m.max), HEAT_SETPOINT_RESOLUTION_C = 1,
  })
  S.rangeFor = m.name
end

function SendSetpoint()
  local sp = tostring(S.setpoint)
  Notify("SINGLE_SETPOINT_CHANGED", { SETPOINT = sp, SCALE = "FAHRENHEIT" })
  Notify("HEAT_SETPOINT_CHANGED", { SETPOINT = sp, SCALE = "FAHRENHEIT" })
  SetProp("Set Temperature", sp .. " F")
  SetVar("TARGET_TEMP_F", sp)
end

function SendCapabilities()
  Notify("SCALE_CHANGED", { SCALE = "FAHRENHEIT" })
  Notify("ALLOWED_HVAC_MODES_CHANGED", { MODES = HvacModes() })
  Notify("ALLOWED_HOLD_MODES_CHANGED", { MODES = HOLD_MODES })
  Notify("DYNAMIC_CAPABILITIES_CHANGED", { HAS_EXTRAS = "True", CAN_HOLD = "True", HOLD_MODES = HOLD_MODES })
  SendRange()
end

function SendAll()
  SendCapabilities()
  Notify("CONNECTION", { CONNECTED = S.connected and "true" or "false" })
  Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
  Notify("HVAC_STATE_CHANGED", { STATE = S.hvacState })
  SendSetpoint()
  if S.tempF then Notify("TEMPERATURE_CHANGED", { TEMPERATURE = tostring(S.tempF), SCALE = "FAHRENHEIT" }) end
  Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
  S.lastExtras = nil
  PushExtras()
  ReportLightOnline(true)
  ReportLight(true)
  PublishPage(true)
end

local function Fire(e) C4:FireEvent(e) end

-- status from the agent for our oven
function ApplyStatus(p)
  S.lastStatus = p
  local cav = Cavity()
  local function f(k) return p[cav .. "_" .. k] or "" end
  local prev = S.st
  local st = {
    online = p.ONLINE ~= "0", live = p.LIVE == "1",
    state = f("STATE"), mode = f("MODE"), temp = f("TEMP"), target = f("TARGET"),
    light = f("LIGHT"), door = f("DOOR"), elapsed = f("ELAPSED"),
    food = f("FOOD"), easy = f("EASY"), proof = f("PROOF"), probeIn = f("PROBE_IN"), probeTarget = f("PROBE_TARGET"),
    probeTemp = f("PROBE_TEMP"), probeDisplay = f("PROBE_DISPLAY"),
    cookSet = f("COOKTIME_SET"), cookLeft = f("COOKTIME_LEFT"), cookState = f("COOKTIME_STATE"),
    sabbath = p.SABBATH or "", remote = p.REMOTE or "",
  }
  S.st = st

  -- connection
  local connected = st.online and st.state ~= "" and st.state ~= "4"
  if connected ~= S.connected then
    S.connected = connected
    Notify("CONNECTION", { CONNECTED = connected and "true" or "false" })
    Fire(connected and "Oven Online" or "Oven Offline")
  end
  ReportLightOnline()
  SetVar("IS_ONLINE", connected and "1" or "0")

  -- mode and state
  local cooking = st.state == "1" or st.state == "2"
  local m = DetectMode(st)
  local mode = "Off"
  if cooking then
    mode = m and m.name or (ModeByName(S.mode) and S.mode or "Bake")
    S.lastMode = mode
  end
  -- for 20 s after a command, older cloud updates do not undo it in the UI
  local expecting = S.expect and os.time() < S.expect.untilT and mode ~= S.expect.mode
  if expecting then mode = S.expect.mode end
  if mode ~= S.mode then
    S.mode = mode
    Notify("HVAC_MODE_CHANGED", { MODE = mode })
  end
  if S.rangeFor ~= ActiveMode().name then SendRange() end
  local hvacState = (st.state == "1") and "Preheating" or (st.state == "2" and mode or "Off")
  if expecting then hvacState = (mode == "Off") and "Off" or S.hvacState end
  if hvacState ~= S.hvacState then
    S.hvacState = hvacState
    Notify("HVAC_STATE_CHANGED", { STATE = hvacState })
  end

  -- setpoint: follow the oven unless the user is mid-change
  local target = C10ToF(st.target)
  local settling = S.expect and os.time() < S.expect.untilT
  if target and cooking and not S.setpointTimer and not settling and target ~= S.setpoint then
    S.setpoint = target
    C4:PersistSetValue("Setpoint", tostring(target))
    SendSetpoint()
  end

  -- current temperature. While the oven is off its display reading is left over from the last
  -- cycle, not a live cavity temperature, so show 0 unless the dealer chose otherwise.
  local reading = C10ToF(st.temp)
  local temp = reading
  if connected and not cooking and Prop("Temperature When Off") ~= "Show Oven Reading" then temp = 0 end
  if temp and temp ~= S.tempF then
    S.tempF = temp
    Notify("TEMPERATURE_CHANGED", { TEMPERATURE = tostring(temp), SCALE = "FAHRENHEIT" })
  end

  ApplyProbe(st, prev, cooking, mode)
  ApplyCookTime(st, cooking)
  SetVar("SABBATH", st.sabbath == "1" and "1" or "0")
  -- Sabbath mode on or off changes which modes the oven accepts
  if st.sabbath ~= (prev.sabbath or "") and (st.sabbath == "1" or prev.sabbath == "1") then
    Notify("ALLOWED_HVAC_MODES_CHANGED", { MODES = HvacModes() })
    if st.sabbath == "1" then Fire("Sabbath Mode On") else Fire("Sabbath Mode Off") end
  end
  SetProp("Sabbath Mode", st.sabbath == "1" and "On" or (st.sabbath == "0" and "Off" or "-"))
  PushExtras()

  -- events
  if prev.state == "1" and st.state == "2" then Fire("Preheat Complete") end
  if prev.state ~= nil and prev.state ~= "1" and prev.state ~= "2" and cooking then Fire("Cooking Started") end
  if (prev.state == "1" or prev.state == "2") and st.state == "0" then Fire("Oven Turned Off") end
  if prev.door ~= nil and prev.door ~= st.door and st.door ~= "" then Fire(st.door == "1" and "Door Opened" or "Door Closed") end
  if prev.light ~= nil and prev.light ~= st.light and st.light ~= "" then Fire(st.light == "1" and "Light On" or "Light Off") end

  -- variables and read-only properties
  SetVar("COOK_MODE", mode)
  SetVar("OVEN_STATE", STATE_TEXT[st.state] or "Unknown")
  SetVar("IS_COOKING", cooking and "1" or "0")
  SetVar("IS_PREHEATING", st.state == "1" and "1" or "0")
  SetVar("CURRENT_TEMP_F", temp or 0)
  SetVar("LIGHT_ON", st.light == "1" and "1" or "0")
  SetVar("DOOR_OPEN", st.door == "1" and "1" or "0")
  SetProp("Cook Mode", mode)
  SetProp("Oven State", connected and (STATE_TEXT[st.state] or ("Unknown (" .. st.state .. ")")) or "Offline")
  SetProp("Oven Temperature", (reading and (reading .. " F") or "-") .. ((connected and not cooking) and " (oven off)" or ""))
  SetProp("Oven Light", st.light == "1" and "On" or (st.light == "0" and "Off" or "-"))
  SetProp("Door", st.door == "1" and "Open" or (st.door == "0" and "Closed" or "-"))
  SetProp("Live Updates", st.live and "Connected" or "Polling (live updates down)")
  SetProp("Status", connected and "Connected" or (st.online and "Cavity not reported" or "Oven offline"))
  if cooking and not m then
    SetProp("Status", "Connected (unrecognised cook mode " .. st.mode .. ", food " .. st.food .. ", proof " .. st.proof .. ")")
  end
  UpdateLeds()
  PublishPage()
end

---------------------------------------------------------------------------
-- commands to the agent
---------------------------------------------------------------------------
function Send(action, params)
  if not S.agent then SetError("Whirlpool Cloud Agent not found"); Fire("Command Failed"); return end
  if S.oven == "" then SetError("Choose an oven in the Oven property"); Fire("Command Failed"); return end
  local p = { DEVICE = tostring(C4:GetDeviceID()), OVEN = S.oven, ACTION = action }
  for k, v in pairs(params or {}) do p[k] = v end
  Dbg("Command", action)
  C4:SendToDevice(S.agent, "WH_COMMAND", p, true)
end

function StartCook(modeName, f)
  local m = ModeByName(modeName) or ModeByName(S.lastMode) or MODES[1]
  f = Clamp(tonumber(f) or S.setpoint, m)
  S.mode, S.lastMode, S.setpoint = m.name, m.name, f
  C4:PersistSetValue("Setpoint", tostring(f))
  SendRange()
  Notify("HVAC_MODE_CHANGED", { MODE = m.name })
  SendSetpoint()
  S.expect = { mode = m.name, untilT = os.time() + 20 }
  SendStart(m, f)
end

-- start (or restart) the cook with everything the oven needs, as captured from the oven's own panel/app
function SendStart(m, f)
  local sp = Spec(m)
  local st = S.st or {}
  local function set(v) return v and v ~= "" and v ~= "0" end
  local attrs = { "CycleSetCommonMode=" .. sp.code, "CycleSetTargetTemp=" .. FToC10(f) }
  -- the extra settings are sent when the mode uses them, or to clear them when the oven has them set
  if sp.food or set(st.food) then attrs[#attrs + 1] = "CycleSetConvectBakeFood=" .. (sp.food or "0") end
  if sp.easy or set(st.easy) then attrs[#attrs + 1] = "CycleSetEasyConvectFood=" .. (sp.easy or "0") end
  if sp.proof or set(st.proof) then attrs[#attrs + 1] = "CycleSetBreadProof=" .. (sp.proof or "0") end
  if sp.probe or C10ToF(st.probeTarget) then
    attrs[#attrs + 1] = "CycleSetMeatProbeTargetTemp=" .. (sp.probe and FToC10(S.probeTarget) or 0)
  end
  -- cook time goes with the start (the oven counts it down after preheat)
  attrs[#attrs + 1] = "OpSetCookTimeCompleteAction=" .. WhenDone(m)
  if (S.cookTime or 0) > 0 then
    attrs[#attrs + 1] = "TimeSetCookTimeSet=" .. S.cookTime
  elseif set(st.cookSet) or (tonumber(st.cookLeft) or 0) > 0 then
    attrs[#attrs + 1] = "TimeSetCookTimeSet=0"
  end
  Send("SET", { ATTRS = table.concat(attrs, ";"), START = "1", WHAT = "Start " .. m.name })
  PublishPage()
end

function OvenOff()
  if S.mode ~= "Off" then
    S.mode = "Off"
    Notify("HVAC_MODE_CHANGED", { MODE = "Off" })
  end
  S.expect = { mode = "Off", untilT = os.time() + 20 }
  Send("STOP")
  PublishPage()
end

function SetMode(mode)
  if mode == "Off" then OvenOff(); return end
  if mode == "Heat" or mode == "Cook" then mode = S.lastMode end
  if not ModeByName(mode) then
    Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
    return
  end
  StartCook(mode, S.setpoint)
end

-- setpoint changes: shown at once, sent after the arrows stop
function SetSetpoint(f)
  f = Clamp(f)
  S.setpoint = f
  C4:PersistSetValue("Setpoint", tostring(f))
  SendSetpoint()
  if S.setpointTimer then S.setpointTimer:Cancel() end
  S.setpointTimer = C4:SetTimer(SETPOINT_DELAY, function()
    S.setpointTimer = nil
    if S.mode ~= "Off" then StartCook(S.mode, S.setpoint) end
  end)
end

function Light(on)
  if on == nil then on = S.st.light ~= "1" end
  S.st.light = on and "1" or "0"
  SetProp("Oven Light", on and "On" or "Off")
  SetVar("LIGHT_ON", on and "1" or "0")
  UpdateLeds()
  Send("LIGHT", { VALUE = on and "1" or "0" })
  PublishPage()
end

---------------------------------------------------------------------------
-- meat probe
---------------------------------------------------------------------------
function ApplyProbe(st, prev, cooking, mode)
  local plugged = st.probeIn == "1"
  local temp = plugged and (C10ToF(st.probeDisplay) or C10ToF(st.probeTemp)) or nil
  local target = C10ToF(st.probeTarget)
  if target and cooking and not (S.expect and os.time() < S.expect.untilT) then
    target = math.floor(target / 5 + 0.5) * 5
    if target ~= S.probeTarget then
      S.probeTarget = target
      C4:PersistSetValue("ProbeTarget", tostring(target))
    end
  end
  S.probeTempF = temp
  SetVar("PROBE_PLUGGED", plugged and "1" or "0")
  SetVar("PROBE_TEMP_F", temp or 0)
  SetVar("PROBE_TARGET_F", S.probeTarget)
  SetProp("Probe", plugged and ((temp and (temp .. " F") or "Plugged in") .. ", target " .. S.probeTarget .. " F") or "Not plugged in")
  if prev.probeIn ~= nil and prev.probeIn ~= st.probeIn and st.probeIn ~= "" then
    Fire(plugged and "Probe Plugged In" or "Probe Removed")
  end
  -- target reached while probe cooking (once per cook)
  if IsProbeMode(mode) and temp and temp >= S.probeTarget then
    if not S.probeFired then S.probeFired = true; Fire("Probe Target Reached") end
  elseif not IsProbeMode(mode) then
    S.probeFired = nil
  end
end

function SetProbeTarget(f)
  f = tonumber(f)
  if not f then return end
  f = math.floor(f / 5 + 0.5) * 5
  if f < PROBE_MIN then f = PROBE_MIN end
  if f > PROBE_MAX then f = PROBE_MAX end
  S.probeTarget = f
  C4:PersistSetValue("ProbeTarget", tostring(f))
  SetVar("PROBE_TARGET_F", f)
  PushExtras()
  if IsProbeMode(S.mode) then StartCook(S.mode, S.setpoint) end
end

---------------------------------------------------------------------------
-- hold = cook time (attribute names seen on the oven; values sent are not yet confirmed)
---------------------------------------------------------------------------
local function HoldName(secs)
  for _, h in ipairs(HOLDS) do if h[2] == secs then return h[1] end end
  return "Hold Until"
end

function SetHoldMode(mode)
  if mode ~= S.holdMode then
    S.holdMode = mode
    Notify("HOLD_MODE_CHANGED", { MODE = mode })
  end
end

function ApplyCookTime(st, cooking)
  local set = tonumber(st.cookSet) or 0
  local left = tonumber(st.cookLeft) or 0
  local running = st.cookState == "1" or left > 0
  local active = cooking and (set > 0 or running)
  if not (S.holdExpect and os.time() < S.holdExpect) then
    S.cookTime = active and (set > 0 and set or S.cookTime) or 0
  end
  SetVar("COOK_TIME_LEFT_MIN", active and math.ceil((running and left or set) / 60) or 0)
  local function hm(n) return string.format("%d:%02d", math.floor(n / 3600), math.floor(n % 3600 / 60)) end
  if not active then SetProp("Cook Time", "Not set")
  elseif running and left > 0 then SetProp("Cook Time", hm(left) .. " left" .. (set > 0 and (" of " .. hm(set)) or ""))
  else SetProp("Cook Time", hm(set) .. " (starts after preheat)") end
  if S.holdExpect and os.time() < S.holdExpect then return end
  if active then
    local want = HoldName(set > 0 and set or (S.cookTime or 0))
    if S.holdMode == "Off" or (set > 0 and S.holdMode ~= want and S.holdMode ~= "Hold Until") then SetHoldMode(want) end
  else
    SetHoldMode("Off")
  end
end

-- "Hold Until" end time: the proxy's parameter isn't documented, so accept the common shapes
function ParseUntil(t)
  local raw = {}
  for k, v in pairs(t or {}) do raw[#raw + 1] = tostring(k) .. "=" .. tostring(v) end
  table.sort(raw)
  SetProp("Last Hold Params", table.concat(raw, ", "))
  for k, v in pairs(t or {}) do
    if k ~= "MODE" then
      local sv = tostring(v)
      local n = tonumber(sv)
      if n and n > 1e12 then return math.floor(n / 1000) end
      if n and n > 1e9 then return math.floor(n) end
      local Y, M, D, h, mi = sv:match("(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d?):(%d%d)")
      if Y then return os.time({ year = Y, month = M, day = D, hour = h, min = mi, sec = 0 }) end
      local h2, m2, ap = sv:match("^(%d%d?):(%d%d)%s*([AaPp]?)")
      if h2 then
        h2 = tonumber(h2)
        if ap ~= "" then
          ap = ap:upper()
          if ap == "A" and h2 == 12 then h2 = 0 elseif ap == "P" and h2 < 12 then h2 = h2 + 12 end
        end
        local d = os.date("*t")
        local tt = os.time({ year = d.year, month = d.month, day = d.day, hour = h2, min = tonumber(m2), sec = 0 })
        if tt <= os.time() then tt = tt + 86400 end
        return tt
      end
    end
  end
  return nil
end

-- the oven takes the cook time as part of the start command, so a change restarts the cook with it
function SetCookTime(secs)
  secs = math.floor(tonumber(secs) or 0)
  if secs > 0 and S.mode == "Off" then
    SetError("Start cooking before setting a cook time")
    Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
    return
  end
  if secs > 0 then
    if secs < 60 then secs = 60 end
    if secs > MAX_COOK_TIME then secs = MAX_COOK_TIME end
    secs = math.floor(secs / 60) * 60
  else
    secs = 0
  end
  S.cookTime = secs
  S.holdExpect = os.time() + 20
  SetHoldMode(secs > 0 and HoldName(secs) or "Off")
  local m = ModeByName(S.mode)
  if m then SendStart(m, S.setpoint) end
end

function SetHold(mode, params)
  mode = tostring(mode or "Off")
  if mode == "Off" then SetCookTime(0); return end
  local secs
  for _, h in ipairs(HOLDS) do if h[1] == mode then secs = h[2] end end
  if mode == "Hold Until" then
    local untilT = ParseUntil(params)
    if untilT then secs = untilT - os.time() end
  end
  if not secs or secs < 60 then
    SetError("Cook time not understood (" .. mode .. ")")
    Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
    return
  end
  SetCookTime(secs)
end

---------------------------------------------------------------------------
-- sabbath mode (whole oven)
---------------------------------------------------------------------------
function SabbathControl() return Prop("Sabbath Control") == "Allow On/Off" end

function Sabbath(on)
  if not SabbathControl() then
    SetError("Sabbath mode is status only - set Sabbath Control to Allow On/Off to switch it from Control4")
    Send("REFRESH")
    return
  end
  if on == nil then on = (S.st or {}).sabbath ~= "1" end
  Send("SYS", { ATTRS = "Sys_OperationSetSabbathModeEnabled=" .. (on and "1" or "0"), WHAT = "Sabbath mode" })
end

---------------------------------------------------------------------------
-- thermostat Extras: probe target and sabbath mode 
---------------------------------------------------------------------------
local function Esc(v) return (tostring(v):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")) end

function PushExtras()
  local parts = { '<extras_setup><extra>' }
  if ProbeEnabled() then
    local items = {}
    for f = PROBE_MIN, PROBE_MAX, 5 do items[#items + 1] = '<item text="' .. f .. ' F" value="' .. f .. '"/>' end
    local label = "Probe Target" .. (S.probeTempF and (" (probe " .. S.probeTempF .. " F)") or "")
    parts[#parts + 1] = '<section label="Probe"><object type="list" id="probeTarget" label="' .. Esc(label)
      .. '" command="WH_EXTRA_PROBE" value="' .. S.probeTarget .. '"><list maxselections="1" minselections="1">'
      .. table.concat(items) .. '</list></object></section>'
  end
  -- door and Sabbath status are properties; Extras only carries the Sabbath switch when it is allowed
  if SabbathControl() then
    local on = (S.st or {}).sabbath == "1"
    parts[#parts + 1] = '<section label="Oven"><object type="button" id="sabbath" label="Sabbath Mode: '
      .. (on and "On" or "Off") .. '" command="WH_EXTRA_SABBATH"><buttontext>' .. (on and "Turn Off" or "Turn On")
      .. '</buttontext></object></section>'
  end
  parts[#parts + 1] = '</extra></extras_setup>'
  local xml = table.concat(parts)
  if xml ~= S.lastExtras then
    S.lastExtras = xml
    Notify("EXTRAS_SETUP_CHANGED", { XML = xml })
  end
end

---------------------------------------------------------------------------
-- keypad / switch buttons for the oven light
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

function UpdateLeds()
  local on = S.st.light == "1"
  Led(BTN_TOGGLE, on)
  Led(BTN_ON, on)
  Led(BTN_OFF, not on)
  ReportLight()
end

-- light proxy: on/off reported as level 100/0
function ReportLight(force)
  local level = (S.st.light == "1") and "100" or "0"
  if level == S.lightLevel and not force then return end
  S.lightLevel = level
  C4:SendToProxy(LIGHT_PROXY, "LIGHT_LEVEL", level, "NOTIFY")
  C4:SendToProxy(LIGHT_PROXY, "LIGHT_BRIGHTNESS_CHANGED", { LIGHT_BRIGHTNESS_CURRENT = level }, "NOTIFY")
end

function ReportLightOnline(force)
  local online = S.connected and "true" or "false"
  if online == S.lightOnline and not force then return end
  S.lightOnline = online
  C4:SendToProxy(LIGHT_PROXY, "ONLINE_CHANGED", { STATE = online }, "NOTIFY")
end

local lastLightButton = {}
local LIGHT_CMDS = {
  ON = function() Light(true) end,
  OFF = function() Light(false) end,
  TOGGLE = function() Light(nil) end,
  SET_LEVEL = function(p) Light((tonumber(p.LEVEL) or 0) > 0) end,
  RAMP_TO_LEVEL = function(p) Light((tonumber(p.LEVEL) or 0) > 0) end,
  SET_BRIGHTNESS_TARGET = function(p) Light((tonumber(p.LIGHT_BRIGHTNESS_TARGET or p.LEVEL) or 0) > 0) end,
  GET_LIGHT_LEVEL = function() ReportLight(true) end,
  -- BUTTON_ID 0 = top/on, 1 = bottom/off, 2 = toggle; ACTION 1 = press, 2 = click release, 0 = hold release
  BUTTON_ACTION = function(p)
    local id, action = tostring(p.BUTTON_ID or ""), tostring(p.ACTION or "")
    C4:SendToProxy(LIGHT_PROXY, "BUTTON_ACTION", p, "NOTIFY")
    local now = os.time()
    if action == "1" then
      lastLightButton[id] = now
    elseif lastLightButton[id] and now - lastLightButton[id] < 3 then
      lastLightButton[id] = nil
      return
    else
      lastLightButton[id] = nil
    end
    if id == "0" then Light(true) elseif id == "1" then Light(false) elseif id == "2" then Light(nil) end
  end,
}

local function IsLightButton(id) return id == BTN_TOGGLE or id == BTN_ON or id == BTN_OFF end

function ButtonAction(id)
  if id == BTN_TOGGLE then Light(nil)
  elseif id == BTN_ON then Light(true)
  elseif id == BTN_OFF then Light(false) end
end

---------------------------------------------------------------------------
-- agent link
---------------------------------------------------------------------------
function FindAgent()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, AGENT_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then return id end
    end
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
  C4:SendToDevice(S.agent, "WH_HELLO", { DEVICE = tostring(C4:GetDeviceID()), OVEN = S.oven }, true)
end

function ReceiveList(p)
  if tonumber(p.BRIDGE) then S.agent = tonumber(p.BRIDGE) end
  if p.LOADED == "0" then
    -- agent still signing in after a restart: keep the last known state
    if not S.connected then SetProp("Status", "Waiting for the Whirlpool Cloud Agent to sign in...") end
    return
  end
  S.signedIn = p.SIGNED_IN == "1"
  local items, current = {}, nil
  S.items = {}
  for line in tostring(p.ITEMS or ""):gmatch("[^|]+") do
    local key = line:match("%[([^%]]+)%]$")
    local name = line:gsub("%s*%[[^%]]+%]$", "")
    if key then
      items[#items + 1] = name
      S.items[name] = key
      local said = S.oven:match("^(.-):")
      if said and key:match("^(.-):") == said and key ~= S.oven then S.double = true end
      if key == S.oven then current = name end
    end
  end
  if #items == 0 then
    C4:UpdatePropertyList("Oven", "(none found)", "(none found)")
    SetProp("Status", S.signedIn and "No ovens on the account" or "Sign in on the Whirlpool Cloud Agent")
    return
  end
  -- one oven and nothing chosen yet: pick it
  if not current and S.oven == "" and #items == 1 then
    current = items[1]
    S.oven = S.items[current]
    C4:PersistSetValue("Oven", S.oven)
    Hello()
  end
  -- the agent was reloaded and doesn't know this driver yet: say hello so it sends the status
  if current and p.LINKED == "0" then Hello() end
  if not current then items[#items + 1] = "(choose an oven)"; current = "(choose an oven)" end
  C4:UpdatePropertyList("Oven", table.concat(items, ","), current)
  if S.oven == "" then SetProp("Status", "Choose an oven in the Oven property") end
  PublishPage()
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
local PROXY_CMDS = {
  SET_MODE_HVAC = function(p) SetMode(p.MODE) end,
  SET_SETPOINT_SINGLE = function(p) local f = tonumber(p.FAHRENHEIT) or (tonumber(p.CELSIUS) and tonumber(p.CELSIUS) * 9 / 5 + 32); if f then SetSetpoint(f) end end,
  SET_SCALE = function() Notify("SCALE_CHANGED", { SCALE = "FAHRENHEIT" }) end,
  GET_STATE = function() SendAll(); Send("REFRESH") end,
  INC_SETPOINT_HEAT = function() SetSetpoint(S.setpoint + 5) end,
  DEC_SETPOINT_HEAT = function() SetSetpoint(S.setpoint - 5) end,
}
PROXY_CMDS.SET_SETPOINT_HEAT = PROXY_CMDS.SET_SETPOINT_SINGLE
PROXY_CMDS.SET_SETPOINT_COOL = function() SendSetpoint() end
PROXY_CMDS.SET_MODE_FAN = function() end
PROXY_CMDS.SET_MODE_HOLD = function(p) SetHold(p.MODE, p) end
PROXY_CMDS.WH_EXTRA_SABBATH = function() if SabbathControl() then Sabbath(nil) else Send("REFRESH") end end
PROXY_CMDS.WH_EXTRA_REFRESH = function() Send("REFRESH") end
PROXY_CMDS.WH_EXTRA_PROBE = function(p)
  for _, k in ipairs({ "VALUE", "value", "SELECTION", "ITEM", "ID" }) do
    if tonumber(p[k]) then SetProbeTarget(p[k]); return end
  end
  for _, v in pairs(p) do if tonumber(v) and tonumber(v) >= PROBE_MIN then SetProbeTarget(v); return end end
  SetError("Probe target not understood - see Last Commands Received")
end

local lastPress = {}
---------------------------------------------------------------------------
-- Oven page (second tile, proxy 5003): a full-screen web page in Navigator.
-- The page reads the PANEL_STATE variable (and DataToUI) and sends
-- C4.sendCommand("PANEL", '{"action":..}'). It only offers what this cavity
-- has: the modes set to Yes, probe target in the Probe modes, cook time,
-- the light, and the Sabbath switch only when Sabbath Control allows it.
---------------------------------------------------------------------------
local function JsonStr(s)
  s = tostring(s == nil and "" or s)
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
    return string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end
local function JsonBool(b) return b and "true" or "false" end
local function JsonNum(n) return n and tostring(n) or "null" end

function PanelModes()
  local list = {}
  if SabbathOn() then
    local m = ModeByName("Sabbath Bake")
    return { m }
  end
  for _, m in ipairs(EnabledModes()) do list[#list + 1] = m end
  return list
end

DONE_NAME = { ["1"] = "Hold Temperature", ["2"] = "Keep Warm", ["3"] = "Turn Off" }

-- When Done for one mode, from the page (kept in that mode's property)
function SetWhenDone(m, v)
  if not WHEN_DONE[v] then return false end
  local n = "When Done - " .. m.name
  if Properties then Properties[n] = v end
  C4:UpdateProperty(n, v)
  return true
end

-- the name people see: the thermostat tile's name in Composer, else the cloud oven name
function TileName()
  local name
  pcall(function()
    local t = C4:GetBoundConsumerDevices(0, PROXY)
    if type(t) == "table" then for k in pairs(t) do name = C4:GetDeviceDisplayName(tonumber(k)) break end end
  end)
  if type(name) ~= "string" or name == "" then name = Prop("Oven") end
  if name == "" or name:sub(1, 1) == "(" then name = "Oven" end
  return name
end

function PanelJson()
  local st = S.st or {}
  local cooking = st.state == "1" or st.state == "2"
  local modes = {}
  for _, m in ipairs(PanelModes()) do
    modes[#modes + 1] = "{" .. table.concat({ '"name":' .. JsonStr(m.name), '"min":' .. m.min, '"max":' .. m.max,
      '"probe":' .. JsonBool(m.probe), '"done":' .. JsonStr(DONE_NAME[WhenDone(m)]) }, ",") .. "}"
  end
  local reading = C10ToF(st.temp)
  local set, left = tonumber(st.cookSet) or 0, tonumber(st.cookLeft) or 0
  local err = S.lastError and (os.time() - S.lastError.at < 60) and S.lastError.text or ""
  local name = TileName()
  local text
  if S.oven == "" then text = "No oven chosen"
  elseif not st.online and st.state == nil then text = "Connecting"
  elseif not S.connected then text = st.online == false and "Oven offline" or "Not connected"
  else text = STATE_TEXT[st.state] or "Unknown" end
  return table.concat({
    '"name":' .. JsonStr(name),
    '"connected":' .. JsonBool(S.connected == true),
    '"text":' .. JsonStr(text),
    '"cooking":' .. JsonBool(cooking),
    '"preheating":' .. JsonBool(st.state == "1"),
    '"mode":' .. JsonStr(cooking and S.mode or ""),
    '"lastMode":' .. JsonStr(S.lastMode),
    '"setpoint":' .. JsonNum(S.setpoint),
    '"temp":' .. JsonNum(cooking and reading or nil),
    '"modes":[' .. table.concat(modes, ",") .. "]",
    '"probeMin":' .. PROBE_MIN, '"probeMax":' .. PROBE_MAX,
    '"probeTarget":' .. JsonNum(S.probeTarget),
    '"probeIn":' .. JsonBool(st.probeIn == "1"),
    '"probeTemp":' .. JsonNum(S.probeTempF),
    '"cookSet":' .. ((cooking and set > 0) and set or 0),
    '"cookLeft":' .. ((cooking and left > 0) and left or 0),
    '"cookRunning":' .. JsonBool(cooking and (st.cookState == "1" or left > 0)),
    '"maxCook":' .. MAX_COOK_TIME,
    '"light":' .. (st.light == "1" and "true" or (st.light == "0" and "false" or "null")),
    '"door":' .. (st.door == "1" and "true" or (st.door == "0" and "false" or "null")),
    '"sabbath":' .. JsonBool(st.sabbath == "1"),
    '"remote":' .. (st.remote == "1" and "true" or (st.remote == "0" and "false" or "null")),
    '"cavity":' .. JsonStr(Cavity()), '"double":' .. JsonBool(S.double == true),
    '"sabbathControl":' .. JsonBool(SabbathControl()),
    '"error":' .. JsonStr(err),
  }, ",")
end

-- publish to the page when something it shows has changed (or when asked)
function PublishPage(force)
  local own = PanelJson()
  if own ~= S.peerSent then S.peerSent = own; SendPeers(own) end
  local body = '"id":' .. C4:GetDeviceID() .. "," .. own .. ',"others":[' .. PeerList() .. "]"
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
    Dbg("Page:", text)
    return
  end
  if action == "GET_STATE" or action == "" then PublishPage(true); return end
  local target = tonumber(PGet(tParams, "TARGET"))
  if target and target ~= C4:GetDeviceID() then
    -- for the other cavity: only to a known peer, never run here
    if S.peers[target] and IsPeerOven(S.peers[target].oven) then
      local t = {}
      for k, v in pairs(tParams) do
        if type(v) ~= "table" and tostring(k):lower() ~= "target" then t[#t + 1] = JsonStr(tostring(k):lower()) .. ":" .. JsonStr(tostring(v)) end
      end
      C4:SendToDevice(target, "WH_PEER_CMD", { DEVICE = tostring(C4:GetDeviceID()), JSON = "{" .. table.concat(t, ",") .. "}" }, true)
      LogCommand("Page " .. action .. " for device " .. target, {})
    else
      SetError("The other oven is not available")
      PublishPage()
    end
    return
  end
  LogCommand("Page " .. action, tParams)
  PanelCommand(action, tParams)
  PublishPage()
end

-- START {mode, temp, probe, cookTime (s)}, STOP, LIGHT {on}, SABBATH {on}, REFRESH
function PanelCommand(action, p)
  if action == "START" then
    local m = ModeByName(PGet(p, "MODE"))
    local allowed = false
    for _, x in ipairs(PanelModes()) do if m and x.name == m.name then allowed = true end end
    if not allowed then SetError("Mode not offered on this oven: " .. tostring(PGet(p, "MODE"))); return end
    local probe = tonumber(PGet(p, "PROBE"))
    if m.probe and probe then
      probe = math.floor(probe / 5 + 0.5) * 5
      if probe < PROBE_MIN then probe = PROBE_MIN elseif probe > PROBE_MAX then probe = PROBE_MAX end
      S.probeTarget = probe
      C4:PersistSetValue("ProbeTarget", tostring(probe))
      SetVar("PROBE_TARGET_F", probe)
    end
    local secs = math.floor(tonumber(PGet(p, "COOKTIME")) or 0)
    if secs > 0 then
      if secs < 60 then secs = 60 elseif secs > MAX_COOK_TIME then secs = MAX_COOK_TIME end
      secs = math.floor(secs / 60) * 60
    else
      secs = 0
    end
    local wd = PGet(p, "WHENDONE")
    if wd then SetWhenDone(m, tostring(wd)) end
    S.cookTime = secs
    S.holdExpect = os.time() + 20
    SetHoldMode(secs > 0 and HoldName(secs) or "Off")
    StartCook(m.name, tonumber(PGet(p, "TEMP")) or S.setpoint)
    PushExtras()
  elseif action == "STOP" then
    S.cookTime = 0
    OvenOff()
  elseif action == "LIGHT" then
    local on = PGet(p, "ON")
    Light(on == true or on == "true" or on == "1")
  elseif action == "SABBATH" then
    local on = PGet(p, "ON")
    Sabbath(on == true or on == "true" or on == "1")
  elseif action == "WHEN_DONE" then
    local m = ModeByName(PGet(p, "MODE"))
    if not (m and SetWhenDone(m, tostring(PGet(p, "VALUE") or ""))) then SetError("When Done not understood") end
  elseif action == "REFRESH" then
    Send("REFRESH")
  else
    SetError("Unknown page command " .. action)
  end
end


---------------------------------------------------------------------------
-- Other cavity of the same oven: the page can switch to it. Each oven
-- driver keeps its own state and settings; the page's driver shows the
-- other driver's state and passes commands to it.
---------------------------------------------------------------------------
S.peers = {}

function OvenDrivers()
  local ids, me = {}, C4:GetDeviceID()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, OVEN_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do local id = tonumber(k); if id and id ~= me then ids[#ids + 1] = id end end
  end
  return ids
end

function SendPeers(own, only)
  local p = { DEVICE = tostring(C4:GetDeviceID()), OVEN = S.oven, JSON = own or PanelJson() }
  for _, dev in ipairs(only and { only } or OvenDrivers()) do C4:SendToDevice(dev, "WH_PEER_STATE", p, true) end
end

function PeerHello()
  for _, dev in ipairs(OvenDrivers()) do C4:SendToDevice(dev, "WH_PEER_HELLO", { DEVICE = tostring(C4:GetDeviceID()) }, true) end
end

-- a peer counts when it is the other cavity of this oven
function IsPeerOven(key)
  local said, cav = tostring(key or ""):match("^(.-):(%a)$")
  return said and said ~= "" and said == S.oven:match("^(.-):") and cav ~= Cavity()
end

function ReceivePeer(p)
  local dev = tonumber(p.DEVICE)
  if not dev then return end
  if IsPeerOven(p.OVEN) and type(p.JSON) == "string" and p.JSON:sub(1, 1) == '"' then
    S.peers[dev] = { oven = p.OVEN, json = p.JSON, at = os.time() }
  else
    S.peers[dev] = nil
  end
  PublishPage()
end

function PeerList()
  local out = {}
  for dev, peer in pairs(S.peers) do
    if IsPeerOven(peer.oven) then out[#out + 1] = '{"id":' .. dev .. "," .. peer.json .. "}" end
  end
  return table.concat(out, ",")
end

---------------------------------------------------------------------------
-- Oven page tile: show it under Comfort in the driver's room once per device.
-- A later choice in Composer (for example hiding it) is left alone.
---------------------------------------------------------------------------
ShowPanel = { status = "Not run" }

function ShowPanel.proxyId()
  local id
  pcall(function()
    local t = C4:GetBoundConsumerDevices(0, PANEL_PROXY)
    if type(t) == "table" then for k in pairs(t) do id = tonumber(k) break end end
  end)
  return id
end

function ShowPanel.run()
  local panel = ShowPanel.proxyId()
  local room
  pcall(function() room = tonumber(C4:RoomGetId()) end)
  if not panel then ShowPanel.status = "Page tile not found"; return false end
  if not room or room == 0 then ShowPanel.status = "Room not found"; return false end
  pcall(function()
    C4:SendToDevice(room, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "OrderedComfortList", DEVICE_ID = panel, IS_HIDDEN = false })
  end)
  ShowPanel.status = "Sent to room " .. room .. " for tile " .. panel
  if HubReporter then pcall(HubReporter.Log, "info", "Oven page tile " .. ShowPanel.status) end
  return true
end

function ShowPanel.firstInit()
  if C4:PersistGetValue("ComfortShown") == "1" then
    ShowPanel.status = "Shown once already (left as set in Composer)"
    return
  end
  if ShowPanel.run() then C4:PersistSetValue("ComfortShown", "1") end
end

function UIRequest(strCommand, tParams)
  ExecuteCommand(strCommand, tParams or {})
  return ""
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
  tParams = tParams or {}
  if idBinding == PANEL_PROXY then Dbg("Page tile", strCommand); return end
  LogCommand(idBinding .. ":" .. strCommand, tParams)
  if idBinding == PROXY then
    local fn = PROXY_CMDS[strCommand]
    if fn then
      local ok, err = pcall(fn, tParams)
      if not ok then SetError(strCommand .. ": " .. tostring(err)) end
    end
    return
  end
  if idBinding == LIGHT_PROXY then
    local fn = LIGHT_CMDS[strCommand]
    if fn then
      local ok, err = pcall(fn, tParams)
      if not ok then SetError(strCommand .. ": " .. tostring(err)) end
    end
    return
  end
  if IsLightButton(idBinding) then
    if strCommand == "DO_PUSH" then
      local now = os.time()
      if lastPress[idBinding] and now - lastPress[idBinding] < 1 then return end
      lastPress[idBinding] = now
      ButtonAction(idBinding)
    elseif strCommand == "REQUEST_BUTTON_COLORS" then
      SendColors(idBinding); UpdateLeds()
    end
  end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  if bIsBound and IsLightButton(idBinding) then
    C4:SetTimer(500, function() SendColors(idBinding); UpdateLeds() end)
  elseif (idBinding == PROXY or idBinding == LIGHT_PROXY) and bIsBound then
    SendAll()
  end
end

local USER_CMDS = {
  ["Start Cook"] = function(p) StartCook(p["Cook Mode"], p["Temperature F"]) end,
  ["Set Temperature"] = function(p) local f = tonumber(p["Temperature F"]); if f then SetSetpoint(f) end end,
  ["Oven Off"] = function() OvenOff() end,
  ["Light On"] = function() Light(true) end,
  ["Light Off"] = function() Light(false) end,
  ["Toggle Light"] = function() Light(nil) end,
  ["Refresh Status"] = function() Send("REFRESH") end,
  ["Set Probe Target"] = function(p) SetProbeTarget(p["Temperature F"]) end,
  ["Set Cook Time"] = function(p) SetCookTime((tonumber(p["Hours"]) or 0) * 3600 + (tonumber(p["Minutes"]) or 0) * 60) end,
  ["Cancel Cook Time"] = function() SetCookTime(0) end,
  ["Sabbath Mode On"] = function() Sabbath(true) end,
  ["Sabbath Mode Off"] = function() Sabbath(false) end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "WH_STATUS" then
    if (S.oven:match("^(.-):") or "") == tParams.SAID then ApplyStatus(tParams) end
    return
  elseif strCommand == "WH_OVEN_LIST" then
    ReceiveList(tParams); return
  elseif strCommand == "WH_ERROR" then
    SetError(tParams.MESSAGE); Fire("Command Failed"); return
  elseif strCommand == "WH_PEER_STATE" then
    ReceivePeer(tParams); return
  elseif strCommand == "WH_PEER_HELLO" then
    local dev = tonumber(tParams.DEVICE)
    if dev then SendPeers(nil, dev) end
    return
  elseif strCommand == "WH_PEER_CMD" then
    local ok, t = pcall(C4.JsonDecode, C4, tostring(tParams.JSON or ""))
    if ok and type(t) == "table" then t.target = nil; t.TARGET = nil; PageCommand(t) end
    return
  elseif strCommand == "PANEL" or strCommand == "GET_STATE" then
    if strCommand == "GET_STATE" then tParams.ACTION = "GET_STATE" end
    PageCommand(tParams); return
  end
  LogCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "Refresh" then S.agent = nil; Hello(); Send("REFRESH")
    elseif a == "LightToggle" then Light(nil)
    elseif a == "Off" then OvenOff() end
    return
  end
  local fn = USER_CMDS[strCommand]
  if fn then fn(tParams) end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Oven" then
    local key = S.items[v]
    if key and key ~= S.oven then
      S.oven = key
      C4:PersistSetValue("Oven", key)
      S.st, S.connected = {}, nil
      S.peers = {}
      Hello()
      PeerHello()
    end
  elseif strProperty:match("^Mode %- ") then
    Notify("ALLOWED_HVAC_MODES_CHANGED", { MODES = HvacModes() })
    ShowWhenDone()
    S.lastExtras = nil
    PushExtras()
    PublishPage()
  elseif strProperty == "Sabbath Control" then
    PushExtras()
    PublishPage()
  elseif strProperty == "Temperature When Off" then
    if S.lastStatus then ApplyStatus(S.lastStatus) end
  elseif strProperty == "LED On Color" or strProperty == "LED Off Color" then
    for _, b in ipairs(LIGHT_BUTTONS) do SendColors(b) end
    UpdateLeds()
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  local vlist = {
    { "COOK_MODE", "Off", "STRING" }, { "OVEN_STATE", "", "STRING" },
    { "TARGET_TEMP_F", "0", "NUMBER" }, { "CURRENT_TEMP_F", "0", "NUMBER" },
    { "IS_COOKING", "0", "BOOL" }, { "IS_PREHEATING", "0", "BOOL" }, { "IS_ONLINE", "0", "BOOL" },
    { "LIGHT_ON", "0", "BOOL" }, { "DOOR_OPEN", "0", "BOOL" },
    { "PROBE_PLUGGED", "0", "BOOL" }, { "PROBE_TEMP_F", "0", "NUMBER" }, { "PROBE_TARGET_F", "160", "NUMBER" },
    { "COOK_TIME_LEFT_MIN", "0", "NUMBER" }, { "SABBATH", "0", "BOOL" },
    { "PANEL_STATE", "{}", "STRING" },
  }
  for _, v in ipairs(vlist) do C4:AddVariable(v[1], v[2], v[3], true, false) end
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  shown["Debug Mode"] = nil
  local oven = C4:PersistGetValue("Oven")
  if type(oven) == "string" then S.oven = oven end
  local sp = tonumber(C4:PersistGetValue("Setpoint") or "")
  if sp then S.setpoint = sp end
  local pt = tonumber(C4:PersistGetValue("ProbeTarget") or "")
  if pt then S.probeTarget = pt end
  S.connected = false
  SetProp("Status", "Looking for the Whirlpool Cloud Agent...")
  SetProp("Last Commands Received", "")
  SendAll()
  ShowWhenDone()
  C4:SetTimer(3000, function() Hello() end)
  C4:SetTimer(3500, function() C4:SendToProxy(PANEL_PROXY, "URL_CHANGED", { url = PANEL_URL }) end)
  C4:SetTimer(5000, function() ShowPanel.firstInit() end)
  C4:SetTimer(6000, function() PeerHello(); SendPeers() end)
  C4:SetTimer(10000, function() SendAll() end)
  -- re-announce every 5 minutes (covers agent restarts)
  C4:SetTimer(300000, function() Hello() end, true)
  HubSetup()
end

---------------------------------------------------------------------------
-- Driver Hub (read-only report for Claude) and GitHub updates
---------------------------------------------------------------------------
function OvenReport()
  local st = S.st or {}
  local names = {}
  for _, m in ipairs(EnabledModes()) do names[#names + 1] = m.name end
  local lines = {
    "Whirlpool Oven " .. DRIVER_VERSION .. ", cavity " .. (Cavity() == "L" and "lower" or "upper"),
    "Status: " .. Prop("Status") .. "   Bridge: " .. Prop("Bridge"),
    "Mode: " .. tostring(S.mode) .. "   State: " .. tostring(S.hvacState) .. "   Oven State: " .. Prop("Oven State"),
    "Setpoint: " .. tostring(S.setpoint) .. " F   Oven Temperature: " .. Prop("Oven Temperature"),
    "Probe: " .. Prop("Probe") .. "   Cook Time: " .. Prop("Cook Time") .. "   Hold: " .. tostring(S.holdMode),
    "Door: " .. Prop("Door") .. "   Light: " .. Prop("Oven Light") .. "   Sabbath: " .. Prop("Sabbath Mode"),
    "Raw: mode " .. tostring(st.mode) .. ", state " .. tostring(st.state) .. ", food " .. tostring(st.food)
      .. ", easy " .. tostring(st.easy) .. ", proof " .. tostring(st.proof) .. ", target " .. tostring(st.target),
    "Modes offered: " .. table.concat(names, ", "),
    "Live Updates: " .. Prop("Live Updates"),
    "Last Error: " .. Prop("Last Error"),
    "Last Commands: " .. Prop("Last Commands Received"),
    "Oven page: last state " .. (S.pageJson and (#S.pageJson .. " bytes") or "none yet") .. ", last message from page " .. (S.pageSeen or "none yet"),
    "Oven page tile: " .. tostring(ShowPanel and ShowPanel.status),
    (S.pageLog and #S.pageLog > 0) and ("Page log: " .. table.concat(S.pageLog, " | ")) or "",
  }
  return table.concat(lines, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Whirlpool Oven",
    version = DRIVER_VERSION,
    actions = {
      { id = "oven_report", label = "Oven Report", readonly = true,
        description = "Mode, temperatures, probe, cook time, door, light, Sabbath and the raw cloud values",
        run = function() return OvenReport() end },
      { id = "panel_state", label = "Oven Page State", readonly = true,
        description = "The JSON state last sent to the oven page tile",
        run = function() return S.pageJson or "(nothing sent yet)" end },
    },
    state = function()
      return { mode = S.mode, state = S.hvacState, setpoint_f = S.setpoint, temperature_f = S.tempF,
        connected = S.connected == true, door = Prop("Door"), sabbath = Prop("Sabbath Mode") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.agent then
    C4:SendToDevice(S.agent, "WH_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true)
  end
end

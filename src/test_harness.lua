-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Simulated controller: Whirlpool Cloud Agent + Whirlpool Oven + Whirlpool Oven Control, with a fake Whirlpool cloud.
local cjson = require("cjson")
local AGENT_DIR, OVEN_DIR, PANEL_DIR = arg[1], arg[2], arg[3] or "panel"

local clock = 0
local timers = {}
local queue = {}          -- deferred calls (HTTP replies, device messages)
local function defer(fn) queue[#queue + 1] = fn end
local fakeTime = 1700000000
os.time = function() return fakeTime + math.floor(clock / 1000) end

-- ---------------- fake cloud
local cloud = {
  tokens = 0, refreshFail = false, commands = {}, wsFrames = {},
  oven = {
    Online = "1",
    OvenUpperCavity_OpStatusState = "0", OvenUpperCavity_CycleSetCommonMode = "0",
    OvenUpperCavity_DisplStatusDisplayTemp = "0", OvenUpperCavity_CycleSetTargetTemp = "0",
    OvenUpperCavity_DisplaySetLightOn = "0", OvenUpperCavity_OpStatusDoorOpen = "0",
    OvenLowerCavity_OpStatusState = "0", OvenLowerCavity_CycleSetCommonMode = "0",
    OvenLowerCavity_DisplStatusDisplayTemp = "0", OvenLowerCavity_CycleSetTargetTemp = "0",
    OvenLowerCavity_DisplaySetLightOn = "0",
  },
}
local function form(body)
  local t = {}
  for k, v in body:gmatch("([^&=]+)=([^&]*)") do t[k] = v:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end) end
  return t
end

local function cloudHttp(method, url, body, headers)
  local path = url:gsub("^https://[^/]+", "")
  if path == "/oauth/token" then
    local f = form(body)
    assert(headers["Content-Type"] == "application/x-www-form-urlencoded")
    assert(f.client_id == "kitchenaid_android_v2", "client id " .. tostring(f.client_id))
    if f.grant_type == "password" then
      if f.username ~= "chef@example.com" or f.password ~= "secret pass&1" then return 401, '{"error":"invalid_grant"}' end
    elseif f.grant_type == "refresh_token" then
      if cloud.refreshFail or f.refresh_token ~= "R1" then return 400, '{}' end
    end
    cloud.tokens = cloud.tokens + 1
    return 200, cjson.encode({ access_token = "A" .. cloud.tokens, refresh_token = "R1", expires_in = 3600, accountId = 777 })
  end
  if headers["Authorization"] ~= "Bearer A" .. cloud.tokens then return 401, "{}" end
  if path == "/api/v3/appliance/all/account/777" then
    return 200, cjson.encode({ ["777"] = { ["loc1"] = {
      legacyAppliance = {},
      tsAppliance = {
        { SAID = "WPR4ABC", APPLIANCE_NAME = "Kitchen, Double", CATEGORY_NAME = "Cooking", MODEL_NO = "KOED530PSS", DATA_MODEL_KEY = "DDM_COOKING_BIO_SELF_CLEAN_TOURMALINE_V2" },
        { SAID = "WASH1", APPLIANCE_NAME = "Washer", CATEGORY_NAME = "Laundry", DATA_MODEL_KEY = "DDM_LAUNDRY_WASHER" },
      } } } })
  end
  if path == "/api/v1/share-accounts/appliances" then return 404, "{}" end
  if path == "/api/v1/appliance/WPR4ABC" then
    local attrs = {}
    for k, v in pairs(cloud.oven) do attrs[k] = { value = v, updateTime = 1 } end
    return 200, cjson.encode({ attributes = attrs })
  end
  if path == "/api/v1/appliance/command" then
    local j = cjson.decode(body)
    cloud.commands[#cloud.commands + 1] = j
    return 200, '{"status":"ok"}'
  end
  if path == "/api/v1/client_auth/webSocketUrl" then
    return 200, '{"url":"wss://ws.example.com/appliance/websocket"}'
  end
  return 404, "{}"
end

-- ---------------- websocket server side
local ws = { agentEnv = nil, stage = "closed", rx = "" }
local function serverFrame(text)
  local len = #text
  if len < 126 then return string.char(0x81, len) .. text end
  return string.char(0x81, 126, math.floor(len / 256), len % 256) .. text
end
local function bxor(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end
local function unmask(d)
  local out, frames = d, {}
  while #out >= 2 do
    local b2 = out:byte(2)
    local len, pos = b2 % 128, 3
    if len == 126 then len = out:byte(3) * 256 + out:byte(4); pos = 5 end
    local m = { out:byte(pos, pos + 3) }; pos = pos + 4
    local p = out:sub(pos, pos + len - 1)
    local t = {}
    for i = 1, #p do t[i] = string.char(bxor(p:byte(i), m[(i - 1) % 4 + 1])) end
    frames[#frames + 1] = table.concat(t)
    out = out:sub(pos + len)
  end
  return frames
end

local function wsPush(text)
  local env = ws.agentEnv
  defer(function() env.ReceivedFromNetwork(6001, 443, serverFrame(text)) end)
end

-- ---------------- per-driver environment
local function newEnv(name, dir, devId)
  local env = setmetatable({}, { __index = _G })
  env.Properties = {}
  env._vars, env._events, env._proxy, env._persist, env._lists = {}, {}, {}, {}, {}
  local C4 = {}
  env.C4 = C4
  function C4:GetDeviceID() return devId end
  function C4:UpdateProperty(n, v) env.Properties[n] = v end
  function C4:UpdatePropertyList(n, items, cur) env._lists[n] = items; env.Properties[n] = cur end
  function C4:AddVariable(n, v) env._vars[n] = v end
  function C4:SetVariable(n, v) env._vars[n] = v end
  function C4:FireEvent(e) env._events[#env._events + 1] = e end
  env._hidden = {}
  function C4:SetPropertyAttribs(n, hide) env._hidden[n] = (hide == 1) end
  function C4:PersistSetValue(k, v) env._persist[k] = v end
  function C4:PersistGetValue(k) return env._persist[k] end
  function C4:JsonEncode(t) return cjson.encode(t) end
  function C4:JsonDecode(s) return cjson.decode(s) end
  function C4:SendToProxy(b, cmd, p, kind) env._proxy[#env._proxy + 1] = { b = b, c = cmd, p = p } end
  function C4:SetTimer(ms, fn, rep)
    local t = { ms = ms, fn = fn, rep = rep, next = clock + ms }
    function t:Cancel() t.dead = true end
    timers[#timers + 1] = t
    return t
  end
  function C4:GetDevicesByC4iName(n) return env._find(n) end
  function C4:SendToDevice(dev, cmd, p) defer(function() env._route(dev, cmd, p) end) end
  function C4:url()
    local u = {}
    function u:SetOption() end
    function u:OnDone(f) u.cb = f end
    local function go(method, url, body, headers)
      defer(function()
        if cloud.netDown then u.cb(u, {}, 7, "Could not resolve host"); return end
        local code, rb = cloudHttp(method, url, body, headers)
        u.cb(u, { { code = code, body = rb } }, 0, nil)
      end)
    end
    function u:Get(url, h) go("GET", url, nil, h) end
    function u:Post(url, b, h) go("POST", url, b, h) end
    function u:Put(url, b, h) go("PUT", url, b, h) end
    return u
  end
  function C4:CreateNetworkConnection() end
  function C4:NetPortOptions() end
  function C4:NetConnect(b, p)
    ws.agentEnv = env; ws.stage = "tcp"
    defer(function() env.OnConnectionStatusChanged(b, p, "ONLINE") end)
  end
  function C4:NetDisconnect() ws.stage = "closed" end
  function C4:SendToNetwork(b, p, data)
    if ws.stage == "tcp" then
      assert(data:find("GET /appliance/websocket HTTP/1.1", 1, true), "handshake path")
      ws.stage = "open"
      defer(function() env.ReceivedFromNetwork(b, p, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n") end)
      return
    end
    for _, f in ipairs(unmask(data)) do
      cloud.wsFrames[#cloud.wsFrames + 1] = f
      if f:match("^CONNECT\n") then
        assert(f:find("wcloudtoken:A", 1, true), "token in CONNECT")
        wsPush("CONNECTED\nversion:1.2\nheart-beat:0,0\n\n\0")
      end
    end
  end
  env.print = function(...) end
  function C4:GetDriverFileName() return ({ agent = "whirlpool_cloud_agent.c4z", oven = "whirlpool_oven.c4z", panel = "whirlpool_oven_control.c4z" })[name] end
  function C4:SendDataToUI() end
  function C4:GetBoundConsumerDevices() return { ["500"] = "Oven Control" } end
  function C4:RoomGetId() return 9 end
  function C4:GetProxyDevicesByName() return {} end
  -- add-ons in the .c4z root load into this driver's environment, like on a controller
  env.require = function(mod)
    if env._loaded and env._loaded[mod] then return end
    env._loaded = env._loaded or {}
    local c = assert(loadfile(dir .. "/" .. mod .. ".lua"))
    setfenv(c, env); c()
    env._loaded[mod] = true
  end
  local chunk = assert(loadfile(dir .. "/driver.lua"))
  setfenv(chunk, env)
  chunk()
  return env
end

local agent = newEnv("agent", AGENT_DIR, 100)
local oven = newEnv("oven", OVEN_DIR, 200)
local devs = { [100] = agent, [200] = oven }
local function route(dev, cmd, p) local e = devs[dev]; if e then e.ExecuteCommand(cmd, p) end end
agent._route, oven._route = route, route
agent._find = function(n) if n == "whirlpool_oven.c4z" then return { ["200"] = "Oven" } end return {} end
oven._find = function(n) if n == "whirlpool_cloud_agent.c4z" then return { ["100"] = "Agent" } end return {} end

-- properties from driver.xml defaults
local function loadDefaults(env, dir)
  local x = io.open(dir .. "/driver.xml"):read("*a")
  for p in x:gmatch("<property>(.-)</property>") do
    local n = p:match("<name>(.-)</name>")
    env.Properties[n] = p:match("<default>(.-)</default>") or ""
  end
end
loadDefaults(agent, AGENT_DIR); loadDefaults(oven, OVEN_DIR)

local function pump()
  for _ = 1, 200 do
    if #queue == 0 then return end
    local q = queue; queue = {}
    for _, f in ipairs(q) do f() end
  end
end
local function advance(ms)
  local target = clock + ms
  while true do
    pump()
    local nt
    for _, t in ipairs(timers) do if not t.dead and t.next <= target and (not nt or t.next < nt.next) then nt = t end end
    if not nt then break end
    clock = nt.next
    nt.fn()
    if nt.rep then nt.next = nt.next + nt.ms else nt.dead = true end
  end
  clock = target
  pump()
end

local function last(env, cmd)
  for i = #env._proxy, 1, -1 do if env._proxy[i].c == cmd and env._proxy[i].b == 5001 then return env._proxy[i].p end end
end
local function lastTo(env, b, cmd)
  for i = #env._proxy, 1, -1 do if env._proxy[i].c == cmd and env._proxy[i].b == b then return env._proxy[i].p end end
end
local function has(t, v) for _, x in ipairs(t) do if x == v then return true end end end
local pass = 0
local function check(c, m) if not c then error("FAIL: " .. m, 2) end pass = pass + 1; print("ok  " .. m) end

-- ---------------- scenario
agent.OnDriverInit(); oven.OnDriverInit()
agent.OnDriverLateInit(); oven.OnDriverLateInit()
advance(4000)
check(agent.Properties["Account Status"]:find("Not signed in"), "agent starts signed out")
check(oven.Properties["Status"]:find("Sign in") ~= nil, "oven asks for sign-in: " .. oven.Properties["Status"])
check(last(oven, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Bake,Convect Bake,Convect Roast,Convect Pastry,Probe Bake,Probe Convect Bake,Probe Convect Roast,Broil,Convect Broil,Air Fry,Keep Warm,Proof,Rapid Proof", "cook modes are HVAC modes")

-- wrong password
agent.Properties["Email"] = "chef@example.com"; agent.Properties["Password"] = "wrong"
agent.ExecuteCommand("LUA_ACTION", { ACTION = "SignIn" }); advance(1000)
check(agent.Properties["Account Status"] == "Email or password was not accepted", "bad password reported")
check(has(agent._events, "Sign-In Failed"), "Sign-In Failed event")

-- good password
agent.Properties["Password"] = "secret pass&1"
agent.ExecuteCommand("LUA_ACTION", { ACTION = "SignIn" }); advance(2000)
check(agent.Properties["Account Status"] == "Signed in", "signed in")
check(agent.Properties["Ovens Found"] == "Kitchen, Double (KOED530PSS)", "oven found, washer ignored: " .. agent.Properties["Ovens Found"])
check(agent.Properties["Live Updates"]:find("^Connected") ~= nil, "live updates connected: " .. agent.Properties["Live Updates"])
local subs = 0
for _, f in ipairs(cloud.wsFrames) do if f:find("destination:/topic/WPR4ABC", 1, true) then subs = subs + 1 end end
check(subs == 1, "subscribed to oven topic")
check(agent._persist.Auth:find('"refresh_token":"R1"', 1, true) ~= nil, "refresh token persisted")
check(agent._persist.Auth:find("secret", 1, true) == nil, "password not persisted")

-- oven selector: double oven gives two entries, nothing auto-picked
advance(1000)
check(oven._lists["Oven"] == "Kitchen  Double - Upper Oven,Kitchen  Double - Lower Oven,(choose an oven)", "selector lists both cavities: " .. tostring(oven._lists["Oven"]))
oven.Properties["Oven"] = "Kitchen  Double - Lower Oven"; oven.OnPropertyChanged("Oven"); advance(1000)
check(oven._persist.Oven == "WPR4ABC:L", "lower cavity chosen")
check(agent.Properties["Linked Ovens"] == "Kitchen, Double lower (device 200)", "agent shows link: " .. agent.Properties["Linked Ovens"])
check(oven.Properties["Status"] == "Connected", "oven connected: " .. oven.Properties["Status"])
check(last(oven, "CONNECTION").CONNECTED == "true", "proxy connection true")

-- start Convect Bake from the thermostat UI
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Convect Bake" }); advance(500)
local c = cloud.commands[#cloud.commands]
check(c.header.said == "WPR4ABC" and c.header.command == "setAttributes", "command header")
check(c.body.OvenLowerCavity_CycleSetCommonMode == "6" and c.body.OvenLowerCavity_CycleSetTargetTemp == "1767" and c.body.OvenLowerCavity_OpSetOperations == "2",
  "convect bake 350F sent to lower cavity (1767)")
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Convect Bake", "UI shows Convect Bake")

-- cloud pushes preheating then cooking
local function push(attrs)
  wsPush("MESSAGE\ndestination:/topic/WPR4ABC\nsubscription:sub-1\n\n" .. cjson.encode({ said = "WPR4ABC", attributeMap = attrs, timestamp = 1 }) .. "\0")
end
push({ OvenLowerCavity_OpStatusState = "1", OvenLowerCavity_CycleSetCommonMode = "6", OvenLowerCavity_CycleSetTargetTemp = "1767", OvenLowerCavity_DisplStatusDisplayTemp = "380" })
advance(200)
check(last(oven, "HVAC_STATE_CHANGED").STATE == "Preheating", "preheating state")
check(last(oven, "TEMPERATURE_CHANGED").TEMPERATURE == "100", "current temp 38C -> 100F")
check(has(oven._events, "Cooking Started"), "Cooking Started event")
push({ OvenLowerCavity_OpStatusState = "2", OvenLowerCavity_DisplStatusDisplayTemp = "1767" })
advance(200)
check(last(oven, "HVAC_STATE_CHANGED").STATE == "Convect Bake", "state shows cook mode after preheat")
check(has(oven._events, "Preheat Complete"), "Preheat Complete event")
check(oven._vars.CURRENT_TEMP_F == "350", "CURRENT_TEMP_F variable")

-- arrows: three presses become one command
local n0 = #cloud.commands
oven.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "355", CELSIUS = "179" })
oven.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "360" })
oven.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "365" })
advance(500)
check(#cloud.commands == n0, "no command while arrows are pressed")
check(last(oven, "SINGLE_SETPOINT_CHANGED").SETPOINT == "365", "setpoint shown at once")
advance(2000)
check(#cloud.commands == n0 + 1 and cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetTargetTemp == "1850", "one command for 365F (1850)")

-- Broil narrows range and clamps
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Broil" }); advance(500)
check(last(oven, "DYNAMIC_CAPABILITIES_CHANGED").SINGLE_SETPOINT_MIN_F == 450, "broil range 450-550")
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetCommonMode == "8" and cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetTargetTemp == "2322", "broil at 450F (2322)")

-- stale push during the command grace period does not flip the mode back
push({ OvenLowerCavity_CycleSetCommonMode = "6" }); advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Broil", "mode holds while command is pending")

-- light via keypad button binding
oven.OnBindingChanged(300, "BUTTON_LINK", true); advance(1000)
local col = lastTo(oven, 300, "BUTTON_COLORS")
check(col and col.ON_COLOR.COLOR_STR == "ffffff", "button colors sent on bind")
oven.ReceivedFromProxy(300, "DO_PUSH", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "1", "toggle button turns light on")
check(lastTo(oven, 300, "MATCH_LED_STATE").STATE == "1", "toggle LED on")
check(lastTo(oven, 302, "MATCH_LED_STATE").STATE == "0", "off-button LED off")
oven.ReceivedFromProxy(300, "DO_PUSH", {}); advance(200)
check(#cloud.commands == n0 + 2 + 1, "second press within 1 s ignored")
advance(1500)
oven.ReceivedFromProxy(302, "DO_PUSH", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "off button turns light off")
push({ OvenLowerCavity_DisplaySetLightOn = "1" }); advance(200)
check(has(oven._events, "Light On") and lastTo(oven, 300, "MATCH_LED_STATE").STATE == "1", "light state from cloud updates LED + event")

-- light proxy (Control4 lighting interface)
local nl = #cloud.commands
oven.ReceivedFromProxy(5002, "OFF", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "light proxy OFF sends light off")
check(lastTo(oven, 5002, "LIGHT_LEVEL") == "0", "light proxy reports level 0")
oven.ReceivedFromProxy(5002, "ON", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "1" and lastTo(oven, 5002, "LIGHT_LEVEL") == "100", "light proxy ON -> level 100")
oven.ReceivedFromProxy(5002, "TOGGLE", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "light proxy TOGGLE")
oven.ReceivedFromProxy(5002, "SET_LEVEL", { LEVEL = "60" }); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "1", "SET_LEVEL >0 turns on")
local nb = #cloud.commands
oven.ReceivedFromProxy(5002, "BUTTON_ACTION", { BUTTON_ID = "1", ACTION = "1" })
oven.ReceivedFromProxy(5002, "BUTTON_ACTION", { BUTTON_ID = "1", ACTION = "2" }); advance(200)
check(#cloud.commands == nb + 1 and cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "bottom button press+release = one off")
push({ OvenLowerCavity_DisplaySetLightOn = "1" }); advance(200)
check(lastTo(oven, 5002, "LIGHT_LEVEL") == "100", "light turned on at the oven shows on the light proxy")
check(lastTo(oven, 5002, "ONLINE_CHANGED").STATE == "true", "light proxy online")

-- light through the relay connection (relay-controlled light driver bound to 400)
check(lastTo(oven, 400, "CLOSED") ~= nil, "relay reports closed while the light is on")
oven.ReceivedFromProxy(400, "OPEN", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "relay OPEN turns the light off")
check(oven._proxy[#oven._proxy].b == 400 or lastTo(oven, 400, "OPENED") ~= nil, "relay reports opened")
oven.ReceivedFromProxy(400, "CLOSE", {}); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "1", "relay CLOSE turns the light on")
advance(1500)
nb = #cloud.commands
oven.ReceivedFromProxy(400, "TRIGGER", {}); oven.ReceivedFromProxy(400, "TOGGLE", {}); advance(200)
check(#cloud.commands == nb + 1 and cloud.commands[#cloud.commands].body.OvenLowerCavity_DisplaySetLightOn == "0", "relay trigger = one toggle")
local before = #oven._proxy
push({ OvenLowerCavity_DisplaySetLightOn = "1" }); advance(200)
local fb
for i = before + 1, #oven._proxy do if oven._proxy[i].b == 400 and oven._proxy[i].c == "CLOSED" then fb = true end end
check(fb, "light turned on at the oven reports closed on the relay")

-- programming commands
oven.ExecuteCommand("Start Cook", { ["Cook Mode"] = "Air Fry", ["Temperature F"] = "600" }); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetCommonMode == "41" and cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetTargetTemp == "2600", "Start Cook Air Fry clamps to 500F (2600)")
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Off" }); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_OpSetOperations == "1", "Off cancels cook")
advance(21000)
push({ OvenLowerCavity_OpStatusState = "0", OvenLowerCavity_CycleSetCommonMode = "0" }); advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Off" and has(oven._events, "Oven Turned Off"), "oven off from cloud")
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Heat" }); advance(200)
check(cloud.commands[#cloud.commands].body.OvenLowerCavity_CycleSetCommonMode == "41", "Heat starts last cook mode (Air Fry)")

-- errors from the cloud reach the oven driver
local saved = cloudHttp
cloudHttp = function(m, u, b, h) if u:find("command") then return 400, '{"error":"remote disabled"}' end return saved(m, u, b, h) end
oven.ExecuteCommand("Light On", {}); advance(500)
check(oven.Properties["Last Error"]:find("Remote Enable") ~= nil and has(oven._events, "Command Failed"), "rejected command reported")
cloudHttp = saved

-- token expiry: refresh token used, websocket reconnects on 3000 close
local tokensBefore = cloud.tokens
advance(3700 * 1000)
agent.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(2000)
check(cloud.tokens == tokensBefore + 1, "access token refreshed after expiry")
defer(function() agent.ReceivedFromNetwork(6001, 443, string.char(0x88, 2, 0x0B, 0xB8)) end); advance(100)
check(agent.Properties["Live Updates"]:find("retrying") ~= nil, "socket close schedules retry")
advance(31000)
check(agent.Properties["Live Updates"]:find("^Connected") ~= nil, "socket reconnects: " .. agent.Properties["Live Updates"])

-- ---- 1.2.0: modes as reported by a KitchenAid double oven, probe, cook time, sabbath, Cook Modes
advance(21000)   -- let earlier command grace periods expire
local function body() return cloud.commands[#cloud.commands].body end
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Convect Pastry" }); advance(500)
check(body().OvenLowerCavity_CycleSetCommonMode == "0" and body().OvenLowerCavity_CycleSetConvectBakeFood == "2" and body().OvenLowerCavity_OpSetOperations == "2",
  "Convect Pastry = mode 0 + ConvectBakeFood 2")
advance(21000)
push({ OvenLowerCavity_OpStatusState = "1", OvenLowerCavity_CycleSetCommonMode = "0", OvenLowerCavity_CycleSetConvectBakeFood = "2", OvenLowerCavity_CycleSetTargetTemp = "1627" })
advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Convect Pastry", "oven status ConvectBakeFood 2 shows Convect Pastry")
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Proof" }); advance(500)
check(body().OvenLowerCavity_CycleSetBreadProof == "1" and body().OvenLowerCavity_CycleSetConvectBakeFood == "0" and body().OvenLowerCavity_CycleSetTargetTemp == "378",
  "Proof = BreadProof 1 at 100F, clears pastry food setting")
check(last(oven, "SINGLE_SETPOINT_CHANGED").SETPOINT == "100" and last(oven, "DYNAMIC_CAPABILITIES_CHANGED").SINGLE_SETPOINT_MAX_F == 100, "Proof fixed at 100F")
advance(21000)
push({ OvenLowerCavity_OpStatusState = "2", OvenLowerCavity_CycleSetConvectBakeFood = "0", OvenLowerCavity_CycleSetBreadProof = "2", OvenLowerCavity_CycleSetTargetTemp = "433" })
advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Rapid Proof", "BreadProof 2 shows Rapid Proof")
push({ OvenLowerCavity_CycleSetTargetTemp = "65359" }); advance(200)
check(last(oven, "SINGLE_SETPOINT_CHANGED").SETPOINT == "110", "65359 target (cycle ending) ignored")

-- probe target from Extras, then a probe mode
local ex = last(oven, "EXTRAS_SETUP_CHANGED")
check(ex and ex.XML:find('command="WH_EXTRA_PROBE"', 1, true), "Extras has probe target")
oven.ReceivedFromProxy(5001, "WH_EXTRA_PROBE", { VALUE = "165" }); advance(200)
check(oven._vars.PROBE_TARGET_F == "165", "probe target set from Extras")
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Probe Convect Roast" }); advance(500)
check(body().OvenLowerCavity_CycleSetCommonMode == "16" and body().OvenLowerCavity_CycleSetMeatProbeTargetTemp == "739" and body().OvenLowerCavity_CycleSetBreadProof == "0",
  "Probe Convect Roast = mode 16 + probe target 165F (739)")
advance(21000)
push({ OvenLowerCavity_CycleSetBreadProof = "0", OvenLowerCavity_CycleSetCommonMode = "16", OvenLowerCavity_CycleSetTargetTemp = "1766",
  OvenLowerCavity_CycleSetMeatProbeTargetTemp = "739", OvenLowerCavity_AlertStatusMeatProbePluggedIn = "1", OvenLowerCavity_DisplStatusMeatProbeDisplayTemp = "600" })
advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Probe Convect Roast", "mode 16 with probe target shows Probe Convect Roast")
check(oven._vars.PROBE_TEMP_F == "140" and oven.Properties["Probe"] == "140 F, target 165 F", "probe temperature reported: " .. oven.Properties["Probe"])
push({ OvenLowerCavity_DisplStatusMeatProbeDisplayTemp = "740" }); advance(200)
check(has(oven._events, "Probe Target Reached"), "Probe Target Reached event")

-- cook time as hold mode
oven.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "1 Hour" }); advance(500)
check(body().OvenLowerCavity_TimeSetCookTimeSet == "3600" and body().OvenLowerCavity_OpSetCookTimeCompleteAction == "1" and body().OvenLowerCavity_OpSetOperations == "2"
  and body().OvenLowerCavity_CycleSetCommonMode == "16", "hold 1 Hour restarts the cook with cook time 3600 s")
check(last(oven, "HOLD_MODE_CHANGED").MODE == "1 Hour", "hold shows 1 Hour")
push({ OvenLowerCavity_TimeSetCookTimeSet = "3600", OvenLowerCavity_TimeStatusCookTimeRemaining = "3500" }); advance(200)
check(oven.Properties["Cook Time"] == "0:58 left of 1:00" and oven._vars.COOK_TIME_LEFT_MIN == "59", "cook time remaining: " .. oven.Properties["Cook Time"])
advance(21000)
push({ OvenLowerCavity_TimeStatusCookTimeRemaining = "0", OvenLowerCavity_OpStatusState = "1" }); advance(200)
check(oven.Properties["Cook Time"] == "1:00 (starts after preheat)" and last(oven, "HOLD_MODE_CHANGED").MODE == "1 Hour", "cook time waiting for preheat: " .. oven.Properties["Cook Time"])
push({ OvenLowerCavity_OpStatusState = "2" }); advance(200)
oven.ExecuteCommand("Set Cook Time", { Hours = "2", Minutes = "15" }); advance(500)
check(body().OvenLowerCavity_TimeSetCookTimeSet == "8100" and last(oven, "HOLD_MODE_CHANGED").MODE == "Hold Until", "Set Cook Time 2:15 (8100 s)")
oven.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Off" }); advance(500)
check(body().OvenLowerCavity_TimeSetCookTimeSet == "0" and body().OvenLowerCavity_OpSetOperations == "2" and last(oven, "HOLD_MODE_CHANGED").MODE == "Off", "hold Off restarts the cook without a cook time")
push({ OvenLowerCavity_TimeSetCookTimeSet = "0", OvenLowerCavity_TimeStatusCookTimeRemaining = "0" }); advance(200)

-- sabbath mode (whole oven, no cavity prefix)
local nS = #cloud.commands
oven.ReceivedFromProxy(5001, "WH_EXTRA_SABBATH", {}); advance(500)
check(#cloud.commands == nS and last(oven, "EXTRAS_SETUP_CHANGED").XML:find("Sabbath", 1, true) == nil, "Sabbath Control Status Only: no Sabbath switch on Extras")
check(last(oven, "EXTRAS_SETUP_CHANGED").XML:find("Door", 1, true) == nil, "door not on Extras")
push({ OvenLowerCavity_OpStatusDoorOpen = "1" }); advance(200)
check(oven.Properties["Door"] == "Open", "Door property shows open")
push({ OvenLowerCavity_OpStatusDoorOpen = "0" }); advance(200)
check(oven.Properties["Door"] == "Closed", "Door property shows closed")
oven.Properties["Sabbath Control"] = "Allow On/Off"; oven.OnPropertyChanged("Sabbath Control")
oven.ReceivedFromProxy(5001, "WH_EXTRA_SABBATH", {}); advance(500)
check(body().Sys_OperationSetSabbathModeEnabled == "1" and body().OvenLowerCavity_Sys_OperationSetSabbathModeEnabled == nil, "Sabbath button sends Sys_OperationSetSabbathModeEnabled=1")
push({ Sys_OperationSetSabbathModeEnabled = "1" }); advance(200)
check(oven.Properties["Sabbath Mode"] == "On" and last(oven, "EXTRAS_SETUP_CHANGED").XML:find("Sabbath Mode: On", 1, true) ~= nil, "sabbath state shown")
oven.ExecuteCommand("Sabbath Mode Off", {}); advance(500)
check(body().Sys_OperationSetSabbathModeEnabled == "0", "Sabbath Mode Off command")

-- Mode Yes/No properties limit the modes for this oven
local ALL = { "Bake","Convect Bake","Convect Roast","Convect Pastry","Probe Bake","Probe Convect Bake","Probe Convect Roast","Broil","Convect Broil","Air Fry","Keep Warm","Proof","Rapid Proof" }
local keep = { Bake = true, ["Convect Bake"] = true, Proof = true }
for _, n in ipairs(ALL) do oven.Properties["Mode - " .. n] = keep[n] and "Yes" or "No"; oven.OnPropertyChanged("Mode - " .. n) end
check(last(oven, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Bake,Convect Bake,Proof", "Mode Yes/No limits HVAC modes")
check(last(oven, "EXTRAS_SETUP_CHANGED").XML:find("WH_EXTRA_PROBE", 1, true) == nil, "no probe Extras without a probe mode")
check(oven._hidden["When Done - Bake"] == false and oven._hidden["When Done - Broil"] == true, "When Done properties shown only for the oven's modes")

oven.Properties["When Done - Bake"] = "Turn Off"
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Bake" }); advance(2000)
check(body().OvenLowerCavity_OpSetCookTimeCompleteAction == "3", "When Done - Bake = Turn Off sends complete action 3")
oven.Properties["When Done - Bake"] = "Hold Temperature"
for _, n in ipairs(ALL) do oven.Properties["Mode - " .. n] = "Yes"; oven.OnPropertyChanged("Mode - " .. n) end
check(last(oven, "ALLOWED_HVAC_MODES_CHANGED").MODES:find("Rapid Proof", 1, true) ~= nil, "all modes back on")

-- Sabbath mode on the oven: state 3, only Sabbath Bake (mode 5) offered
push({ Sys_OperationSetSabbathModeEnabled = "1", OvenLowerCavity_OpSetSabbathModeActive = "1", OvenLowerCavity_OpStatusState = "3",
  OvenLowerCavity_CycleSetCommonMode = "0", OvenLowerCavity_CycleSetMeatProbeTargetTemp = "0", OvenLowerCavity_TimeSetCookTimeSet = "0" })
advance(200)
check(last(oven, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Sabbath Bake" and has(oven._events, "Sabbath Mode On"), "Sabbath on: only Sabbath Bake offered")
check(oven.Properties["Oven State"] == "Sabbath (idle)" and oven.Properties["Status"] == "Connected", "sabbath idle state: " .. oven.Properties["Oven State"])
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Sabbath Bake" }); advance(2000)
check(body().OvenLowerCavity_CycleSetCommonMode == "5" and body().OvenLowerCavity_OpSetOperations == "2", "Sabbath Bake = mode 5")
advance(21000)
push({ OvenLowerCavity_OpStatusState = "2", OvenLowerCavity_CycleSetCommonMode = "5", OvenLowerCavity_CycleSetTargetTemp = "1488" }); advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Sabbath Bake" and last(oven, "SINGLE_SETPOINT_CHANGED").SETPOINT == "300", "oven in Sabbath Bake at 300F")
push({ Sys_OperationSetSabbathModeEnabled = "0", OvenLowerCavity_OpSetSabbathModeActive = "0", OvenLowerCavity_OpStatusState = "0", OvenLowerCavity_CycleSetCommonMode = "0" })
advance(200)
check(last(oven, "ALLOWED_HVAC_MODES_CHANGED").MODES:find("Rapid Proof", 1, true) ~= nil and has(oven._events, "Sabbath Mode Off"), "Sabbath off: normal modes back")

-- Upper cavity runs Convect Bake / Convect Roast as EasyConvectFood 3 / 4
oven.Properties["Oven"] = "Kitchen  Double - Upper Oven"; oven.OnPropertyChanged("Oven"); advance(1000)
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Convect Bake" }); advance(2000)
check(body().OvenUpperCavity_CycleSetCommonMode == "0" and body().OvenUpperCavity_CycleSetEasyConvectFood == "3", "upper Convect Bake = mode 0 + EasyConvectFood 3")
advance(21000)
push({ OvenUpperCavity_OpStatusState = "2", OvenUpperCavity_CycleSetCommonMode = "0", OvenUpperCavity_CycleSetEasyConvectFood = "4", OvenUpperCavity_CycleSetTargetTemp = "1766" })
advance(200)
check(last(oven, "HVAC_MODE_CHANGED").MODE == "Convect Roast", "upper EasyConvectFood 4 shows Convect Roast")
oven.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Bake" }); advance(2000)
check(body().OvenUpperCavity_CycleSetCommonMode == "2" and body().OvenUpperCavity_CycleSetEasyConvectFood == "0", "upper Bake clears EasyConvectFood")
push({ OvenUpperCavity_OpStatusState = "0", OvenUpperCavity_CycleSetEasyConvectFood = "0", OvenUpperCavity_CycleSetCommonMode = "0" })
oven.Properties["Oven"] = "Kitchen  Double - Lower Oven"; oven.OnPropertyChanged("Oven"); advance(1000)

-- back to off for the following tests
push({ OvenLowerCavity_OpStatusState = "0", OvenLowerCavity_CycleSetCommonMode = "0", OvenLowerCavity_CycleSetMeatProbeTargetTemp = "0",
  OvenLowerCavity_AlertStatusMeatProbePluggedIn = "0", OvenLowerCavity_TimeStatusCookTimeRemaining = "0", Sys_OperationSetSabbathModeEnabled = "0" })
advance(21000)

-- polling while live updates are down
agent.StopSocket(); local f0 = 0
cloud.oven.OvenLowerCavity_DisplStatusDisplayTemp = "2000"
advance(61000)
check(oven.Properties["Oven Temperature"] == "392 F (oven off)", "polling updates oven reading while socket is down: " .. oven.Properties["Oven Temperature"])
check(last(oven, "TEMPERATURE_CHANGED").TEMPERATURE == "0" and oven._vars.CURRENT_TEMP_F == "0", "oven off: thermostat shows 0, not the leftover display reading")
oven.Properties["Temperature When Off"] = "Show Oven Reading"; oven.OnPropertyChanged("Temperature When Off")
check(last(oven, "TEMPERATURE_CHANGED").TEMPERATURE == "392", "Show Oven Reading shows the reading while off")
oven.Properties["Temperature When Off"] = "Show 0"; oven.OnPropertyChanged("Temperature When Off")
check(last(oven, "TEMPERATURE_CHANGED").TEMPERATURE == "0", "back to 0 while off")

-- restart: agent signs in from the saved refresh token
local persisted = agent._persist
agent = newEnv("agent", AGENT_DIR, 100); devs[100] = agent
agent._route = route; agent._find = function(n) if n == "whirlpool_oven.c4z" then return { ["200"] = "Oven" } end return {} end
agent._persist = persisted
loadDefaults(agent, AGENT_DIR)
agent.Properties["Email"] = "chef@example.com"; agent.Properties["Password"] = "secret pass&1"
local statusBefore = oven.Properties["Status"]
agent.OnDriverInit(); agent.OnDriverLateInit(); advance(4000)
check(agent.Properties["Account Status"] ~= "Signed in", "agent still signing in 4 s after restart")
check(oven.Properties["Status"] == statusBefore and oven._lists.Oven ~= "(none found)" and oven._persist.Oven == "WPR4ABC:L",
  "oven keeps its last state while the agent signs in: " .. tostring(oven.Properties["Status"]))
advance(8000)
check(agent.Properties["Account Status"] == "Signed in" and agent.Properties["Ovens Found"]:find("Kitchen") ~= nil, "restart signs in from saved token")
check(agent.Properties["Linked Ovens"]:find("device 200") ~= nil and not tostring(oven.Properties["Status"]):find("No ovens"),
  "oven re-links by itself once the agent has signed in: " .. tostring(oven.Properties["Status"]))
oven.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(2000)
check(agent.Properties["Linked Ovens"]:find("device 200") ~= nil, "oven re-links after agent restart")

-- reboot with the network not up yet: token kept, retries until the cloud answers
persisted = agent._persist
agent.OnDriverDestroyed()
agent = newEnv("agent", AGENT_DIR, 100); devs[100] = agent
agent._route = route; agent._find = function(n) if n == "whirlpool_oven.c4z" then return { ["200"] = "Oven" } end return {} end
agent._persist = persisted
loadDefaults(agent, AGENT_DIR)
agent.Properties["Email"] = "chef@example.com"; agent.Properties["Password"] = "secret pass&1"
cloud.netDown = true
agent.OnDriverInit(); agent.OnDriverLateInit(); advance(12000)
check(agent.Properties["Account Status"]:find("retrying") ~= nil, "network down at boot: retrying (" .. agent.Properties["Account Status"] .. ")")
check(agent._persist.Auth:find('"refresh_token":"R1"', 1, true) ~= nil, "saved token kept while network is down")
advance(60000)
check(agent.Properties["Account Status"]:find("retrying") ~= nil, "still retrying while down")
cloud.netDown = false
advance(130000)
check(agent.Properties["Account Status"] == "Signed in" and agent.Properties["Ovens Found"]:find("Kitchen") ~= nil, "signs in once the network is up")
check(agent.Properties["Live Updates"]:find("^Connected") ~= nil, "live updates reconnect after boot: " .. agent.Properties["Live Updates"])

-- driver update with no usable saved token (e.g. wiped by 1.0.0): signs in with the stored password
agent.OnDriverDestroyed()
agent = newEnv("agent", AGENT_DIR, 100); devs[100] = agent
agent._route = route; agent._find = function(n) if n == "whirlpool_oven.c4z" then return { ["200"] = "Oven" } end return {} end
agent._persist = { Auth = '{"refresh_token":"","accountId":"","email":"chef@example.com","region":"US","brand":"KitchenAid"}' }
loadDefaults(agent, AGENT_DIR)
agent.Properties["Email"] = "chef@example.com"; agent.Properties["Password"] = "secret pass&1"
agent.OnDriverInit(); agent.OnDriverLateInit(); advance(12000)
check(agent.Properties["Account Status"] == "Signed in" and agent.Properties["Ovens Found"]:find("Kitchen") ~= nil, "update without saved token signs in with password: " .. agent.Properties["Account Status"])
advance(40000)
check(agent.Properties["Live Updates"]:find("^Connected") ~= nil, "live updates connect after update: " .. agent.Properties["Live Updates"])

-- Attribute Log and Log Oven Attributes action
do
  local lines, oldprint = {}, agent.print
  agent.print = function(x) lines[#lines + 1] = tostring(x) end
  agent.Properties["Attribute Log"] = "On"
  cloud.oven.OvenUpperCavity_CycleSetCommonMode = "77"
  agent.ExecuteCommand("LUA_ACTION", { ACTION = "LogAttributes" }); advance(2000)
  agent.print = oldprint
  local all = table.concat(lines, "\n")
  check(all:find("OvenUpperCavity_CycleSetCommonMode: [^\n]* %-> 77") ~= nil, "Attribute Log prints changes")
  check(all:find("OvenUpperCavity_CycleSetCommonMode = 77", 1, true) ~= nil, "Log Oven Attributes lists every attribute")
  agent.Properties["Attribute Log"] = "Off"
end

-- Driver Hub add-on and updater add-on
do
  local got = {}
  devs[300] = { ExecuteCommand = function(cmd, p) got[#got + 1] = { cmd = cmd, p = p } end }
  local function result(action)
    for i = #got, 1, -1 do if got[i].cmd == "HUB_ACTION_RESULT" and got[i].p.ACTION == action then return got[i].p end end
  end
  check(agent.Properties["Current Version"] == "2027.01.01.2" and oven.Properties["Current Version"] == "2027.01.01.2", "updater shows Current Version 2027.01.01.2")
  agent.ExecuteCommand("HUB_HELLO", { HUB = "300", CAPTURE = "0" }); advance(500)
  local reg
  for _, g in ipairs(got) do if g.cmd == "HUB_REGISTER" then reg = g.p.DATA end end
  check(reg and reg:find("Whirlpool Cloud Agent", 1, true) and reg:find("status_report", 1, true) and reg:find("update_check", 1, true) ~= nil,
    "agent registers with the hub (report + update actions)")
  agent.ExecuteCommand("HUB_RUN_ACTION", { HUB = "300", REQ = "1", ACTION = "status_report", ARGS = "{}" }); advance(500)
  local r = result("status_report")
  check(r and r.OK == "1" and r.DATA:find("Signed in: yes", 1, true) and not r.DATA:find("example.com", 1, true) and not r.DATA:find("WPR4ABC", 1, true),
    "status_report: signed in, no email, oven id shortened")
  agent.ExecuteCommand("HUB_RUN_ACTION", { HUB = "300", REQ = "2", ACTION = "oven_attributes", ARGS = "{}" }); advance(2000)
  r = result("oven_attributes")
  check(r and r.DATA:find("OvenLowerCavity_OpStatusState", 1, true) and not r.DATA:find("WPR4ABC", 1, true), "oven_attributes lists attributes, ids shortened")
  oven.ExecuteCommand("HUB_HELLO", { HUB = "300", CAPTURE = "0" }); advance(500)
  oven.ExecuteCommand("HUB_RUN_ACTION", { HUB = "300", REQ = "3", ACTION = "oven_report", ARGS = "{}" }); advance(500)
  r = result("oven_report")
  check(r and r.DATA:find("Whirlpool Oven 2027.01.01.2", 1, true) and r.DATA:find("Modes offered:", 1, true), "oven_report from the oven driver")
  oven.ExecuteCommand("WH_OVEN_LIST", { ITEMS = "", SIGNED_IN = "1" })
  check(true, "driver messages still reach the driver with the add-ons installed")
end

-- Whirlpool Oven Control: one driver for both ovens, page, relay lights, icons
do
  local all = function(n)
    if n == "whirlpool_oven.c4z" then return { ["200"] = "Oven" } end
    if n == "whirlpool_oven_control.c4z" then return { ["210"] = "Oven Control" } end
    if n == "whirlpool_cloud_agent.c4z" then return { ["100"] = "Agent" } end
    return {}
  end
  local pan = newEnv("panel", PANEL_DIR, 210); devs[210] = pan
  pan._route = route; pan._find = all; agent._find = all; oven._find = all
  loadDefaults(pan, PANEL_DIR)
  pan.Properties["Upper Oven Name"] = "Right Oven"; pan.Properties["Lower Oven Name"] = "Left Oven"
  pan.OnDriverInit(); pan.OnDriverLateInit(); advance(12000)
  local function page() return cjson.decode(pan._vars.PANEL_STATE) end
  local function lastP(b, cmd) return lastTo(pan, b, cmd) end
  check(pan._persist.Oven == "WPR4ABC", "panel picks the only range on the account by itself")
  check(pan._lists["Oven"] == "Kitchen  Double", "panel lists the appliance once, not per cavity: " .. tostring(pan._lists["Oven"]))
  check(agent.Properties["Linked Ovens"]:find("device 210", 1, true) ~= nil, "agent links the Oven Control driver: " .. agent.Properties["Linked Ovens"])
  ws.agentEnv = agent  -- older agent copies from the restart tests still run timers in this harness
  cloud.oven.XCat_RemoteSetRemoteControlEnable = "1"; push({ XCat_RemoteSetRemoteControlEnable = "1" }); advance(300)
  pan.ExecuteCommand("PANEL", { data = '{"action":"GET_STATE"}' }); advance(300)
  local p = page()
  check(p.id == "U" and p.name == "Right Oven" and p.double == true and #p.others == 1 and p.others[1].id == "L" and p.others[1].name == "Left Oven", "page has both ovens with their names")
  check(p.side == "R" and p.others[1].side == "L", "lower oven drawn on the left by default")
  check(p.connected == true and p.others[1].connected == true and p.remote == true, "both connected, Remote Start shown")
  check(pan._hidden["Lower Mode - Bake"] == false, "lower oven settings shown on a double oven")
  check(lastP(5001, "ICON_CHANGED").icon ~= "offline", "tile icon leaves offline once connected: " .. lastP(5001, "ICON_CHANGED").icon)

  -- Start on the lower oven from the page with cook time and When Done
  pan.ExecuteCommand("PANEL", { data = '{"action":"START","target":"L","mode":"Bake","temp":377,"cookTime":1800,"whenDone":"Keep Warm"}' }); advance(500)
  check(body().OvenLowerCavity_CycleSetCommonMode == "2" and body().OvenLowerCavity_CycleSetTargetTemp == "1906" and body().OvenLowerCavity_TimeSetCookTimeSet == "1800"
    and body().OvenLowerCavity_OpSetCookTimeCompleteAction == "2" and body().OvenUpperCavity_CycleSetCommonMode == nil, "page Start goes to the lower oven only (375F, 30 min, keep warm)")
  check(pan.Properties["Lower When Done - Bake"] == "Keep Warm" and pan.Properties["Upper When Done - Bake"] ~= "Keep Warm", "When Done is kept per oven")
  -- page command with no oven is refused
  local n = #cloud.commands
  pan.ExecuteCommand("PANEL", { data = '{"action":"STOP"}' }); advance(500)
  pan.ExecuteCommand("PANEL", { data = '{"action":"STOP","target":"X"}' }); advance(500)
  check(#cloud.commands == n and pan.Properties["Last Error"]:find("without an oven", 1, true) ~= nil, "page command without a known oven is not run")
  -- Mode Yes/No per oven
  pan.Properties["Upper Mode - Broil"] = "No"; pan.OnPropertyChanged("Upper Mode - Broil")
  pan.ExecuteCommand("PANEL", { data = '{"action":"START","target":"U","mode":"Broil","temp":500}' }); advance(500)
  check(#cloud.commands == n, "a mode set to No for that oven is refused")
  local names = {}
  for _, m in ipairs(page().modes) do names[m.name] = true end
  check(not names.Broil and page().others[1].modes[8].name == "Broil", "page lists each oven's own modes")
  check(pan._hidden["Upper When Done - Broil"] == true and pan._hidden["Lower When Done - Broil"] == false, "When Done shown only for the oven's modes")

  -- status from the cloud: lower preheating -> tile preheat, events and variables per oven
  push({ OvenLowerCavity_OpStatusState = "1", OvenLowerCavity_CycleSetCommonMode = "2", OvenLowerCavity_CycleSetTargetTemp = "1906", OvenLowerCavity_DisplStatusDisplayTemp = "900" }); advance(300)
  check(lastP(5001, "ICON_CHANGED").icon == "preheat", "tile shows preheating")
  check(pan._vars.LOWER_IS_PREHEATING == "1" and pan._vars.UPPER_IS_PREHEATING == "0" and pan._vars.LOWER_COOK_MODE == "Bake", "variables per oven")
  check(has(pan._events, "Lower Oven Cooking Started"), "Lower Oven Cooking Started event")
  push({ OvenUpperCavity_OpStatusDoorOpen = "1" }); advance(300)
  check(lastP(5001, "ICON_CHANGED").icon == "preheat" and has(pan._events, "Upper Oven Door Opened"), "door on the idle oven doesn't hide the busier one")
  push({ OvenLowerCavity_OpStatusState = "2" }); advance(300)
  check(lastP(5001, "ICON_CHANGED").icon == "cooking" and has(pan._events, "Lower Oven Preheat Complete"), "tile shows cooking after preheat")
  push({ OvenLowerCavity_OpStatusState = "0", OvenLowerCavity_CycleSetCommonMode = "0" }); advance(300)
  check(lastP(5001, "ICON_CHANGED").icon == "door", "both off with a door open: door icon")
  push({ OvenUpperCavity_OpStatusDoorOpen = "0" }); advance(300)
  check(lastP(5001, "ICON_CHANGED").icon == "off", "all off: off icon")

  -- relay lights: one per oven, feedback from page and oven
  pan.ReceivedFromProxy(410, "CLOSE", {}); advance(300)
  check(body().OvenLowerCavity_DisplaySetLightOn == "1" and body().OvenUpperCavity_DisplaySetLightOn == nil, "lower relay CLOSE turns on the lower light only")
  check(lastP(410, "CLOSED") ~= nil and page().others[1].light == true, "relay feedback and page follow")
  pan.ExecuteCommand("PANEL", { data = '{"action":"LIGHT","target":"U","on":true}' }); advance(300)
  check(body().OvenUpperCavity_DisplaySetLightOn == "1" and lastP(400, "CLOSED") ~= nil, "page light on the upper oven reports closed on its relay")
  local before = #pan._proxy
  push({ OvenUpperCavity_DisplaySetLightOn = "0" }); advance(300)
  local opened
  for i = before + 1, #pan._proxy do if pan._proxy[i].b == 400 and pan._proxy[i].c == "OPENED" then opened = true end end
  check(opened, "light turned off at the oven reports opened on the relay")
  -- the Android Navigator passes the page's JSON as parameters with booleans as "True"/"False"
  pan.ExecuteCommand("PANEL", { action = "LIGHT", on = "True", target = "U" }); advance(300)
  check(body().OvenUpperCavity_DisplaySetLightOn == "1" and page().light == true, "page Light with on=True (string) turns the light on")
  pan.ExecuteCommand("PANEL", { action = "LIGHT", on = "False", target = "U" }); advance(300)
  check(body().OvenUpperCavity_DisplaySetLightOn == "0" and page().light == false, "page Light with on=False (string) turns it off")
  -- the cloud refuses the light: the page shows the real state again with a short error
  local saved2 = cloudHttp
  cloudHttp = function(m, u, b, h) if u:find("command") then return 400, '{"error":"remote disabled"}' end return saved2(m, u, b, h) end
  pan.ExecuteCommand("PANEL", { action = "LIGHT", on = "True", target = "L" }); advance(300)
  check(page().others[1].light == true, "light shows on at once after the press")
  advance(11000)
  check(page().others[1].light == false and pan.Properties["Last Error"]:find("did not respond", 1, true) ~= nil, "unconfirmed light goes dark again with an error")
  cloudHttp = saved2
  advance(1500)
  local wasOn = pan._vars.LOWER_LIGHT_ON == "1"
  pan.ReceivedFromProxy(310, "DO_PUSH", {}); advance(300)
  check(body().OvenLowerCavity_DisplaySetLightOn == (wasOn and "0" or "1"), "lower keypad toggle")

  -- programming commands name the oven
  pan.ExecuteCommand("Start Cook", { Oven = "Right Oven", ["Cook Mode"] = "Bake", ["Temperature F"] = "400", ["Cook Time Minutes"] = "20" }); advance(300)
  check(body().OvenUpperCavity_CycleSetCommonMode == "2" and body().OvenUpperCavity_TimeSetCookTimeSet == "1200", "Start Cook by oven name")
  n = #cloud.commands
  pan.ExecuteCommand("Oven Off", { Oven = "Middle" }); advance(300)
  check(#cloud.commands == n, "unknown oven in a command is refused")
  pan.ExecuteCommand("Oven Off", { Oven = "Upper" }); advance(300)
  check(body().OvenUpperCavity_OpSetOperations == "1", "Oven Off Upper")
  pan.ExecuteCommand("WH_ERROR", { MESSAGE = "Remote Enable is off" }); advance(100)
  check(lastTo(pan, 5001, "ICON_CHANGED").icon == "error" and has(pan._events, "Command Failed"), "a refused cloud command shows Needs attention on the tile")
  advance(122000)
  check(lastTo(pan, 5001, "ICON_CHANGED").icon ~= "error", "Needs attention clears after 2 minutes")
  pan.Properties["Lower Oven Side"] = "Right"; pan.OnPropertyChanged("Lower Oven Side"); advance(100)
  check(page().side == "L" and page().others[1].side == "R", "Lower Oven Side swaps the drawing")

  -- the thermostat driver still works next to it, and both get status
  check(oven._vars.LIGHT_ON ~= nil, "thermostat driver still linked")
  -- every tile icon the driver can send is declared in driver.xml and has its 70/90/300 files
  do
    local x = io.open(PANEL_DIR .. "/driver.xml"):read("*a")
    local ok = x:find('<state id="default">', 1, true) ~= nil
    for id in pairs(pan.ICON_TEXT) do
      if not x:find('<state id="' .. id .. '">', 1, true) then ok = false end
      for _, sz in ipairs({ 70, 90, 300 }) do
        local f = io.open(PANEL_DIR .. "/www/icons/" .. id .. "_" .. sz .. ".png", "rb")
        if f then f:close() else ok = false end
      end
    end
    check(ok, "every tile icon state is declared in driver.xml with its files")
  end
  pan.ExecuteCommand("HUB_HELLO", { HUB = "300", CAPTURE = "0" }); advance(500)
  check(pan.Properties["Current Version"] == "2027.01.01.2", "Oven Control shows Current Version")
  check(pan.ControlReport():find("Whirlpool Oven Control 2027.01.01.2", 1, true) ~= nil and not pan.ControlReport():find("WPR4ABC", 1, true), "control_report, oven id shortened")
end

print("agent Update Status: " .. tostring(agent.Properties["Update Status"]) .. " / Server " .. tostring(agent.Properties["Server Version"]))
print(pass .. " checks passed")

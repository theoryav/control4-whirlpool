-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Whirlpool Cloud Agent for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  Signs in to a Whirlpool-family (Whirlpool, KitchenAid, Maytag, Consul) account, lists the Wi-Fi ovens
  on it, reads their state over the Whirlpool cloud REST API and keeps one
  live-update connection (STOMP over secure WebSocket) for all of them.

  Cloud protocol details: whirlpool-sixth-sense (MIT licence). This code is an
  independent Lua implementation. The API is unofficial.

  Oven drivers ("Whirlpool Oven") find this agent automatically.
]]

DRIVER_VERSION = "2027.01.01.2"
UPDATE_REPO = "theoryav/control4-whirlpool"

require("hub_reporter")
require("theory_updater")
OVEN_C4Z = "whirlpool_oven.c4z"
CONTROL_C4Z = "whirlpool_oven_control.c4z"

local USER_AGENT = "okhttp/3.12.0"
local BASE_URL = { US = "https://api.whrcloud.com", EU = "https://prod-api.whrcloud.eu" }
local DEFAULT_WS_URL = "wss://ws.emeaprod.aws.whrcloud.com/appliance/websocket"

-- OAuth client ids of the brand apps
local CLIENTS = {
  US = {
    KitchenAid = { "kitchenaid_android_v2", "jd15ExiJdEt8UgLWBslwkzkQkmRGCR9lVSgeaqcPmFZQc9pgxtpjmaPSw3g-aRXG" },
    Whirlpool = { "whirlpool_android_v2", "rMVCgnKKhIjoorcRa7cpckh5irsomybd4tM9Ir3QxJxQZlzgWSeWpkkxmsRg1PL-" },
    Maytag = { "maytag_android_v2", "ULTqdvvqK0O9XcSLO3nA2tJDTLFKxdaaeKrimPYdXvnLX_yUtPhxovESldBId0Tf" },
    Consul = { "consul_lar_android_v1", "xfPIj2fqhHXlK4bz2oPToDX5E0zHZ409ZLY6ZHiU3p_jh4wv_Ycg8haUhnB6yXuA" },
  },
  EU = {
    KitchenAid = { "kitchenaid_android_stg", "Dn-ukFAFoSWOnB9nVm7Y2DDj4Gs9Bocm6aOkhy0mdNGBj5RcoLkRfCXujuxpKrqF2w15sl1tI45JXwK5Zi4saw" },
    Whirlpool = { "whirlpool_emea_android_v2", "90_3TBRfXfcdCYJj6L5BThEqOBZNkEchrTPT7loqm0gBS_tyeFIIEv47mmYTZkb6" },
    Consul = { "consul_lar_android_v1", "xfPIj2fqhHXlK4bz2oPToDX5E0zHZ409ZLY6ZHiU3p_jh4wv_Ycg8haUhnB6yXuA" },
  },
}

-- appliance data models known to be ovens
local OVEN_MODELS = {
  "cooking_minerva", "cooking_vsi", "cooking_u2",
  "ddm_cooking_bio_std_tourmaline_v2", "ddm_cooking_bio_self_clean_tourmaline_v2",
  "ddm_cooking_bio_g3evo_pyro_bk_v1", "ddm_cooking_bio_self_clean_meat_probe_tourmaline_bk_v1",
  "ddm_cooking_bio_self_clean_steam_tourmaline_v2", "ddm_cooking_bi_mwo_self_clean_steam_tourmaline_v2",
  "ddm_cooking_bio_std_meat_probe_indigo_v2", "ddm_cooking_bio_std_meat_probe_indigo_bk_v2",
  "ddm_cooking_ka_trs_bio_single_v1", "ddm_cooking_whr_trs_bio_single_v1",
}

local WS_BINDING = 6001
local WS_PORT = 443
local STOMP_BEAT = 30000          -- ms, client heart-beat promised in CONNECT
local KEEPALIVE_FETCH = 300000    -- ms, REST activity keeps the event feed alive
local POLL_WHEN_DOWN = 60000      -- ms, poll ovens while the live feed is down
local BACKOFF_MIN, BACKOFF_MAX = 30, 300

local CAVITIES = { U = "OvenUpperCavity", L = "OvenLowerCavity" }

S = {
  auth = {},          -- access_token, refresh_token, expires, accountId
  ovens = {},         -- said -> { said, name, model, attrs = {}, online }
  order = {},
  linked = {},        -- oven driver device id -> "SAID:U" ("" = none chosen)
  ws = { state = "Idle", backoff = BACKOFF_MIN },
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
  print("[Whirlpool Agent] " .. table.concat(t, " "))
  if HubReporter then HubReporter.Log("debug", table.concat(t, " ")) end
end

-- Debug Mode: Off by default, and turns itself Off after 10 minutes
function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Whirlpool Agent] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[Whirlpool Agent] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[Whirlpool Agent] Debug Mode Off")
  end
end

local lastProps = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if lastProps[n] == v then return end
  lastProps[n] = v
  C4:UpdateProperty(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  Dbg("ERROR:", msg)
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
end

function SetStatus(s) SetProp("Account Status", s) end

local function JsonEncode(t)
  local ok, s = pcall(C4.JsonEncode, C4, t)
  if ok and s then return s end
  return nil
end

local function JsonDecode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, t = pcall(C4.JsonDecode, C4, s)
  if ok and type(t) == "table" then return t end
  return nil
end

local function UrlEncode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function FormEncode(t)
  local parts = {}
  for k, v in pairs(t) do parts[#parts + 1] = UrlEncode(k) .. "=" .. UrlEncode(v) end
  table.sort(parts)
  return table.concat(parts, "&")
end

local bxor = (bit and bit.bxor) or function(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function Base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    out[#out + 1] = B64:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
      .. B64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
      .. (b and B64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "=")
      .. (c and B64:sub(n % 64 + 1, n % 64 + 1) or "=")
  end
  return table.concat(out)
end

local function RandomBytes(n)
  local t = {}
  for i = 1, n do t[i] = string.char(math.random(0, 255)) end
  return table.concat(t)
end

local function Clean(s) return (tostring(s or ""):gsub("[|~,\r\n%[%]]", " ")) end

local function Region() return Prop("Cloud Region") == "Europe" and "EU" or "US" end
local function BaseUrl() return BASE_URL[Region()] end

---------------------------------------------------------------------------
-- HTTP
---------------------------------------------------------------------------
-- cb(ok, code, json, body)
function Http(method, url, body, headers, cb)
  Dbg("HTTP", method, url)
  local t = C4:url()
  t:SetOption("timeout", 30)
  t:SetOption("fail_on_error", false)
  t:OnDone(function(_, responses, errCode, errMsg)
    local r = responses and responses[#responses] or {}
    local code = tonumber(r.code) or 0
    if errCode and errCode ~= 0 and code == 0 then
      SetError(method .. " " .. url .. " failed: " .. tostring(errMsg))
      if cb then cb(false, 0, nil, nil) end
      return
    end
    Dbg("HTTP", code, (r.body or ""):sub(1, 300))
    if cb then
      local okcb, err = pcall(cb, code >= 200 and code < 300, code, JsonDecode(r.body), r.body)
      if not okcb then SetError("Handler error: " .. tostring(err)) end
    end
  end)
  if method == "GET" then t:Get(url, headers)
  else t:Post(url, body or "", headers) end
end

local function AuthHeaders()
  return {
    ["Authorization"] = "Bearer " .. tostring(S.auth.access_token),
    ["Content-Type"] = "application/json",
    ["User-Agent"] = USER_AGENT,
    ["Pragma"] = "no-cache",
    ["Cache-Control"] = "no-cache",
  }
end

-- Authenticated call: refreshes the token first if needed and retries once on 401.
function Api(method, path, body, cb, extraHeaders, retried)
  EnsureToken(function(ok)
    if not ok then if cb then cb(false, 401) end return end
    local h = AuthHeaders()
    for k, v in pairs(extraHeaders or {}) do h[k] = v end
    Http(method, BaseUrl() .. path, body and JsonEncode(body) or nil, h, function(ok2, code, j, raw)
      if code == 401 and not retried then
        S.auth.expires = 0
        Api(method, path, body, cb, extraHeaders, true)
        return
      end
      if cb then cb(ok2, code, j, raw) end
    end)
  end)
end

---------------------------------------------------------------------------
-- sign-in (OAuth password grant, then refresh tokens)
---------------------------------------------------------------------------
local function Client()
  local r = CLIENTS[Region()] or CLIENTS.US
  return r[Prop("Brand")] or r.KitchenAid
end

local function SaveAuth()
  C4:PersistSetValue("Auth", JsonEncode({
    refresh_token = S.auth.refresh_token or "", accountId = S.auth.accountId or "",
    email = Prop("Email"), region = Region(), brand = Prop("Brand"),
  }) or "")
  pcall(C4.SetVariable, C4, "SIGNED_IN", S.auth.refresh_token and "1" or "0")
end

local tokenWaiters = nil

function HaveCredentials() return Prop("Email") ~= "" and Prop("Password") ~= "" end

-- network not up yet (e.g. just after a reboot), Whirlpool busy or down: not a sign-in problem
local function Transient(code) return code == 0 or code == 429 or (code or 0) >= 500 end

local retry = { timer = nil, wait = 15 }
-- try sign-in and the oven list again later, keeping the saved token
function ScheduleRetry(why)
  if retry.timer then return end
  local wait = retry.wait
  retry.wait = math.min(retry.wait * 2, 300)
  SetStatus((why or "Cloud not reachable") .. " - retrying in " .. wait .. "s")
  retry.timer = C4:SetTimer(wait * 1000, function()
    retry.timer = nil
    EnsureToken(function(ok) if ok then LoadOvens() end end)
  end)
end

local function RetryDone()
  retry.wait = 15
  if retry.timer then retry.timer:Cancel(); retry.timer = nil end
end

-- cb(ok) once a valid access token is available
function EnsureToken(cb)
  if S.auth.access_token and (S.auth.expires or 0) > os.time() + 60 then cb(true); return end
  if tokenWaiters then tokenWaiters[#tokenWaiters + 1] = cb; return end
  tokenWaiters = { cb }
  local function done(ok)
    local w = tokenWaiters
    tokenWaiters = nil
    for _, f in ipairs(w) do pcall(f, ok) end
  end
  local client = Client()
  local function grant(form, onFail)
    form.client_id, form.client_secret = client[1], client[2]
    Http("POST", BaseUrl() .. "/oauth/token", FormEncode(form), {
      ["Content-Type"] = "application/x-www-form-urlencoded", ["User-Agent"] = USER_AGENT,
    }, function(ok, code, j)
      if ok and j and j.access_token then
        S.auth.access_token = j.access_token
        S.auth.refresh_token = j.refresh_token or S.auth.refresh_token
        S.auth.expires = os.time() + (tonumber(j.expires_in) or 3600)
        if j.accountId and tostring(j.accountId) ~= "" then S.auth.accountId = tostring(j.accountId) end
        SaveAuth()
        SetStatus("Signed in")
        done(true)
      elseif Transient(code) then
        Dbg("Token request failed with HTTP", code)
        done(false)
        ScheduleRetry(code == 0 and "Cloud not reachable" or ("Cloud busy (HTTP " .. tostring(code) .. ")"))
      elseif code == 423 then
        S.authRejected = true
        SetStatus("Account is locked by Whirlpool - sign in to the " .. Prop("Brand") .. " app to unlock it")
        C4:FireEvent("Sign-In Failed")
        done(false)
      else
        onFail(code)
      end
    end)
  end
  local function passwordGrant()
    if Prop("Email") == "" or Prop("Password") == "" then
      SetStatus("Enter the " .. Prop("Brand") .. " app email and password, then run Sign In")
      done(false)
      return
    end
    grant({ grant_type = "password", username = Prop("Email"), password = Prop("Password") }, function(code)
      S.auth = {}
      SaveAuth()
      if code == 400 or code == 401 then S.authRejected = true end
      SetStatus((code == 400 or code == 401) and "Email or password was not accepted"
        or ("Sign-in failed (HTTP " .. tostring(code) .. ")"))
      C4:FireEvent("Sign-In Failed")
      done(false)
    end)
  end
  if S.auth.refresh_token and S.auth.refresh_token ~= "" then
    -- refresh token rejected (expired or revoked): sign in again with the password
    grant({ grant_type = "refresh_token", refresh_token = S.auth.refresh_token }, function() passwordGrant() end)
  else
    passwordGrant()
  end
end

function SignIn()
  S.authRejected, S.signedOut = nil, nil
  RetryDone()
  StopSocket()
  S.auth = {}
  SetStatus("Signing in...")
  EnsureToken(function(ok) if ok then LoadOvens() end end)
end

function SignOut()
  S.signedOut = true
  StopSocket()
  S.auth, S.ovens, S.order = {}, {}, {}
  SaveAuth()
  SetStatus("Signed out")
  SetProp("Ovens Found", "None")
  CallOvens()
end

---------------------------------------------------------------------------
-- oven list and state
---------------------------------------------------------------------------
local function IsOvenModel(dm)
  dm = tostring(dm or ""):lower()
  for _, m in ipairs(OVEN_MODELS) do
    if dm:find(m, 1, true) then return true end
  end
  return false
end

local function CookingCandidate(a)
  local dm = tostring(a.DATA_MODEL_KEY or ""):lower()
  return dm:find("cooking", 1, true) ~= nil or tostring(a.CATEGORY_NAME or ""):lower():find("cook", 1, true) ~= nil
end

function LoadOvens()
  local function withAccount(cb)
    if S.auth.accountId then cb(S.auth.accountId); return end
    Api("GET", "/api/v1/getUserDetails", nil, function(ok, code, j)
      if ok and j and j.accountId then
        S.auth.accountId = tostring(j.accountId)
        SaveAuth()
        cb(S.auth.accountId)
      else
        SetError("Could not read the account id (HTTP " .. tostring(code) .. ")")
        if code ~= 401 then ScheduleRetry("Could not read the account") end
      end
    end)
  end
  withAccount(function(accountId)
    local found, pending, ownedOk = {}, 2, false
    local function add(a)
      if type(a) == "table" and a.SAID and (IsOvenModel(a.DATA_MODEL_KEY) or CookingCandidate(a)) then
        found[#found + 1] = a
      end
    end
    local function finish()
      pending = pending - 1
      if pending == 0 then
        if ownedOk then
          RetryDone()
          ApplyOvenList(found)
        else
          ScheduleRetry("Could not read the oven list")
        end
      end
    end
    Api("GET", "/api/v3/appliance/all/account/" .. accountId, nil, function(ok, code, j)
      if ok and j then
        ownedOk = true
        local locations = j[accountId] or j[tonumber(accountId) or ""] or {}
        for _, loc in pairs(locations) do
          if type(loc) == "table" then
            for _, a in ipairs(loc.legacyAppliance or {}) do add(a) end
            for _, a in ipairs(loc.tsAppliance or {}) do add(a) end
          end
        end
      else
        SetError("Could not read appliances (HTTP " .. tostring(code) .. ")")
      end
      finish()
    end)
    Api("GET", "/api/v1/share-accounts/appliances", nil, function(ok, code, j)
      if ok and j then
        for _, loc in ipairs(j.sharedAppliances or {}) do
          for _, a in ipairs(type(loc) == "table" and loc.appliances or {}) do add(a) end
        end
      end
      finish()
    end, { ["WP-CLIENT-BRAND"] = Prop("Brand") })
  end)
end

function ApplyOvenList(list)
  local seen, order = {}, {}
  for _, a in ipairs(list) do
    local said = tostring(a.SAID)
    if not seen[said] then
      seen[said] = true
      local o = S.ovens[said] or { said = said, attrs = {}, known = IsOvenModel(a.DATA_MODEL_KEY) }
      o.name = (a.APPLIANCE_NAME and a.APPLIANCE_NAME ~= "") and tostring(a.APPLIANCE_NAME) or said
      o.model = tostring(a.MODEL_NO or "")
      o.dataModel = tostring(a.DATA_MODEL_KEY or "")
      o.listing = a
      S.ovens[said] = o
      order[#order + 1] = said
    end
  end
  for said in pairs(S.ovens) do if not seen[said] then S.ovens[said] = nil end end
  S.order = order
  -- read every oven; cooking appliances outside the known list stay only if they have oven cavities
  local left = #order
  if left == 0 then FinishOvenList() end
  for _, said in ipairs(order) do
    FetchOven(said, function()
      left = left - 1
      if left == 0 then FinishOvenList() end
    end)
  end
end

function FinishOvenList()
  local order, names = {}, {}
  for _, said in ipairs(S.order) do
    local o = S.ovens[said]
    if o and (o.known or o.attrs[CAVITIES.U .. "_OpStatusState"] ~= nil) then
      order[#order + 1] = said
      names[#names + 1] = o.name .. (o.model ~= "" and (" (" .. o.model .. ")") or "")
    else
      S.ovens[said] = nil
    end
  end
  S.order = order
  S.listLoaded = true
  SetProp("Ovens Found", #names > 0 and table.concat(names, ", ") or "None on this account")
  CallOvens()
  if #order > 0 then StartSocket() end
end

-- Attribute Log: prints every oven attribute change to the Lua output, to learn codes the
-- library does not document (cook modes, cook time, probe) by using the oven's own panel.
local function AttrLogOn() return Prop("Attribute Log") == "On" end
function SetAttr(o, k, v)
  local old = o.attrs[k]
  o.attrs[k] = v
  if AttrLogOn() and old ~= v then
    print(string.format("[Whirlpool] %s %s: %s -> %s", o.name or o.said, k, tostring(old), tostring(v)))
  end
end

function LogAllAttributes()
  for _, said in ipairs(S.order) do
    local o = S.ovens[said]
    local keys = {}
    for k in pairs(o.attrs) do keys[#keys + 1] = k end
    table.sort(keys)
    print(string.format("[Whirlpool] ---- %s (%s), %d attributes ----", o.name or said, said, #keys))
    print("[Whirlpool] listing: " .. tostring(JsonEncode(o.listing or {})))
    print("[Whirlpool] details: " .. tostring(JsonEncode(o.details or {})))
    for _, k in ipairs(keys) do print(string.format("[Whirlpool] %s = %s", k, o.attrs[k])) end
  end
  if not S.order[1] then print("[Whirlpool] no ovens loaded") end
end

function FetchOven(said, cb)
  Api("GET", "/api/v1/appliance/" .. said, nil, function(ok, code, j)
    local o = S.ovens[said]
    if ok and o and j and type(j.attributes) == "table" then
      local extra = {}
      for k, v in pairs(j) do if k ~= "attributes" then extra[k] = v end end
      o.details = extra
      for k, v in pairs(j.attributes) do
        if type(v) == "table" then SetAttr(o, k, v.value ~= nil and tostring(v.value) or nil) end
      end
      SendStatus(o)
    elseif not ok then
      Dbg("Fetch failed", said, code)
    end
    if cb then cb(ok) end
  end)
end

-- fetch every oven, then cb()
function FetchLinkedAll(cb)
  local left = #S.order
  if left == 0 then cb(); return end
  for _, said in ipairs(S.order) do
    FetchOven(said, function() left = left - 1; if left == 0 then cb() end end)
  end
end

function FetchLinked()
  local want = {}
  for _, key in pairs(S.linked) do
    local said = key:match("^(.-):")
    if said and S.ovens[said] then want[said] = true end
  end
  for said in pairs(want) do FetchOven(said) end
  return next(want) ~= nil
end

---------------------------------------------------------------------------
-- live updates: STOMP over WebSocket (one connection for all ovens)
---------------------------------------------------------------------------
local function SetWs(state)
  S.ws.state = state
  SetProp("Live Updates", state)
end

local function KillWsTimers()
  for _, k in ipairs({ "beatTimer", "retryTimer", "watchTimer" }) do
    if S.ws[k] then pcall(function() S.ws[k]:Cancel() end); S.ws[k] = nil end
  end
end

function StopSocket()
  KillWsTimers()
  S.ws.want = false
  if S.ws.netUp then pcall(C4.NetDisconnect, C4, WS_BINDING, WS_PORT) end
  S.ws.netUp, S.ws.open, S.ws.stomp = false, false, false
  SetWs("Idle")
end

function ScheduleWsRetry(why)
  KillWsTimers()
  if S.ws.netUp then pcall(C4.NetDisconnect, C4, WS_BINDING, WS_PORT) end
  S.ws.netUp, S.ws.open, S.ws.stomp = false, false, false
  if not S.ws.want then return end
  local wait = S.ws.backoff or BACKOFF_MIN
  S.ws.backoff = math.min(wait * 2, BACKOFF_MAX)
  SetWs((why or "Disconnected") .. " - retrying in " .. wait .. "s (polling meanwhile)")
  S.ws.retryTimer = C4:SetTimer(wait * 1000, function() S.ws.retryTimer = nil; StartSocket() end)
end

function StartSocket()
  if #S.order == 0 then return end
  KillWsTimers()
  S.ws.want = true
  SetWs("Requesting live update address")
  Api("GET", "/api/v1/client_auth/webSocketUrl", nil, function(ok, code, j, raw)
    if not ok and (code == 0 or code >= 500) then ScheduleWsRetry("Cloud not reachable"); return end
    local url = (ok and j and j.url) or DEFAULT_WS_URL
    local host, path = tostring(url):match("^wss://([^/:]+)[^/]*(/.*)$")
    if not host then ScheduleWsRetry("Bad live update address"); return end
    S.ws.host, S.ws.path = host, path
    OpenSocket()
  end)
end

function OpenSocket()
  S.ws.rx, S.ws.text, S.ws.netUp, S.ws.open, S.ws.stomp = "", "", false, false, false
  SetWs("Connecting to " .. S.ws.host)
  pcall(C4.NetDisconnect, C4, WS_BINDING, WS_PORT)
  C4:CreateNetworkConnection(WS_BINDING, S.ws.host, "SSL")
  C4:NetPortOptions(WS_BINDING, WS_PORT, "SSL", {
    AUTO_CONNECT = false, MONITOR_CONNECTION = false, KEEP_CONNECTION = false,
    KEEP_ALIVE = true, DELIMITER = "", SUPPRESS_CONNECTION_EVENTS = true,
  })
  C4:NetConnect(WS_BINDING, WS_PORT)
  S.ws.watchTimer = C4:SetTimer(30000, function()
    S.ws.watchTimer = nil
    if not S.ws.stomp then ScheduleWsRetry("Connection timed out") end
  end)
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
  if idBinding ~= WS_BINDING then return end
  Dbg("Net", idBinding, nPort, strStatus)
  if strStatus == "ONLINE" then
    if S.ws.netUp then return end
    S.ws.netUp = true
    S.ws.key = Base64(RandomBytes(16))
    C4:SendToNetwork(WS_BINDING, WS_PORT, table.concat({
      "GET " .. S.ws.path .. " HTTP/1.1",
      "Host: " .. S.ws.host,
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: " .. S.ws.key,
      "Sec-WebSocket-Version: 13",
      "User-Agent: " .. USER_AGENT,
    }, "\r\n") .. "\r\n\r\n")
  else
    local was = S.ws.netUp
    S.ws.netUp = false
    if S.ws.want and was then ScheduleWsRetry("Connection closed") end
  end
end

function WsFrame(payload, opcode)
  local len = #payload
  local hdr
  if len < 126 then
    hdr = string.char(0x80 + opcode, 0x80 + len)
  elseif len < 65536 then
    hdr = string.char(0x80 + opcode, 0x80 + 126, math.floor(len / 256), len % 256)
  else
    local b, n = {}, len
    for i = 8, 1, -1 do b[i] = n % 256; n = math.floor(n / 256) end
    hdr = string.char(0x80 + opcode, 0x80 + 127, unpack(b))
  end
  local mask = RandomBytes(4)
  local m = { mask:byte(1, 4) }
  local out = {}
  for i = 1, len do out[i] = string.char(bxor(payload:byte(i), m[(i - 1) % 4 + 1])) end
  return hdr .. mask .. table.concat(out)
end

local function SendStomp(frame)
  Dbg("STOMP >", (frame:gsub("wcloudtoken:[^\n]+", "wcloudtoken:***")):sub(1, 120))
  C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(frame .. "\n\n\0", 1))
end

function ReceivedFromNetwork(idBinding, nPort, strData)
  if idBinding ~= WS_BINDING then return end
  S.ws.rx = (S.ws.rx or "") .. strData
  if not S.ws.open then
    local e = S.ws.rx:find("\r\n\r\n", 1, true)
    if not e then return end
    local head = S.ws.rx:sub(1, e - 1)
    S.ws.rx = S.ws.rx:sub(e + 4)
    local status = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
    if status ~= 101 then
      Dbg("Handshake rejected:", head)
      ScheduleWsRetry("Cloud rejected connection (HTTP " .. tostring(status) .. ")")
      return
    end
    S.ws.open = true
    SetWs("Signing in")
    SendStomp("CONNECT\naccept-version:1.1,1.2\nheart-beat:" .. STOMP_BEAT .. ",0\nwcloudtoken:" .. tostring(S.auth.access_token))
  end
  ParseFrames()
end

function ParseFrames()
  while true do
    local d = S.ws.rx
    if #d < 2 then return end
    local b1, b2 = d:byte(1, 2)
    local opcode = b1 % 16
    local masked = b2 >= 128
    local len = b2 % 128
    local pos = 3
    if len == 126 then
      if #d < 4 then return end
      len = d:byte(3) * 256 + d:byte(4); pos = 5
    elseif len == 127 then
      if #d < 10 then return end
      len = 0
      for i = 3, 10 do len = len * 256 + d:byte(i) end
      pos = 11
    end
    local mask
    if masked then
      if #d < pos + 3 then return end
      mask = { d:byte(pos, pos + 3) }; pos = pos + 4
    end
    if #d < pos + len - 1 then return end
    local payload = d:sub(pos, pos + len - 1)
    S.ws.rx = d:sub(pos + len)
    if mask then
      local t = {}
      for i = 1, #payload do t[i] = string.char(bxor(payload:byte(i), mask[(i - 1) % 4 + 1])) end
      payload = table.concat(t)
    end
    if opcode == 0 or opcode == 1 or opcode == 2 then
      S.ws.text = (S.ws.text or "") .. payload
      ParseStomp()
    elseif opcode == 8 then
      local codeNum = #payload >= 2 and (payload:byte(1) * 256 + payload:byte(2)) or 0
      if codeNum == 3000 then S.auth.expires = 0 end   -- token rejected: refresh before reconnecting
      ScheduleWsRetry("Cloud closed connection (" .. codeNum .. ")")
      return
    elseif opcode == 9 then
      C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(payload, 10))
    end
  end
end

-- STOMP frames end with a NUL byte; bare newlines are heart-beats
function ParseStomp()
  while true do
    local t = S.ws.text:gsub("^[\r\n]+", "")
    S.ws.text = t
    local z = t:find("\0", 1, true)
    if not z then return end
    local frame = t:sub(1, z - 1)
    S.ws.text = t:sub(z + 1)
    HandleStomp(frame)
  end
end

function HandleStomp(frame)
  local command = frame:match("^([A-Z]+)")
  Dbg("STOMP <", frame:sub(1, 300))
  if frame:find("Token Invalid", 1, true) then
    S.auth.expires = 0
    ScheduleWsRetry("Token rejected")
    return
  end
  if command == "CONNECTED" then
    S.ws.stomp = true
    S.ws.backoff = BACKOFF_MIN
    if S.ws.watchTimer then S.ws.watchTimer:Cancel(); S.ws.watchTimer = nil end
    for i, said in ipairs(S.order) do
      SendStomp("SUBSCRIBE\nid:sub-" .. i .. "\ndestination:/topic/" .. said .. "\nack:auto")
    end
    SetWs("Connected (" .. #S.order .. (#S.order == 1 and " oven)" or " ovens)"))
    S.ws.beatTimer = C4:SetTimer(STOMP_BEAT - 5000, function()
      C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame("\n", 1))
    end, true)
    -- read everything once now that live updates are flowing
    for _, said in ipairs(S.order) do FetchOven(said) end
  elseif command == "MESSAGE" then
    local body = frame:match("\n\n(.*)$")
    local m = JsonDecode(body)
    if m and m.said and type(m.attributeMap) == "table" then
      local o = S.ovens[tostring(m.said)]
      if o then
        for k, v in pairs(m.attributeMap) do SetAttr(o, k, tostring(v)) end
        SendStatus(o)
      end
    end
  elseif command == "ERROR" then
    ScheduleWsRetry("Cloud reported an error")
  end
end

---------------------------------------------------------------------------
-- status to oven drivers
---------------------------------------------------------------------------
local function A(o, cav, name) return o.attrs[CAVITIES[cav] .. "_" .. name] end

function SendStatus(o)
  local p = {
    SAID = o.said, NAME = Clean(o.name), MODEL = o.model or "",
    ONLINE = (o.attrs.Online == "1") and "1" or (o.attrs.Online == "0" and "0" or ""),
    LIVE = S.ws.stomp and "1" or "0",
    CONTROL_LOCK = o.attrs.Sys_OperationSetControlLock or "",
    SABBATH = o.attrs.Sys_OperationSetSabbathModeEnabled or "",
    REMOTE = o.attrs.XCat_RemoteSetRemoteControlEnable or "",
  }
  for cav in pairs(CAVITIES) do
    p[cav .. "_STATE"] = A(o, cav, "OpStatusState") or ""
    p[cav .. "_MODE"] = A(o, cav, "CycleSetCommonMode") or ""
    p[cav .. "_TEMP"] = A(o, cav, "DisplStatusDisplayTemp") or ""
    p[cav .. "_TARGET"] = A(o, cav, "CycleSetTargetTemp") or ""
    p[cav .. "_LIGHT"] = A(o, cav, "DisplaySetLightOn") or ""
    p[cav .. "_DOOR"] = A(o, cav, "OpStatusDoorOpen") or ""
    p[cav .. "_ELAPSED"] = A(o, cav, "TimeStatusCycleTimeElapsed") or ""
    p[cav .. "_FOOD"] = A(o, cav, "CycleSetConvectBakeFood") or ""
    p[cav .. "_EASY"] = A(o, cav, "CycleSetEasyConvectFood") or ""
    p[cav .. "_PROOF"] = A(o, cav, "CycleSetBreadProof") or ""
    p[cav .. "_PROBE_IN"] = A(o, cav, "AlertStatusMeatProbePluggedIn") or ""
    p[cav .. "_PROBE_TARGET"] = A(o, cav, "CycleSetMeatProbeTargetTemp") or ""
    p[cav .. "_PROBE_TEMP"] = A(o, cav, "OpStatusMeatProbeRawTemp") or ""
    p[cav .. "_PROBE_DISPLAY"] = A(o, cav, "DisplStatusMeatProbeDisplayTemp") or ""
    p[cav .. "_COOKTIME_SET"] = A(o, cav, "TimeSetCookTimeSet") or ""
    p[cav .. "_COOKTIME_LEFT"] = A(o, cav, "TimeStatusCookTimeRemaining") or ""
    p[cav .. "_COOKTIME_STATE"] = A(o, cav, "OpStatusCookTimeState") or ""
    p[cav .. "_CUSTOM"] = A(o, cav, "CustomCycleSetId") or ""
  end
  for dev, key in pairs(S.linked) do
    if key:match("^(.-):") == o.said then C4:SendToDevice(dev, "WH_STATUS", p, true) end
  end
end

---------------------------------------------------------------------------
-- commands from oven drivers
---------------------------------------------------------------------------
local OPERATION = { CANCEL = "1", START = "2" }

function SendAttributes(o, attrs, dev, what)
  Api("POST", "/api/v1/appliance/command", { body = attrs, header = { said = o.said, command = "setAttributes" } },
    function(ok, code, j, raw)
      if ok then
        -- show the change straight away; the live feed confirms it
        for k, v in pairs(attrs) do
          if not k:find("OpSetOperations", 1, true) then o.attrs[k] = v end
        end
        SendStatus(o)
        if not S.ws.stomp then C4:SetTimer(3000, function() FetchOven(o.said) end) end
      else
        local msg = (what or "Command") .. " was not accepted by the oven (HTTP " .. tostring(code) .. ")"
          .. (code == 400 and " - check that Remote Enable is on at the oven" or "")
        SetError(msg .. " " .. tostring(raw or ""):sub(1, 200))
        if dev then C4:SendToDevice(dev, "WH_ERROR", { MESSAGE = msg }, true) end
        FetchOven(o.said)
      end
    end)
end

function OvenCommand(o, cav, action, p, dev)
  local prefix = CAVITIES[cav]
  if not prefix then return "Unknown oven cavity" end
  if action == "COOK" then
    local mode, temp = tonumber(p.MODE), tonumber(p.TEMP_C10)
    if not mode or not temp then return "Cook needs a mode and temperature" end
    SendAttributes(o, {
      [prefix .. "_CycleSetCommonMode"] = tostring(mode),
      [prefix .. "_CycleSetTargetTemp"] = tostring(math.floor(temp + 0.5)),
      [prefix .. "_OpSetOperations"] = OPERATION.START,
    }, dev, "Start cooking")
  elseif action == "SET" then
    -- generic: ATTRS = "CycleSetCommonMode=2;CycleSetTargetTemp=1766;..." for this cavity only.
    -- START = "1" adds OpSetOperations = start. Lets the oven driver describe modes the library does not know.
    local attrs, n = {}, 0
    for k, v in tostring(p.ATTRS or ""):gmatch("([%a]+)=([%w%.%-]*)") do
      attrs[prefix .. "_" .. k] = v
      n = n + 1
    end
    if p.START == "1" then attrs[prefix .. "_OpSetOperations"] = OPERATION.START; n = n + 1 end
    if n == 0 then return "Nothing to set" end
    SendAttributes(o, attrs, dev, p.WHAT or "Command")
  elseif action == "SYS" then
    -- oven-wide attributes (no cavity prefix), e.g. Sys_OperationSetSabbathModeEnabled
    local attrs, n = {}, 0
    for k, v in tostring(p.ATTRS or ""):gmatch("(Sys_[%a]+)=([%w%.%-]*)") do attrs[k] = v; n = n + 1 end
    if n == 0 then return "Nothing to set" end
    SendAttributes(o, attrs, dev, p.WHAT or "Command")
  elseif action == "STOP" then
    SendAttributes(o, { [prefix .. "_OpSetOperations"] = OPERATION.CANCEL }, dev, "Turn off")
  elseif action == "LIGHT" then
    SendAttributes(o, { [prefix .. "_DisplaySetLightOn"] = (p.VALUE == "1") and "1" or "0" }, dev, "Oven light")
  elseif action == "REFRESH" then
    FetchOven(o.said)
  else
    return "Unknown action " .. tostring(action)
  end
end

---------------------------------------------------------------------------
-- oven driver discovery
---------------------------------------------------------------------------
function OvenDriverIds()
  local ids = {}
  for _, file in ipairs({ OVEN_C4Z, CONTROL_C4Z }) do
    local ok, devs = pcall(C4.GetDevicesByC4iName, C4, file)
    if ok and type(devs) == "table" then
      for k in pairs(devs) do
        local id = tonumber(k)
        if id then ids[#ids + 1] = id end
      end
    end
  end
  return ids
end

-- one entry per cavity: "Name - Upper Oven [SAID:U]"
function OvenListText()
  local items = {}
  for _, said in ipairs(S.order) do
    local o = S.ovens[said]
    if o then
      local lower = o.attrs[CAVITIES.L .. "_OpStatusState"]
      local double = lower ~= nil and lower ~= "" and lower ~= "4"
      items[#items + 1] = Clean(o.name) .. (double and " - Upper Oven" or "") .. " [" .. said .. ":U]"
      if double then items[#items + 1] = Clean(o.name) .. " - Lower Oven [" .. said .. ":L]" end
    end
  end
  return table.concat(items, "|")
end

-- LOADED = 0 while the agent is still signing in or reading the ovens, so the oven
-- drivers keep their last state instead of showing an empty list.
-- LINKED = 0 asks an oven driver to say hello again (the agent was reloaded).
function ListLoaded()
  if S.listLoaded == true or S.signedOut or S.authRejected then return true end
  return not S.auth.refresh_token and not HaveCredentials()
end

function SendList(dev)
  C4:SendToDevice(dev, "WH_OVEN_LIST", {
    ITEMS = OvenListText(), SIGNED_IN = S.auth.refresh_token and "1" or "0",
    BRIDGE = tostring(C4:GetDeviceID()),
    LOADED = ListLoaded() and "1" or "0", LINKED = S.linked[dev] and "1" or "0",
  }, true)
end

function CallOvens()
  for _, dev in ipairs(OvenDriverIds()) do
    SendList(dev)
    local said = (S.linked[dev] or ""):match("^(.-):")
    if said and S.ovens[said] then SendStatus(S.ovens[said]) end
  end
  UpdateLinked()
end

function UpdateLinked()
  local t = {}
  for dev, key in pairs(S.linked) do
    local said, cav = key:match("^(.-):(%a)$")
    local o = said and S.ovens[said]
    t[#t + 1] = (o and (o.name .. (cav == "L" and " lower" or "")) or (key ~= "" and key or "none")) .. " (device " .. dev .. ")"
  end
  table.sort(t)
  SetProp("Linked Ovens", #t > 0 and table.concat(t, ", ") or "None")
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "SignIn" then SignIn()
    elseif a == "Refresh" then LoadOvens()
    elseif a == "Reconnect" then StopSocket(); S.ws.backoff = BACKOFF_MIN; StartSocket()
    elseif a == "SignOut" then SignOut()
    elseif a == "LogAttributes" then
      FetchLinkedAll(function() LogAllAttributes() end)
    end
    return
  end
  local dev = tonumber(tParams.DEVICE)
  if strCommand == "WH_HELLO" then
    if dev then
      S.linked[dev] = tParams.OVEN or ""
      SendList(dev)
      local said = (tParams.OVEN or ""):match("^(.-):")
      if said and S.ovens[said] then SendStatus(S.ovens[said]) end
      UpdateLinked()
    end
  elseif strCommand == "WH_BYE" then
    if dev then S.linked[dev] = nil; UpdateLinked() end
  elseif strCommand == "WH_COMMAND" then
    local said, cav = tostring(tParams.OVEN or ""):match("^(.-):(%a)$")
    local o = said and S.ovens[said]
    local err
    if not S.auth.refresh_token then err = "Not signed in on the Whirlpool Cloud Agent"
    elseif not o then err = "Oven not found on the account"
    else err = OvenCommand(o, cav, tParams.ACTION, tParams, dev) end
    if err then
      Dbg("Command failed:", err)
      if dev then C4:SendToDevice(dev, "WH_ERROR", { MESSAGE = err }, true) end
    end
  end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Email" or strProperty == "Cloud Region" or strProperty == "Brand" then
    if S.auth.refresh_token then
      SignOut()
      SetStatus(strProperty .. " changed - run Sign In")
    end
  elseif strProperty == "Password" then
    S.authRejected = nil
    if v ~= "" and not S.auth.refresh_token then SignIn() end
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  math.randomseed(os.time() + (C4:GetDeviceID() or 0))
  C4:AddVariable("SIGNED_IN", "0", "BOOL", true, false)
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  lastProps["Debug Mode"] = nil
  SetProp("Ovens Found", "None")
  SetProp("Linked Ovens", "None")
  SetWs("Idle")
  local raw = C4:PersistGetValue("Auth")
  local saved = type(raw) == "table" and raw or JsonDecode(raw or "")
  if saved and saved.refresh_token and saved.refresh_token ~= "" and saved.email == Prop("Email")
      and saved.region == Region() and saved.brand == Prop("Brand") then
    S.auth = { refresh_token = saved.refresh_token, accountId = saved.accountId ~= "" and saved.accountId or nil }
    SetStatus("Signing in...")
    C4:SetTimer(10000, function() EnsureToken(function(ok) if ok then LoadOvens() end end) end)
  elseif HaveCredentials() then
    -- no usable saved token (lost, or saved by an older version): sign in with the stored password
    S.auth = {}
    SetStatus("Signing in...")
    C4:SetTimer(10000, function() EnsureToken(function(ok) if ok then LoadOvens() end end) end)
  else
    SetStatus("Not signed in - enter email and password, then run Sign In")
  end
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  C4:SetTimer(3000, function() CallOvens() end)
  -- pick up newly added oven drivers
  C4:SetTimer(300000, function() CallOvens() end, true)
  -- REST activity keeps Whirlpool's event feed alive; poll faster while it is down
  C4:SetTimer(KEEPALIVE_FETCH, function()
    if S.ws.stomp and S.order[1] then FetchOven(S.order[1]) end
  end, true)
  C4:SetTimer(POLL_WHEN_DOWN, function()
    if S.auth.refresh_token and not S.ws.stomp then FetchLinked() end
  end, true)
  C4:SetTimer(6 * 3600000, function() if S.auth.refresh_token then LoadOvens() end end, true)
  -- watchdog: signed in but the oven list or live updates never came up
  C4:SetTimer(120000, function()
    if retry.timer or tokenWaiters then return end
    if not S.auth.refresh_token then
      -- credentials entered but never signed in (or sign-in was lost): try again, unless they were rejected
      if HaveCredentials() and not S.authRejected and not S.signedOut then
        EnsureToken(function(ok) if ok then LoadOvens() end end)
      end
      return
    end
    if #S.order == 0 and S.listLoaded ~= true then
      EnsureToken(function(ok) if ok then LoadOvens() end end)
    elseif #S.order > 0 and not S.ws.want then
      StartSocket()
    end
  end, true)
  HubSetup()
end

---------------------------------------------------------------------------
-- Driver Hub (read-only reports for Claude) and GitHub updates
---------------------------------------------------------------------------
-- identifiers are shortened to their last 4 characters in anything sent to the hub
local SECRET_KEYS = { said = true, serial = true, device_id = true, mac_address = true, location_id = true,
  appliance_id = true, appliance_master_id = true, _id = true, applianceid = true, email = true }
local function Short(v) v = tostring(v or ""); return #v > 4 and ("..." .. v:sub(-4)) or v end
local function IsSecretKey(k)
  local l = tostring(k):lower()
  return SECRET_KEYS[l] or l:find("serial", 1, true) or l:find("mac", 1, true) or l:find("said", 1, true) or false
end
local function MaskTable(t)
  local out = {}
  for k, v in pairs(t or {}) do
    if type(v) == "table" then out[k] = MaskTable(v) elseif IsSecretKey(k) then out[k] = Short(v) else out[k] = v end
  end
  return out
end

function StatusReport()
  local lines = {
    "Whirlpool Cloud Agent " .. DRIVER_VERSION,
    "Brand: " .. Prop("Brand") .. "   Region: " .. Prop("Cloud Region"),
    "Account Status: " .. Prop("Account Status"),
    "Signed in: " .. (S.auth.refresh_token and "yes" or "no") .. ", access token " ..
      ((S.auth.access_token and (S.auth.expires or 0) > os.time()) and "valid" or "not held"),
    "Ovens Found: " .. Prop("Ovens Found"),
    "Live Updates: " .. Prop("Live Updates"),
    "Linked Ovens: " .. Prop("Linked Ovens"),
    "Last Error: " .. Prop("Last Error"),
  }
  for _, said in ipairs(S.order) do
    local o = S.ovens[said]
    if o then
      lines[#lines + 1] = string.format("Oven %s (%s), model %s, data model %s, online %s, %d attributes",
        o.name or "?", Short(said), o.model or "?", o.dataModel or "?", tostring(o.attrs.Online), (function()
          local n = 0; for _ in pairs(o.attrs) do n = n + 1 end; return n end)())
    end
  end
  return table.concat(lines, "\n")
end

function AttributeReport()
  local out = {}
  for _, said in ipairs(S.order) do
    local o = S.ovens[said]
    local keys = {}
    for k in pairs(o.attrs) do keys[#keys + 1] = k end
    table.sort(keys)
    out[#out + 1] = string.format("---- %s (%s), %d attributes ----", o.name or "?", Short(said), #keys)
    out[#out + 1] = "listing: " .. tostring(JsonEncode(MaskTable(o.listing or {})))
    for _, k in ipairs(keys) do
      out[#out + 1] = k .. " = " .. (IsSecretKey(k) and Short(o.attrs[k]) or tostring(o.attrs[k]))
    end
  end
  if #out == 0 then out[1] = "No ovens loaded" end
  return table.concat(out, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Whirlpool Cloud Agent",
    version = DRIVER_VERSION,
    actions = {
      { id = "status_report", label = "Status Report", readonly = true,
        description = "Sign-in, oven list, live updates and last error (no passwords or tokens)",
        run = function() return StatusReport() end },
      { id = "oven_attributes", label = "Oven Attributes", readonly = true,
        description = "Reads every oven from the cloud and lists its raw attributes (identifiers shortened)",
        run = function(_, ctx)
          FetchLinkedAll(function() HubReporter.ActionResult(ctx, AttributeReport(), true) end)
          return nil
        end },
    },
    state = function()
      local linked = 0
      for _ in pairs(S.linked) do linked = linked + 1 end
      return { signed_in = S.auth.refresh_token ~= nil, ovens = #S.order, live_updates = Prop("Live Updates"),
        linked_ovens = linked, account_status = Prop("Account Status") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  StopSocket()
end

-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  theory_updater.lua - GitHub updater add-on for THEORY Control4 drivers.
  Version 1.3.0. Self-contained. Written from scratch for THEORY.

  WHAT IT DOES
  - Reads releases.json from the driver family's GitHub repo.
  - Shows Current Version and Server Version (latest STABLE) as separate properties.
    Current Version also shows the installed version's status from releases.json,
    e.g. "2026.12.30.1 (beta)". The status is read again at every check, so a beta
    later marked stable shows as stable, and a withdrawn one as withdrawn. The last
    known status is kept across restarts; before the first check (or for a build
    that isn't in releases.json) only the number is shown.
  - Fills an "Available Versions" dropdown with every version newer than the one
    installed, whatever its status, e.g. "1.16.0 (beta)". "Install Selected Version"
    installs it straight away (no waiting).
  - "Update to Latest Stable" installs the newest stable version straight away.
  - Stable Days is hidden while Automatic Updates is Off (it only matters when it
    is On); shown again as soon as it is turned On, also after restarts and updates.
  - Automatic Updates (Off by default): installs a stable release once it has been
    stable for "Stable Days" days (counted from stable_since), or at once if the
    release is marked critical. Auto installs only run between 2:00 and 5:00 local
    time, and only from one instance of each driver file (the lowest device id).
  - Every download is checked against the sha256 in releases.json before install.
  - If an install fails, Update Status says so and asks for a manual Update Driver.

  HOW THE INSTALL WORKS (not documented by Control4)
  The .c4z is written into the controller's driver store, then Director is asked to
  run the same "update driver" Composer runs (UpdateProjectC4i). All devices that use
  that .c4z are updated and keep their bindings and programming. If a Control4 OS
  update blocks this, installs fail safely and the driver just reports it.

  HOW TO ADD IT TO A DRIVER
  1. Put this file in the .c4z root and add at the top of driver.lua:
        require('theory_updater')
  2. In OnDriverLateInit:
        TheoryUpdater.Setup({ repo = 'OWNER/REPO', version = DRIVER_VERSION })
     Optional: branch = 'main', manifest = 'releases.json', file = 'x.c4z' (defaults to
     this driver's own file name).
  3. Paste the properties and actions from updater_driver_xml_snippet.xml into driver.xml.
  Setup hooks OnPropertyChanged and ExecuteCommand (LUA_ACTION UpdCheck /
  UpdInstallSelected / UpdInstallStable) itself.

  releases.json (one per repo / driver family)
  {
    "family": "example",
    "releases": [
      { "version": "1.16.0", "status": "stable", "critical": false,
        "published": "2027-01-04", "stable_since": "2027-01-10", "notes": "...",
        "files": {
          "example_bridge.c4z"   : { "version": "1.16.0", "url": "https://...", "sha256": "..." },
          "example_device.c4z":    { "version": "1.12.3", "url": "https://...", "sha256": "..." } } }
    ]
  }
  status: "alpha", "beta", "rc" (release candidate), "stable", "critical" (stable that
  skips the wait; "stable" + "critical": true works too), "withdrawn" (hidden everywhere).
  Change it (and set stable_since) when a release is promoted. Unknown statuses show in
  the dropdown but never auto update. Extend U.STATUSES to add more.
]]

TheoryUpdater = TheoryUpdater or {}
local U = TheoryUpdater
U.ADDON_VERSION = '1.3.0'
U.CHECK_EVERY_S = 6 * 3600
U.AUTO_WINDOW = { 2, 5 }   -- local hours [start, end)
U.UNLOCK = 'c29tZXNwZWNpYWxrZXk=++11'
U.NONE = '(none)'

local function prop(n) local v; pcall(function() v = Properties[n] end); return v end
local function setProp(n, v) pcall(function() C4:UpdateProperty(n, tostring(v)) end) end
local function now() return os.time() end
local function log(msg)
  if U.cfg and U.cfg.log then pcall(U.cfg.log, msg) end
  if HubReporter and HubReporter.Log then pcall(HubReporter.Log, 'info', '[updater] ' .. msg) end
end

---------------------------------------------------------------------------
-- versions and dates
---------------------------------------------------------------------------
function U.ParseVersion(v)
  local parts = {}
  for n in tostring(v or ''):gmatch('%d+') do parts[#parts + 1] = tonumber(n) end
  return parts
end

-- returns -1, 0, 1
function U.CompareVersions(a, b)
  local pa, pb = U.ParseVersion(a), U.ParseVersion(b)
  for i = 1, math.max(#pa, #pb) do
    local x, y = pa[i] or 0, pb[i] or 0
    if x < y then return -1 elseif x > y then return 1 end
  end
  return 0
end

-- "YYYY-MM-DD" (UTC) -> epoch seconds at 00:00 UTC
function U.ParseDate(s)
  local y, m, d = tostring(s or ''):match('^(%d%d%d%d)%-(%d%d)%-(%d%d)')
  if not y then return nil end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  -- civil date -> day count, avoids os.time's local-time handling
  if m <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400
end

-- Known statuses. Add new ones here. stable = counts as a stable release (Server Version,
-- auto update); hidden = never offered. Unknown statuses are offered in the dropdown
-- under their own name but never auto-installed.
U.STATUSES = {
  alpha = { label = 'alpha' },
  beta = { label = 'beta' },
  rc = { label = 'release candidate' },
  ['release candidate'] = { label = 'release candidate', same = 'rc' },
  release_candidate = { label = 'release candidate', same = 'rc' },
  stable = { label = 'stable', stable = true },
  critical = { label = 'stable, critical', stable = true, critical = true },
  withdrawn = { label = 'withdrawn', hidden = true },
}

local function statusInfo(s)
  return U.STATUSES[tostring(s or ''):lower()] or { label = tostring(s or 'unknown') }
end

local function statusLabel(r)
  local info = statusInfo(r.status)
  if info.stable and r.critical == true then return 'stable, critical' end
  return info.label
end

---------------------------------------------------------------------------
-- minimal JSON decoder (C4:JsonDecode turns null into {}, so we use our own)
---------------------------------------------------------------------------
function U.JsonDecode(str)
  local pos = 1
  local function ws() pos = str:find('[^ \t\r\n]', pos) or (#str + 1) end
  local value
  local function str_()
    pos = pos + 1
    local out = {}
    while true do
      local s = str:find('["\\]', pos)
      if not s then error('unterminated string') end
      out[#out + 1] = str:sub(pos, s - 1)
      if str:sub(s, s) == '"' then pos = s + 1; break end
      local c = str:sub(s + 1, s + 1)
      if c == 'u' then
        local cp = tonumber(str:sub(s + 2, s + 5), 16) or 63
        out[#out + 1] = cp < 128 and string.char(cp) or '?'
        pos = s + 6
      else
        out[#out + 1] = ({ b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' })[c] or c
        pos = s + 2
      end
    end
    return table.concat(out)
  end
  function value()
    ws()
    local c = str:sub(pos, pos)
    if c == '{' then
      local t = {}; pos = pos + 1; ws()
      if str:sub(pos, pos) == '}' then pos = pos + 1; return t end
      while true do
        ws(); local k = str_(); ws()
        if str:sub(pos, pos) ~= ':' then error('expected :') end
        pos = pos + 1; t[k] = value(); ws()
        local d = str:sub(pos, pos); pos = pos + 1
        if d == '}' then return t end
        if d ~= ',' then error('expected ,') end
      end
    elseif c == '[' then
      local t = {}; pos = pos + 1; ws()
      if str:sub(pos, pos) == ']' then pos = pos + 1; return t end
      while true do
        t[#t + 1] = value(); ws()
        local d = str:sub(pos, pos); pos = pos + 1
        if d == ']' then return t end
        if d ~= ',' then error('expected ,') end
      end
    elseif c == '"' then return str_()
    elseif str:sub(pos, pos + 3) == 'true' then pos = pos + 4; return true
    elseif str:sub(pos, pos + 4) == 'false' then pos = pos + 5; return false
    elseif str:sub(pos, pos + 3) == 'null' then pos = pos + 4; return nil
    else
      local s, e = str:find('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
      if not s then error('bad character at ' .. pos) end
      pos = e + 1
      return tonumber(str:sub(s, e))
    end
  end
  local ok, r = pcall(value)
  if not ok then return nil, r end
  return r
end

---------------------------------------------------------------------------
-- manifest logic (pure; tested in the harness)
---------------------------------------------------------------------------
-- entries for this driver file: { version, status, critical, stableSince, release, file }
function U.EntriesFor(manifest, file)
  local out = {}
  for _, r in ipairs((manifest and manifest.releases) or {}) do
    local f = type(r.files) == 'table' and r.files[file] or nil
    if type(f) == 'table' and f.url and f.sha256 then
      local info = statusInfo(r.status)
      if not info.hidden then
        out[#out + 1] = { version = tostring(f.version or r.version), status = tostring(r.status or ''):lower(),
          stable = info.stable == true, critical = info.stable == true and (info.critical == true or r.critical == true),
          stableSince = U.ParseDate(r.stable_since), release = r, file = f }
      end
    end
  end
  table.sort(out, function(a, b) return U.CompareVersions(a.version, b.version) > 0 end)
  return out
end

function U.LatestStable(entries)
  for _, e in ipairs(entries) do if e.stable then return e end end
  return nil
end

function U.NewerThan(entries, current)
  local out = {}
  for _, e in ipairs(entries) do
    if U.CompareVersions(e.version, current) > 0 then out[#out + 1] = e end
  end
  return out
end

-- the release auto update should install now, or nil (+ reason)
function U.AutoCandidate(entries, current, stableDays, t)
  t = t or now()
  for _, e in ipairs(entries) do
    if e.stable and U.CompareVersions(e.version, current) > 0 then
      if e.critical then return e, 'critical' end
      if not e.stableSince then return nil, e.version .. ' has no stable_since date' end
      local age = math.floor((t - e.stableSince) / 86400)
      if age >= (stableDays or 7) then return e, 'stable ' .. age .. ' days' end
      -- an older stable release that has waited long enough may still apply
    end
  end
  return nil, 'nothing has been stable long enough'
end

function U.DropdownLabel(e) return e.version .. ' (' .. statusLabel(e.release) .. ')' end

-- status label of the INSTALLED version (hidden statuses such as withdrawn included),
-- or nil when that version isn't in releases.json
function U.InstalledStatus(manifest, file, version)
  for _, r in ipairs((manifest and manifest.releases) or {}) do
    local f = type(r.files) == 'table' and r.files[file] or nil
    if type(f) == 'table' and U.CompareVersions(tostring(f.version or r.version), version) == 0 then
      return statusLabel(r)
    end
  end
  return nil
end

-- what the Current Version property shows: the number, plus the status when known
function U.CurrentVersionText()
  local v = tostring(U.cfg and U.cfg.version or '0')
  if U.installedStatus then return v .. ' (' .. U.installedStatus .. ')' end
  return v
end

local PERSIST_KEY = 'TheoryUpdaterInstalledStatus'
local function persistGet()
  local ok, v = pcall(function() return C4:PersistGetValue(PERSIST_KEY) end)
  if ok and type(v) == 'string' then return v end
  return nil
end
local function persistSet(v) pcall(function() C4:PersistSetValue(PERSIST_KEY, v) end) end

local function showCurrentVersion(label)
  U.installedStatus = label
  setProp('Current Version', U.CurrentVersionText())
  local saved = label and (U.cfg.version .. '|' .. label) or ''
  if saved ~= U.savedStatus then U.savedStatus = saved; persistSet(saved) end
end

---------------------------------------------------------------------------
-- controller side: download, verify, install
---------------------------------------------------------------------------
local function httpGet(url, cb)
  local ok, err = pcall(function()
    local t = C4:url()
    pcall(function() t:SetOptions({ fail_on_error = false, timeout = 120, connect_timeout = 20 }) end)
    t:OnDone(function(transfer, responses, errCode, errMsg)
      local last = responses and responses[#responses]
      if errCode ~= 0 then cb(nil, 'download failed: ' .. tostring(errMsg or errCode)); return end
      if not last or tonumber(last.code) ~= 200 then cb(nil, 'HTTP ' .. tostring(last and last.code)); return end
      cb(last.body or '')
    end)
    t:Get(url, { ['User-Agent'] = 'THEORY-Control4-Updater/' .. U.ADDON_VERSION, ['Cache-Control'] = 'no-cache' })
  end)
  if not ok then cb(nil, 'download could not start: ' .. tostring(err)) end
end

function U.Sha256(data)
  local h = nil
  pcall(function() h = C4:Hash('SHA256', data, { return_encoding = 'HEX', data_encoding = 'NONE' }) end)
  return h and h:lower() or nil
end

local function readAll(name)
  local fh = C4:FileOpen(name)
  if not fh or fh == -1 then return nil, 'open for read failed' end
  local size = C4:FileGetSize(fh) or 0
  pcall(function() C4:FileSetPos(fh, 0) end)       -- FileOpen does not always start at 0
  local data = size > 0 and C4:FileRead(fh, size) or ''
  C4:FileClose(fh)
  return data or '', size
end

local function writeAll(name, data)
  pcall(function() C4:FileDelete(name) end)
  local fh = C4:FileOpen(name)
  if not fh or fh == -1 then return false, 'open for write failed' end
  pcall(function() C4:FileSetPos(fh, 0) end)
  local n = C4:FileWrite(fh, #data, data)
  C4:FileClose(fh)
  if n ~= #data then return false, 'wrote ' .. tostring(n) .. ' of ' .. #data .. ' bytes' end
  local back, size = readAll(name)
  if size ~= #data then return false, 'size after write ' .. tostring(size) .. ', expected ' .. #data end
  if back ~= data then return false, 'read-back differs (got ' .. #tostring(back) .. ' bytes)' end
  return true
end

local function writeToDriverStore(name, body)
  pcall(function() C4:FileSetDir(U.UNLOCK) end)
  local okDir = false
  pcall(function() okDir = C4:FileSetDir('C4Z_ROOT') ~= false end)
  if not okDir then return false, 'the driver store is not reachable on this OS' end
  log('Driver store opened')
  local backup = nil
  local okB, errB = pcall(function()
    if C4:FileExists(name) then
      local data, size = readAll(name)
      if data and #data > 0 and #data == size then backup = data end
      log('Current ' .. name .. ' in store: ' .. tostring(size) .. ' bytes, kept copy ' .. tostring(backup and #backup or 0))
    else
      log(name .. ' not in store yet')
    end
  end)
  if not okB then log('Reading current file failed: ' .. tostring(errB)) end
  local ok, good, why = pcall(writeAll, name, body)
  if ok and good then log('Wrote ' .. #body .. ' bytes'); return true end
  local reason = ok and why or tostring(good)
  log('Write failed: ' .. tostring(reason))
  -- put the old file back, but never replace it with an empty or partial copy
  if backup then
    local okR, goodR, whyR = pcall(writeAll, name, backup)
    log('Restore old file: ' .. ((okR and goodR) and 'ok' or tostring(okR and whyR or goodR)))
  end
  return false, 'could not write ' .. name .. ' to the driver store (' .. tostring(reason) .. ')'
end

local function askDirectorToUpdate(name, cb)
  local xml = '<c4soap name="UpdateProjectC4i" session="0" operation="RWX" category="composer" async="0">' ..
    '<param name="name" type="string">' .. name .. '</param></c4soap>\0'
  local done = false
  local function finish(ok, msg) if not done then done = true; cb(ok, msg) end end
  local ok, err = pcall(function()
    local c = C4:CreateTCPClient()
    c:OnConnect(function(client)
      client:Write(xml)
      client:ReadUntil('\0')
      -- updating our own file reloads this driver, often before Director answers;
      -- if we are still running after 45 s with no answer, assume it was sent
      C4:SetTimer(45000, function() finish(true, 'update sent') end)
    end)
    c:OnRead(function(client, data)
      client:Close()
      if tostring(data):find('error', 1, true) and not tostring(data):find('<result>', 1, true) then
        finish(false, 'Director said: ' .. tostring(data):sub(1, 200))
      else
        finish(true, 'updated')
      end
    end)
    c:OnError(function(client, code, msg) pcall(function() client:Close() end); finish(false, 'Director connection: ' .. tostring(msg or code)) end)
    c:Connect('127.0.0.1', 5020)
  end)
  if not ok then finish(false, 'could not reach Director: ' .. tostring(err)) end
end

U.busy = false

function U.Install(entry, why, done)
  if U.busy then if done then done(false, 'an install is already running') end; return end
  U.busy = true
  local name = U.cfg.file
  setProp('Update Status', 'Downloading ' .. entry.version .. ' (' .. why .. ')...')
  log('Installing ' .. name .. ' ' .. entry.version .. ' (' .. why .. ')')
  httpGet(entry.file.url, function(body, err)
    local function fail(msg)
      U.busy = false
      if U.cfg.onInstallFailed then pcall(U.cfg.onInstallFailed, msg) end
      setProp('Update Status', 'Update to ' .. entry.version .. ' failed: ' .. msg .. '. Use Update Driver in Composer.')
      log('Install failed: ' .. msg)
      if done then done(false, msg) end
    end
    if not body then return fail(err) end
    log('Downloaded ' .. #body .. ' bytes')
    if #body < 100 then return fail('download too small') end
    local sum = U.Sha256(body)
    if not sum then return fail('this controller cannot check SHA-256') end
    if sum ~= tostring(entry.file.sha256):lower() then return fail('download did not match its checksum') end
    if body:sub(1, 2) ~= 'PK' then return fail('download is not a .c4z') end
    log('Checksum ok')
    local ok, werr = writeToDriverStore(name, body)
    if not ok then return fail(werr) end
    if U.cfg.beforeInstall then pcall(U.cfg.beforeInstall, entry) end
    setProp('Update Status', 'Installing ' .. entry.version .. '...')
    log('Asking Director to update ' .. name)
    askDirectorToUpdate(name, function(good, msg)
      U.busy = false
      if good then
        setProp('Update Status', 'Installed ' .. entry.version .. ' (' .. why .. ') at ' .. os.date('%Y-%m-%d %H:%M'))
        log('Installed ' .. entry.version)
        if done then done(true) end
      else
        fail(msg)
      end
    end)
  end)
end

---------------------------------------------------------------------------
-- checking
---------------------------------------------------------------------------
function U.ManifestUrl()
  local c = U.cfg
  if c.manifestUrl then return c.manifestUrl end
  return 'https://raw.githubusercontent.com/' .. c.repo .. '/' .. (c.branch or 'main') .. '/' .. (c.manifest or 'releases.json')
end

local function isLeader()
  local me = 0
  pcall(function() me = C4:GetDeviceID() end)
  local lowest = me
  pcall(function()
    for k, v in pairs(C4:GetDevicesByC4iName(U.cfg.file) or {}) do
      local id = tonumber(k) or tonumber(v)
      if id and id < lowest then lowest = id end
    end
  end)
  return lowest == me
end

local function inAutoWindow()
  local h = tonumber(os.date('%H')) or 0
  return h >= U.AUTO_WINDOW[1] and h < U.AUTO_WINDOW[2]
end

function U.Apply(manifest)
  local c = U.cfg
  U.entries = U.EntriesFor(manifest, c.file)
  showCurrentVersion(U.InstalledStatus(manifest, c.file, c.version))
  local stable = U.LatestStable(U.entries)
  setProp('Server Version', stable and stable.version or 'No stable release yet')
  local newer = U.NewerThan(U.entries, c.version)
  local labels = {}
  U.byLabel = {}
  for _, e in ipairs(newer) do
    local l = U.DropdownLabel(e):gsub(',', ' -')   -- the list is comma separated
    labels[#labels + 1] = l
    U.byLabel[l] = e
  end
  local list = #labels > 0 and table.concat(labels, ',') or U.NONE
  pcall(function() C4:UpdatePropertyList('Available Versions', list, #labels > 0 and labels[1] or U.NONE) end)
  if #newer == 0 then
    setProp('Update Status', 'Up to date (checked ' .. os.date('%Y-%m-%d %H:%M') .. ')')
  elseif stable and U.CompareVersions(stable.version, c.version) > 0 then
    setProp('Update Status', 'Stable ' .. stable.version .. ' available (checked ' .. os.date('%Y-%m-%d %H:%M') .. ')')
  else
    setProp('Update Status', #newer .. ' pre-release version(s) available (checked ' .. os.date('%Y-%m-%d %H:%M') .. ')')
  end
end

function U.Check(manual, after)
  if not U.cfg or not U.cfg.repo or U.cfg.repo:find('OWNER', 1, true) then
    setProp('Update Status', 'No update source set for this driver yet')
    if after then after(false, 'no update source set') end
    return
  end
  if manual then setProp('Update Status', 'Checking...') end
  httpGet(U.ManifestUrl(), function(body, err)
    if not body then
      setProp('Update Status', 'Could not check for updates: ' .. tostring(err))
      if after then after(false, 'could not check for updates: ' .. tostring(err)) end
      return
    end
    local m, jerr = U.JsonDecode(body)
    if type(m) ~= 'table' then
      setProp('Update Status', 'releases.json could not be read: ' .. tostring(jerr))
      if after then after(false, 'releases.json could not be read') end
      return
    end
    U.manifest = m
    U.lastCheck = now()
    U.Apply(m)
    if after then after(true); return end
    if prop('Automatic Updates') == 'On' and not manual and inAutoWindow() and isLeader() then
      local e, why = U.AutoCandidate(U.entries, U.cfg.version, tonumber(prop('Stable Days')) or 7)
      if e then U.Install(e, 'automatic, ' .. why) end
    end
  end)
end

function U.InstallSelected()
  local sel = prop('Available Versions')
  local function go(ok)
    if ok == false then return end
    local e = U.byLabel and U.byLabel[sel]
    if not e then setProp('Update Status', 'Pick a version in Available Versions first'); return end
    U.Install(e, 'selected by hand')
  end
  if U.byLabel then go() else U.Check(true, go) end
end

function U.InstallStable()
  U.Check(true, function(ok)
    if not ok then return end
    local s = U.LatestStable(U.entries or {})
    if not s or U.CompareVersions(s.version, U.cfg.version) <= 0 then
      setProp('Update Status', 'Already on the latest stable version'); return
    end
    U.Install(s, 'latest stable, by hand')
  end)
end

---------------------------------------------------------------------------
-- actions for the Driver Hub (so Claude can check and install through it)
---------------------------------------------------------------------------
function U.StatusText()
  local lines = { 'Driver file: ' .. tostring(U.cfg.file), 'Current Version: ' .. U.CurrentVersionText(),
    'Server Version (latest stable): ' .. tostring(prop('Server Version')),
    'Automatic Updates: ' .. tostring(prop('Automatic Updates')) .. ', Stable Days: ' .. tostring(prop('Stable Days')),
    'Update Status: ' .. tostring(prop('Update Status')) }
  local newer = U.NewerThan(U.entries or {}, U.cfg.version)
  if #newer == 0 then lines[#lines + 1] = 'Newer versions: none'
  else
    lines[#lines + 1] = 'Newer versions:'
    for _, e in ipairs(newer) do
      local notes = e.release and e.release.notes
      lines[#lines + 1] = '  ' .. U.DropdownLabel(e) .. ((notes and notes ~= '') and (' - ' .. tostring(notes)) or '')
    end
  end
  return table.concat(lines, '\n')
end

local function reply(ctx, text, ok)
  if type(ctx) == 'table' and ctx.reply then ctx.reply(text, ok)
  elseif HubReporter and HubReporter.ActionResult then HubReporter.ActionResult(ctx, text, ok) end
end

function U.InstallVersion(version, cb)
  U.Check(true, function(ok, err)
    if not ok then cb(false, err); return end
    local pick = nil
    if not version or version == '' then
      pick = U.LatestStable(U.entries or {})
      if not pick then cb(false, 'there is no stable release'); return end
    else
      for _, e in ipairs(U.entries or {}) do if U.CompareVersions(e.version, version) == 0 then pick = e end end
      if not pick then cb(false, 'version ' .. tostring(version) .. ' is not in releases.json'); return end
    end
    if U.CompareVersions(pick.version, U.cfg.version) <= 0 then
      cb(false, pick.version .. ' is not newer than the installed ' .. U.cfg.version); return
    end
    U.Install(pick, 'requested through the Driver Hub', function(good, msg)
      cb(good, good and ('Installed ' .. pick.version .. '. The driver restarts with the new version.') or msg)
    end)
  end)
end

function U.HubActions()
  return {
    { id = 'update_check', label = 'Check for updates', readonly = true,
      description = 'Check GitHub now; returns current, latest stable and every newer version with its status',
      run = function(args, ctx)
        U.Check(true, function(ok, err) reply(ctx, ok and U.StatusText() or ('Check failed: ' .. tostring(err)), ok) end)
        return nil
      end },
    { id = 'update_install', label = 'Install a version', readonly = false, kind = 'update',
      description = 'Install a newer version now. args: {"version":"1.2.3"}; omit version for the latest stable',
      run = function(args, ctx)
        U.InstallVersion(type(args) == 'table' and args.version or nil, function(ok, msg) reply(ctx, msg, ok) end)
        return nil
      end },
  }
end

function U.AddHubActions(list)
  local have = {}
  for _, a in ipairs(list) do have[a.id] = true end
  for _, a in ipairs(U.HubActions()) do if not have[a.id] then list[#list + 1] = a end end
  return list
end

---------------------------------------------------------------------------
-- hooks
---------------------------------------------------------------------------
function U.Handle(cmd, params)
  if cmd ~= 'LUA_ACTION' or not params then return false end
  local a = params.ACTION
  if a == 'UpdCheck' then U.Check(true); return true end
  if a == 'UpdInstallSelected' then U.InstallSelected(); return true end
  if a == 'UpdInstallStable' then U.InstallStable(); return true end
  return false
end

-- Stable Days only matters with Automatic Updates On: hide it otherwise
function U.ShowHide()
  local on = prop('Automatic Updates') == 'On'
  pcall(function() C4:SetPropertyAttribs('Stable Days', on and 0 or 1) end)
end

function U.Setup(cfg)
  U.cfg = cfg or {}
  U.ShowHide()
  if not U.cfg.file then pcall(function() U.cfg.file = C4:GetDriverFileName() end) end
  U.cfg.version = tostring(U.cfg.version or '0')
  -- last known status of this exact version (saved at the previous check), if any
  U.installedStatus, U.savedStatus = nil, persistGet()
  local sv, sl = tostring(U.savedStatus or ''):match('^(.-)|(.+)$')
  if sv and sv == U.cfg.version then U.installedStatus = sl end
  setProp('Current Version', U.CurrentVersionText())
  setProp('Update Status', 'Checking for updates shortly...')
  if not U.hooked then
    local origExec = ExecuteCommand
    ExecuteCommand = function(cmd, params)
      if U.Handle(cmd, params) then return end
      if origExec then return origExec(cmd, params) end
    end
    local origProp = OnPropertyChanged
    OnPropertyChanged = function(name)
      if name == 'Automatic Updates' then U.ShowHide() end
      if name == 'Automatic Updates' and prop(name) == 'On' then
        setProp('Update Status', 'Automatic updates on: stable releases after ' .. tostring(prop('Stable Days') or 7) .. ' days, critical at once (2-5 AM)')
      end
      if origProp then return origProp(name) end
    end
    U.hooked = true
  end
  -- offer the update actions through the Driver Hub when the reporter add-on is present
  if not U.cfg.noHubActions and HubReporter and HubReporter.cfg then
    HubReporter.cfg.actions = U.AddHubActions(HubReporter.cfg.actions or {})
    pcall(HubReporter.Register)
  end
  if U.timer then pcall(function() U.timer:Cancel() end) end
  -- first check 20-80 s after start (install, update or reboot), then every 6 hours;
  -- the random delay keeps many drivers from asking GitHub at the same moment
  pcall(function() math.randomseed(os.time() + (C4:GetDeviceID() or 0)) end)
  local first = (20 + math.random(0, 60)) * 1000
  U.firstTimer = C4:SetTimer(first, function() U.Check(false) end)
  U.timer = C4:SetTimer(U.CHECK_EVERY_S * 1000, function() U.Check(false) end, true)
end

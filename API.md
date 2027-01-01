# Whirlpool API reference

Endpoint notes for the Whirlpool family (Whirlpool Cloud Agent, Whirlpool Oven, Whirlpool Oven Control). Last updated 2027-01-01.
Every endpoint, attribute and message we know of, whether the drivers use it today or not. No real tokens, ids or account details.

**Used**: a driver calls it today. **Not used**: known, not called. **Confirmed**: seen working with a real oven (date). **Simulated**: only in the test harness.

Real-hardware testing so far: one KitchenAid double-oven range on the North America cloud (Nov 2026 onward). Other brands and the EU cloud are untested.

## Transport and auth

- No official Whirlpool API. The drivers use the cloud the brand apps (KitchenAid, Whirlpool, Maytag, Consul) use. Ovens on Whirlpool's newer AWS IoT backend are not supported.
- REST base: North America `https://api.whrcloud.com`, Europe `https://prod-api.whrcloud.eu`.
- Sign-in: OAuth 2 at `{base}/oauth/token` with the **brand app's own client id and secret** (one pair per brand and region, in the source), so the Brand property must match the app the account was made in.
- Requests: `Authorization: Bearer <access_token>`, `Content-Type: application/json`, `User-Agent: okhttp/3.12.0`, `Pragma` / `Cache-Control: no-cache`. On 401 the agent gets a new token and retries once.
- Tokens: `access_token` + `expires_in`, `refresh_token` and `accountId` kept in persistent storage, so a reboot signs in without the password. Network errors keep the token and retry (15 s up to 5 min).
- An oven is identified by its **SAID** (appliance id). A double oven has two cavities, attribute prefixes `OvenUpperCavity_` and `OvenLowerCavity_`. On the tested range the left oven is the cloud's Lower cavity and the right oven is Upper.
- Temperatures in attributes are **tenths of a degree C** (e.g. 1766 = 176.6 C = 350 F).
- Live updates: STOMP 1.1/1.2 over a secure WebSocket. While it is down the agent polls each linked oven every 60 s.

## REST endpoints

### POST {base}/oauth/token
- Form (`application/x-www-form-urlencoded`): `grant_type` = `password` (`username`, `password`) or `refresh_token` (`refresh_token`), plus `client_id`, `client_secret`.
- Returns: `access_token`, `refresh_token`, `expires_in`, `accountId`. HTTP 423 = account locked by Whirlpool (sign in to the brand app to unlock).
- Used: yes. Confirmed 2026-11-26.

### GET /api/v1/getUserDetails
- Returns: user profile; `accountId` is the only field used (when the token answer lacks it).
- Used: yes. Confirmed.

### GET /api/v3/appliance/all/account/{accountId}
- Returns: a map keyed by account id, then by location; each location has `legacyAppliance[]` and `tsAppliance[]`. Each appliance: `SAID`, `APPLIANCE_NAME` (name in the app), `DATA_MODEL_KEY` (e.g. a DDM_COOKING_... key for ovens; used to pick ovens), `MODEL_NO` (model number); category and connection fields are not used.
- Used: yes (oven list). Confirmed.

### GET /api/v1/share-accounts/appliances (header `WP-CLIENT-BRAND: <brand>`)
- Returns: `sharedAppliances[]`, each with `appliances[]` (same fields): ovens shared with this account.
- Used: yes. Not confirmed with a shared oven.

### GET /api/v1/appliance/{SAID}
- Returns: `attributes` (map of attribute name to `{ value, updateTime }`) plus appliance details (model, data model, firmware and connection info) that are only printed by Log Oven Attributes.
- Used: yes (start-up, Refresh, polling while live updates are down). Confirmed.

### POST /api/v1/appliance/command
- Body: `{ "header": { "said": "<SAID>", "command": "setAttributes" }, "body": { "<attribute>": "<value>", ... } }`.
- Returns: 200 when accepted; the new state arrives over the live feed. HTTP 400 usually means Remote Enable is off at the oven.
- Used: yes (every control). Confirmed 2026-11-26.

### GET /api/v1/client_auth/webSocketUrl
- Returns: the wss URL for live updates (the agent falls back to `wss://ws.emeaprod.aws.whrcloud.com/appliance/websocket` if none is returned).
- Used: yes. Confirmed.

## Live updates (STOMP over WebSocket)

- Connect: TLS WebSocket to the returned URL (Control4 binding 6001), then `CONNECT` with `accept-version:1.1,1.2`, `heart-beat:30000,0` and header `wcloudtoken:<access_token>`.
- After `CONNECTED`: `SUBSCRIBE` `destination:/topic/{SAID}` (`ack:auto`) for each oven. The agent sends a heart-beat newline every 25 s.
- `MESSAGE` body: JSON `said` and `attributeMap` (changed attributes, name to value). `ERROR` makes the agent reconnect with backoff.
- Used: yes. Confirmed.

## Oven attributes

Cavity attributes carry the `OvenUpperCavity_` / `OvenLowerCavity_` prefix. **Set** = written with setAttributes.

| Attribute | Meaning | Used | Notes |
|---|---|---|---|
| `OpStatusState` | Cavity state: 0 idle, 1 preheating, 2 cooking, 3 Sabbath idle | read | confirmed |
| `CycleSetCommonMode` (set) | Cook mode code: 2 Bake, 5 Sabbath Bake, 6 Convect Bake, 8 Broil, 9 Convect Broil, 16 Convect Roast, 24 Keep Warm, 41 Air Fry, 0 = none (used with the food/proof attributes) | read, set | 15 and 17 appear in the oven's table, meaning unknown; Air Fry (41) not confirmed |
| `CycleSetTargetTemp` (set) | Target temperature, C x 10. 65359 = "none", seen briefly on cancel | read, set | confirmed |
| `CycleSetConvectBakeFood` (set) | 2 = Convect Pastry (mode stays 0) | read, set | confirmed |
| `CycleSetEasyConvectFood` (set) | Upper cavity: 3 = Convect Bake, 4 = Convect Roast (mode 0) | read, set | confirmed on Upper |
| `CycleSetBreadProof` (set) | 1 = Proof (100 F), 2 = Rapid Proof (110 F) | read, set | confirmed |
| `CycleSetMode` | Upper only, meaning unknown | no | |
| `OpSetOperations` (set) | 2 = start with the attributes sent, 1 = cancel | set | confirmed |
| `DisplStatusDisplayTemp` | Oven temperature shown on the oven, C x 10. Stale while off | read | confirmed |
| `DisplaySetLightOn` (set) | Oven light 1/0 | read, set | confirmed |
| `OpStatusDoorOpen` | Door open 1/0 | read | confirmed |
| `TimeStatusCycleTimeElapsed` | Seconds since the cycle started | read (passed on, not shown) | |
| `TimeSetCookTimeSet` (set) | Cook time in seconds, sent with the start; countdown starts after preheat; max 43140 (11:59) | read, set | confirmed |
| `TimeSetCookTimeOperations` | 1 seen with cancel; 2 guessed as start | no | unconfirmed |
| `TimeStatusCookTimeRemaining` | Seconds left | read | confirmed |
| `OpStatusCookTimeState` | 1 while the cook time counts | read | confirmed |
| `OpSetCookTimeCompleteAction` (set) | When done: 1 hold temperature, 2 keep warm, 3 turn off; sent with each start | set | confirmed 2026-11-26 |
| `CycleSetMeatProbeTargetTemp` (set) | Probe target, C x 10 (oven allows 130 to 185 F) | read, set | confirmed |
| `AlertStatusMeatProbePluggedIn` | Probe plugged in 1/0 | read | confirmed |
| `OpStatusMeatProbeRawTemp` / `DisplStatusMeatProbeDisplayTemp` | Probe temperature, raw / as shown | read | confirmed |
| `CustomCycleSetId` | Favorite cycle id | read, ignored | |
| `OpSetSabbathModeActive` | Set by the oven on both cavities in Sabbath mode | no | |
| `TimeSetDelayTime` | Delay start | no | exists, never tested |

Oven-wide attributes (no prefix):

| Attribute | Meaning | Used | Notes |
|---|---|---|---|
| `Online` | Oven connected 1/0 | read | confirmed |
| `Sys_OperationSetSabbathModeEnabled` (set) | Sabbath mode on/off | read, set | set only with Sabbath Control = Allow On/Off; app-side capture confirmed |
| `Sys_OperationSetControlLock` | Control lock | read (passed on) | |
| `XCat_RemoteSetRemoteControlEnable` | Remote Start / Remote Enable on at the oven | read | confirmed |
| `Relational_EnvelopeOpen` | Hex "ModeTimes" table per cavity (mode codes with max times). Not a reliable mode list (lists Broil on a cavity without it) | no | |

Mode ranges used (F, from the tested range): Bake and convect modes 175 to 500 (Bake accepts down to 110 on that oven), Broil / Convect Broil 450 to 550, Air Fry 300 to 500, Keep Warm 150 to 200, Proof 100, Rapid Proof 110.

## Control4 messages between drivers

Oven drivers to agent:
- `WH_HELLO` with the chosen `SAID:cavity` (U or L): link and ask for the list.
- `WH_BYE`: unlink.
- `WH_COMMAND` `ACTION` = `COOK` (`MODE`, `TEMP_C10`), `SET` (`ATTRS` "Name=value;..." for this cavity, `START` = 1 adds start, `WHAT`), `SYS` (`ATTRS` of Sys_ attributes), `STOP`, `LIGHT` (`VALUE`), `REFRESH`.

Agent to oven drivers:
- `WH_OVEN_LIST`: ovens and cavities for the Oven property, with `LOADED` (0 while still signing in) and `LINKED` (0 = agent forgot the link, oven re-sends hello).
- `WH_STATUS`: `SAID`, `NAME`, `MODEL`, `ONLINE`, `LIVE`, `CONTROL_LOCK`, `SABBATH`, `REMOTE`, and per cavity (`U_` / `L_`): `STATE`, `MODE`, `TEMP`, `TARGET`, `LIGHT`, `DOOR`, `ELAPSED`, `FOOD`, `EASY`, `PROOF`, `PROBE_IN`, `PROBE_TARGET`, `PROBE_TEMP`, `PROBE_DISPLAY`, `COOKTIME_SET`, `COOKTIME_LEFT`, `COOKTIME_STATE`, `CUSTOM`.
- `WH_ERROR` `MESSAGE`.

Between oven drivers of the same range: `WH_PEER_HELLO`, `WH_PEER_STATE`, `WH_PEER_CMD` (page switching between ovens). Oven Control page to its driver: `PANEL` commands (start with mode, temperature, probe, cook time and when done; stop; light; Sabbath; log; get state); the driver answers through `PANEL_STATE` (JSON).

Driver Hub: Status Report and Oven Attributes (agent), Oven Report (oven), Oven Control Report and Page State (Oven Control).

## Known, not used
- Delay start (`TimeSetDelayTime`), "send to appliance" (attribute unknown), favorites (`CustomCycleSetId`), control lock changes.

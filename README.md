# Control4 drivers for Whirlpool-family connected ovens

Unofficial Control4 drivers for Wi-Fi wall ovens and ranges from the Whirlpool family of brands
(KitchenAid, Whirlpool, Maytag). An agent signs in to the brand's app account and talks to
Whirlpool's cloud; each oven cavity then appears in Control4 as a thermostat, with its own oven light.

> These drivers are unofficial. They are not made, endorsed or supported by Whirlpool Corporation
> or by Snap One / Control4. Whirlpool, KitchenAid, Maytag, Consul and product names are trademarks
> of their owners. Whirlpool's cloud API is not public and can change without notice.

## Drivers in this repo

| Driver | File | Type | Version | What it does |
|---|---|---|---|---|
| Whirlpool Cloud Agent | `whirlpool_cloud_agent.c4z` | Agent | 2026.12.30.4 | Signs in to the brand app account, finds the ovens, keeps one live-update connection to the cloud for all of them |
| Whirlpool Oven | `whirlpool_oven.c4z` | thermostatV2 + uibutton (web page) + light_v2 | 2026.12.30.4 | One per oven cavity: cook modes as thermostat modes, oven temperature as the setpoint, an Oven Control page tile and an Oven Light |

Versions are dates: YYYY.MM.DD.N, where N counts builds made that day. Version 2026.12.30.1 is the
first release under the Whirlpool name. Earlier versions (1.x) were called KitchenAid Cloud Agent and
KitchenAid Oven. The file names changed, so it is added as a new driver rather than updated over a 1.x install.

## Features

- Cook modes as thermostat modes: Bake, Convect Bake, Convect Roast, Convect Pastry, Probe Bake,
  Probe Convect Bake, Probe Convect Roast, Broil, Convect Broil, Air Fry, Keep Warm, Proof, Rapid Proof.
  A Yes/No property per mode hides the modes a cavity doesn't have.
- Setpoint range follows the selected mode (for example Broil 450&ndash;550&nbsp;&deg;F, Proof fixed at 100&nbsp;&deg;F).
- **Oven Control** tile: a full-screen oven page next to the thermostat tile: Remote Start status, a range
  drawing, the cavity's own modes and temperature ranges, cook time, probe target (Probe modes), When cycle
  complete and the light. On a double oven it switches between the two ovens.
  Shows under Comfort once when the driver is added; nothing to connect.
- Oven temperature, preheat / cooking state, door, oven light and Sabbath mode status.
- Oven light as a Control4 light (on/off) and from keypad buttons (toggle, on, off with LED feedback).
- Meat probe: target on the thermostat's Extras page, probe temperature, plugged in / removed / target reached events.
- Cook time through the thermostat's Hold modes, and a "When Done" choice per mode
  (Hold Temperature, Keep Warm, Turn Off).
- Sabbath mode status; while it is on only Sabbath Bake is offered. Switching it from Control4 is
  optional (Sabbath Control property).
- Events and variables for programming.
- Reconnects by itself after a reboot or network outage; polls while live updates are down.
- Debug Mode (turns itself off after 10 minutes).
- Automatic updates from this repo (see Updates below).
- Optional reports to the THEORY Driver Hub agent, with passwords and tokens left out and appliance IDs shortened.

## Supported brands

The agent signs in with the same account you use in the brand's own app. Pick that brand in the
agent's Brand property. Each brand app has its own sign-in, and all of them use the same Whirlpool cloud.

| Brand | App account | Cloud region | Status |
|---|---|---|---|
| KitchenAid | KitchenAid app | North America | **Tested** (model listed below) |
| KitchenAid | KitchenAid app | Europe | Untested |
| Whirlpool | Whirlpool app | North America, Europe | Untested: no confirmed model yet |
| Maytag | Maytag app | North America | Untested: no confirmed model yet |
| Consul | Consul app (Latin America) | Americas, Europe | Untested: no confirmed model yet |

Other Whirlpool-owned brands are not supported. Only ovens are supported, not the other appliances on the account.
If you get one of the untested brands working, please open an issue with the model number so it can be added below.

## Tested equipment

Confirmed working on real hardware. Versions are the driver versions it was tested with.

| Brand | Model | Type | Firmware / app version | Driver version | Verified | Notes |
|---|---|---|---|---|---|---|
| KitchenAid | KFGC558JSS05 | 48" gas range, double oven (cloud data model `DDM_COOKING_U2_KADoubleGas_V2`) | Wi-Fi module 9.0.0 | Agent 1.0.x, oven 1.0.x &ndash; 1.1.x (KitchenAid-named builds) | Sign-in (KitchenAid app, North America), oven list, start and stop a cook, set temperature, current temperature, live updates | Cook mode, probe, cook time, "When done" and Sabbath codes were read from this oven while it was run from its own panel and app. The lower cavity has no Broil; the upper cavity's Broil is 450&ndash;550&nbsp;&deg;F and its Convect Bake / Convect Roast use different codes from the lower cavity's (handled per cavity). |

Control4 controller tested: CORE 3 running OS 4.3.0

**2026.12.30.4 has not been fully confirmed on hardware yet.** The Oven Control page is new and untested. Its cook control is the same code as the
KitchenAid-named builds, renamed, with the updater and Driver Hub add-ons; 2026.12.30.1 installed and updated correctly. It is published as a beta.

## Untested or partly tested

These should work from the protocol, but nobody has confirmed them yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| Whirlpool, Maytag and Consul brands, and the Europe region | Untested | See Supported brands above. |
| Other oven models | Untested | Ovens are found by their cloud data model. A mode this driver doesn't know shows as "unrecognised cook mode" in the oven's Status. |
| Starting Convect Pastry, Probe, Proof, Rapid Proof and Sabbath Bake from Control4 | Untested | Codes come from the tested oven's own reports. |
| Oven Control page tile | Untested on hardware | New in 2026.12.30.3. |
| Oven light proxy and keypad buttons | Untested on hardware | |
| Cook time (Hold) and When Done from Control4 | Untested | The oven takes the cook time with the start command, so a change restarts the cook with the same mode and temperature. |
| Turning Sabbath mode on/off from Control4 | Untested | Off by default (Sabbath Control = Status Only). |

## Known limitations

- Ovens on Whirlpool's newer cloud platform (some recent models) are not supported.
- Only ovens; other Whirlpool appliances on the account are ignored.
- The cloud does not report which modes a cavity has, or their temperature ranges. They come from
  the mode table in the oven driver and the per-mode Yes/No properties.
- While an oven is off its displayed temperature is left over from the last cycle, so the thermostat
  shows 0 when off (Temperature When Off property).
- Most ovens only accept a remote start while Remote Enable is on at the oven.
- Temperatures are in &deg;F.

## Requirements

- Control4 OS 3.3.0 or later (tested on 4.3.0)
- A KitchenAid, Whirlpool, Maytag or Consul app account with the oven already set up and controllable from the app
- Remote Enable turned on at the oven to start cooks from Control4

## Installation

1. Download the `.c4z` files from the `c4z/` folder (newest version folder).
2. In Composer Pro, add the agent first: Agents > Add > Whirlpool Cloud Agent.
3. Set Brand, Cloud Region, Email and Password in the agent's Properties, then run the Sign In action.
4. Add one Whirlpool Oven driver per oven cavity to the room and pick the cavity in its Oven property.
5. Set the Mode Yes/No properties for the modes that cavity has, then refresh Navigators.
6. Optional: bind keypad buttons to the Oven Light button connections.
7. Optional: rename the Oven Control tile in Composer (for example "Upper Oven").

Upgrading an oven driver from before 2026.12.30.3: the updater installs it, but Control4 only creates the
Oven Control tile when a driver is added, so delete the oven driver and add it again to get the tile.

## Updates

Both drivers check this repo's `releases.json` shortly after start and every 6 hours.

- **Current Version / Server Version**: installed version and newest stable version.
- **Available Versions** + **Install Selected Version**: install any newer version, including betas.
- **Update to Latest Stable**: install the newest stable version.
- **Automatic Updates** (off by default) with **Stable Days**: installs a stable release once it has
  been stable that many days, between 2 and 5 AM; releases marked critical install at the next window.

Every download is checked against the sha256 in `releases.json`.

Confirmed on a CORE 3 (OS 4.3.0): the agent and both oven drivers updated from 2.0.0 to 2026.12.30.1
with Install Selected Version, keeping the sign-in and oven choices.

## Adding a new device or model

The code is split so new models can be added without touching the rest:

- **Agent** (`src/agent/driver.lua`): sign-in, oven discovery (`OVEN_MODELS` data model list), cloud
  REST and live-update protocol, and passing attributes to the oven drivers.
- **Oven driver** (`src/oven/driver.lua`): maps the oven's attributes to the thermostat and light proxies.
- **Mode table**: `MODES` at the top of `src/oven/driver.lua` &mdash; name, mode code, setpoint range and
  extra settings per mode (`food`, `easy`, `proof`, `probe`), with an `upper` override where the upper
  cavity uses different codes.

To add a model:

1. Install the drivers and set the agent's **Attribute Log** property to On.
2. Start each cook mode from the oven's panel or the brand app, and watch the agent's Lua output: it
   prints every attribute that changes. **Log Oven Attributes** prints the full attribute list.
3. Open an issue with the model number, what works, what doesn't, and that output. Remove serial
   numbers, MAC addresses and the appliance ID (SAID) before posting.
4. Or add the codes to `MODES` yourself, run the simulated tests, and open a pull request.

## Reporting problems

Open an issue with: driver versions, Control4 OS version, oven model number, what you expected, what
happened, and the Lua output with Debug Mode on. Remove anything personal (email, IP addresses,
serial numbers, appliance IDs) before posting.

## Building from source

A `.c4z` file is a zip of the driver folder:

```
cd src/agent && zip -r ../../whirlpool_cloud_agent.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
cd src/oven  && zip -r ../../whirlpool_oven.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
```

Simulated tests (Lua 5.1 with lua-cjson), from `src/`:

```
lua5.1 test_harness.lua agent oven
```

## Licence

Copyright 2026 THEORY. No open-source licence has been chosen for this code yet.

Cloud protocol details (endpoints, brand app client IDs, attribute names and the basic cook mode codes) come from
whirlpool-sixth-sense, copyright (c) 2020 Abílio Costa, MIT licence. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

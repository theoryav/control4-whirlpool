# Control4 drivers for Whirlpool-family connected ovens

Unofficial Control4 drivers for Wi-Fi wall ovens and ranges from the Whirlpool family of brands
(KitchenAid, Whirlpool, Maytag). An agent signs in to the brand's app account and talks to
Whirlpool's cloud. Each oven then appears in Control4 in one of two ways, your choice: as a thermostat
per oven cavity, or as one full-screen Oven Control page for the whole range.

> These drivers are unofficial. They are not made, endorsed or supported by Whirlpool Corporation
> or by Snap One / Control4. Whirlpool, KitchenAid, Maytag, Consul and product names are trademarks
> of their owners. Whirlpool's cloud API is not public and can change without notice.

## Drivers in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| Whirlpool Cloud Agent | `whirlpool_cloud_agent.c4z` | Agent | 2027.01.01.2 | beta | Signs in to the brand app account, finds the ovens, keeps one live-update connection to the cloud for all of them. Always needed |
| Whirlpool Oven | `whirlpool_oven.c4z` | thermostatV2 | 2027.01.01.2 | beta | **Option A.** One per oven cavity: cook modes as thermostat modes, oven temperature as the setpoint |
| Whirlpool Oven Control | `whirlpool_oven_control.c4z` | uibutton (web page) | 2027.01.01.2 | beta | **Option B.** One per range or wall oven: a full-screen Oven Control page with both ovens of a double oven |

Status is the release status the updater sees in `releases.json` (beta, release candidate or stable). `python3 tools/readme_status.py` checks this table against it, and `--fix` updates it.

**Choose one per oven: Whirlpool Oven or Whirlpool Oven Control, not both.** Both have the same cook
modes, Mode Yes/No and When Done settings, events, variables, programming commands, keypad light
buttons and an optional relay connection for the oven light.

Versions are dates: YYYY.MM.DD.N, where N counts builds made that day. Version 2026.12.30.1 is the
first release under the Whirlpool name. Earlier versions (1.x) were called KitchenAid Cloud Agent and
KitchenAid Oven. The file names changed, so it is added as a new driver rather than updated over a 1.x install.

## Features

- Cook modes: Bake, Convect Bake, Convect Roast, Convect Pastry, Probe Bake,
  Probe Convect Bake, Probe Convect Roast, Broil, Convect Broil, Air Fry, Keep Warm, Proof, Rapid Proof.
  A Yes/No property per mode hides the modes a cavity doesn't have.
- Setpoint range follows the selected mode (for example Broil 450&ndash;550&nbsp;&deg;F, Proof fixed at 100&nbsp;&deg;F).
- **Whirlpool Oven** (thermostat): cook modes as thermostat modes, cook time through Hold, probe target on the
  Extras page.
- **Whirlpool Oven Control** (page): Remote Start status, a range drawing (tap an oven to switch), each oven's
  own modes and temperature ranges, cook time, probe target (Probe modes), When cycle complete and the light.
  Its tile shows the oven's status (off, preheating, cooking, cook time done, door open, needs attention,
  offline; the busier oven on a double oven) and appears under Comfort once when the driver is added.
- Oven temperature, preheat / cooking state, door, oven light and Sabbath mode status.
- Oven light: optional relay connection for a relay-controlled light driver (so the light shows in the
  lighting interface), and keypad buttons (toggle, on, off with LED feedback). Both follow changes made at
  the oven, in the app or in Control4.
- Meat probe: target, probe temperature, plugged in / removed / target reached events.
- Cook time and a "When Done" choice per mode (Hold Temperature, Keep Warm, Turn Off).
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

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

### Page preview

<img src="docs/page-preview.png" alt="Oven Control page: left oven preheating, right oven on Convect Bake" width="420">

_Rendered with sample data._

## Tested equipment

Confirmed working on real hardware. Versions are the driver versions it was tested with.

| Brand | Model | Type | Firmware / app version | Driver version | Verified | Notes |
|---|---|---|---|---|---|---|
| KitchenAid | KFGC558JSS05 | 48" gas range, double oven (cloud data model `DDM_COOKING_U2_KADoubleGas_V2`) | Wi-Fi module 9.0.0 | Agent 1.0.x, oven 1.0.x &ndash; 1.1.x (KitchenAid-named builds) | Sign-in (KitchenAid app, North America), oven list, start and stop a cook, set temperature, current temperature, live updates | Cook mode, probe, cook time, "When done" and Sabbath codes were read from this oven while it was run from its own panel and app. The lower cavity has no Broil; the upper cavity's Broil is 450&ndash;550&nbsp;&deg;F and its Convect Bake / Convect Roast use different codes from the lower cavity's (handled per cavity). |
| KitchenAid | KFGC558JSS05 | (same range) | Wi-Fi module 9.0.0 | Agent 2026.12.31.1, Oven Control 2026.12.31.4 &ndash; 2026.12.31.5 | Oven Control: links through the agent, live status for both ovens, Remote Start status, oven light on/off from the page, the range drawing following each door (open/closed) and light | Installed with the updater, no re-add. |

Control4 controller tested: CORE 3 running OS 4.3.0

**The current builds are betas.** Cook control is the same code as the KitchenAid-named builds, renamed, with the updater and
Driver Hub add-ons. Starting a cook from the Oven Control page has not been confirmed yet.

## Untested or partly tested

These should work from the protocol, but nobody has confirmed them yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| Whirlpool, Maytag and Consul brands, and the Europe region | Untested | See Supported brands above. |
| Other oven models | Untested | Ovens are found by their cloud data model. A mode this driver doesn't know shows as "unrecognised cook mode" in the oven's Status. |
| Starting Convect Pastry, Probe, Proof, Rapid Proof and Sabbath Bake from Control4 | Untested | Codes come from the tested oven's own reports. |
| Oven Control: start, update and turn off from the page, tile status icons, the drawing's preheat / cooking / done / error states | Untested on hardware | Status, Remote Start, the page Light button and the drawing's doors and lights are confirmed (see above). |
| Oven light relay connection and keypad buttons | Untested on hardware | |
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
4. Add the oven driver you chose:
   - **Whirlpool Oven**: one per oven cavity; pick the cavity in its Oven property.
   - **Whirlpool Oven Control**: one per range or wall oven; pick the oven in its Oven property, name the
     ovens (Upper/Lower Oven Name) and set Lower Oven Side to match the range.
5. Set the Mode Yes/No properties for the modes each oven has, then refresh Navigators.
6. Optional, oven light in the lighting interface: add a relay-controlled light driver to the room (one
   that drives a light from a relay connection), then in Connections bind its relay to the oven driver's
   **Oven Light (relay)** connection (Whirlpool Oven Control has one per oven). Close = on, open = off.
7. Optional: bind keypad buttons to the Oven Light button connections.

### Upgrading from 2026.12.30.4 or earlier

- **Whirlpool Oven updates in place** (same file), but it no longer has its own Oven Light device or the
  Oven Control page.
  - Control4 does not remove devices on an update. An existing Oven Light keeps working for now, but it is
    no longer supported and may stop working in a later version. Bind a relay light to **Oven Light
    (relay)**, move lighting scenes and programming that used the old Oven Light to it, then remove the
    old one. A newly added Whirlpool Oven has no Oven Light device.
  - An Oven Control tile added with 2026.12.30.3 or .4 no longer opens. Hide it in Composer, or delete
    and re-add the oven driver.
- For the page, add **Whirlpool Oven Control** (new file, added as a new driver) and remove the Whirlpool
  Oven drivers for that oven, or keep them hidden if programming still uses them.

## Updates

All three drivers check this repo's `releases.json` shortly after start and every 6 hours.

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
- **Oven driver** (`src/oven/driver.lua`): maps one cavity's attributes to the thermostat proxy.
- **Oven Control driver** (`src/panel/driver.lua`, page in `src/panel/www/index.html`): both cavities on one page.
- **Mode table**: `MODES` at the top of `src/oven/driver.lua` and `src/panel/driver.lua` (keep them the same) &mdash; name, mode code, setpoint range and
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
cd src/panel && zip -r ../../whirlpool_oven_control.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
```

Simulated tests (Lua 5.1 with lua-cjson), from `src/`:

```
lua5.1 test_harness.lua agent oven panel
```

Documentation: each driver's Documentation tab (`src/<driver>/www/documentation.html`) is made by `python3 tools/docgen.py` from `src/<driver>/doc.yaml`, driver.xml and driver.lua. Edit doc.yaml, not the HTML. Run `python3 tools/docgen.py --check` before every build: it fails if any property, action, command, event, variable or connection is not documented, or if the version history doesn't match the driver's version.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.

Cloud protocol details (endpoints, brand app client IDs, attribute names and the basic cook mode codes) come from
whirlpool-sixth-sense, copyright (c) 2020 Abílio Costa, MIT licence. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

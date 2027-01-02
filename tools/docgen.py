#!/usr/bin/env python3
"""Build and check the Documentation page of every THEORY driver.

Each driver folder (src/<driver>/) holds driver.xml, driver.lua and doc.yaml.
doc.yaml has the words; driver.xml and driver.lua say what has to be documented.
This tool writes src/<driver>/www/documentation.html in one shared layout:

  title, version and summary          Setup
  extra sections from doc.yaml        Properties (every property, grouped by its header)
  Actions                             Programming: commands, events, conditionals, variables
  Ideas and examples
  Connections                         Troubleshooting
  Updates                             Driver Hub
  Technical reference                 Version history

  python3 tools/docgen.py            rebuild every page in this repo
  python3 tools/docgen.py --check    fail if a page is missing a property, action, command,
                                     event, conditional, variable or connection, if doc.yaml
                                     describes something the driver no longer has, or if a
                                     page is out of date. Run it before every build.

doc.yaml keys (all optional except summary):
  title, summary, setup, sections: [{heading, html}], troubleshooting, technical, history
  properties / actions / commands / events / conditionals / variables / connections:
      a map of name -> description (HTML). A '#' in a name stands for a number, so
      "Room # Name" covers Room 1 Name to Room 16 Name in one row.
  labels: {section: {name: shown name}} to show a row under another name (e.g. a prefix added in code).
  shown_when: {property name or pattern: condition HTML}. For a setting the driver hides
      while another setting leaves it unused (SetPropertyAttribs). The page adds
      "Shown only when <condition>." --check fails when driver.lua hides a property by a
      literal name that has no shown_when entry.
  ideas: list of {title, why, how}: the "Ideas and examples" section (required; placed after
      Programming). why = the real reason someone would want it; how = the events,
      variables, commands or properties to use, with names that exist in this driver.
      A sections entry with heading "Ideas and examples" is accepted instead.
  hub_actions: names of the Driver Hub reports (default: found in driver.lua)
  updates_extra: more about updates, added under the shared Updates text.
  no_updates / no_hub: true when the driver has no updater or Driver Hub add-on.
Shared rows (updater, debug, header labels) are described here and need nothing in doc.yaml.
"""
import argparse, glob, html, os, re, sys, xml.etree.ElementTree as ET

import yaml

CSS = """body{font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5;color:#222;max-width:880px;margin:16px}
h1{font-size:24px;margin:0 0 4px}h2{font-size:18px;margin-top:24px;padding-bottom:2px;border-bottom:1px solid #ccc}
h3{font-size:15px;margin:16px 0 6px}p.meta{color:#666;margin:0 0 10px}
table{border-collapse:collapse;width:100%;margin:6px 0}td,th{border:1px solid #ccc;padding:4px 6px;text-align:left;vertical-align:top}
th{background:#f0f0f0}tr.grp td{background:#f7f7f7;font-weight:bold}td.n{white-space:nowrap}
code{font-family:Consolas,monospace;font-size:14px}ul{padding-left:20px}nav{font-size:14px;color:#555;margin:8px 0 4px}
nav a{color:#2a5db0;text-decoration:none}.note{background:#f7f7f7;border-left:3px solid #999;padding:6px 10px}"""

STD_PROPS = {
    "Current Version": "Version installed now.",
    "Server Version": "Newest stable version on GitHub (after a check).",
    "Available Versions": "Every newer version on GitHub, beta included. Pick one, then run <b>Install Selected Version</b>.",
    "Automatic Updates": "On installs a stable release by itself once it has been stable for <b>Stable Days</b>, between 2 and 5 AM.",
    "Stable Days": "Days a release must have been stable before <b>Automatic Updates</b> installs it.",
    "Update Status": "Result of the last update check or install.",
    "Debug Mode": "On writes detailed lines to the Lua output window. Turns itself Off after 10 minutes.",
}
STD_ACTIONS = {
    "Check for Updates": "Checks GitHub now and fills <b>Server Version</b> and <b>Available Versions</b>.",
    "Install Selected Version": "Installs the version picked in <b>Available Versions</b>.",
    "Update to Latest Stable": "Installs the newest stable version.",
}
TYPES = {"STRING": "Text", "PASSWORD": "Password", "LABEL": "", "DEVICE_SELECTOR": "Device",
         "ROOM_SELECTOR": "Room", "COLOR_SELECTOR": "Color", "DYNAMIC_LIST": "List",
         "SCROLL": "Number", "LIST": "List", "RANGED_INTEGER": "Number", "RANGED_FLOAT": "Number",
         "INTEGER": "Number", "TIME": "Time"}
LINK_TYPES = {"1": "Control", "2": "Proxy", "4": "Audio", "5": "Video", "6": "Network", "7": "Room"}


def esc(s):
    return html.escape(s or "", quote=False)


def key_regex(k):
    r = re.escape(k).replace("\\#", r"(\d+)").replace("#", r"(\d+)")
    r = re.sub(r"\\\{.*?\\\}", "(.+)", r)
    return "^" + r + "$"


def is_pattern(k):
    return "#" in k or re.search(r"\{.+?\}", k) is not None


class Lookup:
    """Descriptions from doc.yaml, exact names first, then '#' patterns."""

    def __init__(self, table, std=None, rename=None):
        self.rename = rename or {}
        self.table = dict(std or {})
        self.table.update(table or {})
        self.used = set()

    def find(self, name):
        if name in self.table:
            self.used.add(name)
            v = self.table[name]
            if v and str(v).strip() not in ("TODO", ""):
                return name, v
        for k, v in self.table.items():
            if is_pattern(k) and re.match(key_regex(k), name):
                self.used.add(k)
                return k, v
        return None, None

    def shown_for(self, name):
        sw = getattr(self, "shown", None) or {}
        if name in sw:
            self.shown_used.add(name)
            return sw[name]
        for k, v in sw.items():
            if is_pattern(k) and re.match(key_regex(k), name):
                self.shown_used.add(k)
                return v
        return None

    def unused(self, std):
        return [k for k, v in self.table.items() if k not in self.used and k not in (std or {})
                and v and str(v).strip() != "TODO"]


def version_of(root):
    v = (root.findtext("version") or "").strip()
    m = re.fullmatch(r"(\d{4})(\d{2})(\d{2})(\d{2})", v)
    return f"{m[1]}.{m[2]}.{m[3]}.{int(m[4])}" if m else v


def lua_vars(lua):
    names = re.findall(r"AddVariable\(\s*[\"']([A-Za-z0-9_]+)[\"']", lua)
    names += re.findall(r"\{\s*[\"']([A-Z][A-Z0-9_]+)[\"']\s*,\s*[\"'][^\"']*[\"']\s*,\s*[\"'](?:STRING|BOOL|NUMBER|INT|FLOAT)[\"']", lua)
    out = []
    for n in names:
        if n not in out:
            out.append(n)
    return out


def values_of(p):
    t = p.findtext("type") or ""
    items = [i.text or "" for i in p.findall("items/item")]
    if t in ("LIST",) and items:
        if len(items) > 12:
            return f"{esc(items[0])} to {esc(items[-1])} ({len(items)} choices)"
        return " / ".join(esc(i) for i in items)
    if t.startswith("RANGED"):
        return f"{esc(p.findtext('minimum'))} to {esc(p.findtext('maximum'))}"
    return TYPES.get(t, esc(t.title()))


def param_text(c):
    out = []
    for pr in c.findall("params/param"):
        t = pr.findtext("type") or ""
        items = [i.text or "" for i in pr.findall("items/item")]
        v = ""
        if items:
            v = ": " + " / ".join(esc(i) for i in items)
        elif t.startswith("RANGED"):
            v = f": {esc(pr.findtext('minimum'))} to {esc(pr.findtext('maximum'))}"
        elif t:
            v = ": " + TYPES.get(t, t.title()).lower()
        out.append(f"<b>{esc(pr.findtext('name'))}</b>{v}")
    return "<br>".join(out) or "&mdash;"


def merge_label(key, names):
    if re.search(r"\{.+?\}", key):
        return re.sub(r"\{(.+?)\}", lambda m: "<i>" + esc(m[1]) + "</i>", esc(key))
    if "#" not in key:
        return esc(key)
    nums = [int(re.match(key_regex(key), n).group(1)) for n in names]
    lo, hi = min(nums), max(nums)
    return esc(key.replace("#", f"{lo} to {hi}" if lo != hi else str(lo), 1))


def rows(items, look, cols, missing, kind):
    """items: list of (name, extra_cells). Groups '#' patterns into one row."""
    order, groups = [], {}
    for name, cells in items:
        k, d = look.find(name)
        if k is None:
            missing.append(f"{kind}: {name}")
            k, d = name, None
        if k not in groups:
            cond = look.shown_for(name) if hasattr(look, "shown_for") else None
            groups[k] = [d, [], cells, cond]
            order.append(k)
        groups[k][1].append(name)
    out = []
    for k in order:
        d, names, cells, cond = groups[k]
        label = esc(look.rename[k]) if k in look.rename else merge_label(k, names)
        if d is not None and re.search(r"\{.+?\}", k):
            vals = [re.match(key_regex(k), n).group(1) for n in names]
            d = f"{d} One for each: {esc(', '.join(vals))}."
        if cond and d is not None and "Shown only when" not in str(d):
            d = f"{d} <i>Shown only when {cond}.</i>"
        out.append("<tr><td class=\"n\"><b>" + label + "</b></td>" + "".join(f"<td>{c}</td>" for c in cells)
                   + f"<td>{d if d is not None else '<i>Not documented.</i>'}</td></tr>")
    return out


def build(drv_dir, repo):
    xml_path = os.path.join(drv_dir, "driver.xml")
    root = ET.parse(xml_path).getroot()
    lua = open(os.path.join(drv_dir, "driver.lua"), encoding="utf-8").read()
    with open(os.path.join(drv_dir, "doc.yaml"), encoding="utf-8") as f:
        doc = yaml.safe_load(f) or {}
    has_upd = (os.path.exists(os.path.join(drv_dir, "theory_updater.lua")) or "UpdCheck" in open(xml_path, encoding="utf-8").read()) and not doc.get("no_updates")
    has_hub = os.path.exists(os.path.join(drv_dir, "hub_reporter.lua")) and not doc.get("no_hub")
    missing, stale = [], []
    name = doc.get("title") or root.findtext("name")
    ver = version_of(root)

    ren = doc.get("labels") or {}
    L = {k: Lookup(doc.get(k), s, ren.get(k)) for k, s in (("properties", STD_PROPS), ("actions", STD_ACTIONS),
          ("commands", None), ("events", None), ("conditionals", None), ("variables", None),
          ("connections", None))}

    shown = dict(doc.get("shown_when") or {})
    if has_upd:
        shown.setdefault("Stable Days", "<b>Automatic Updates</b> is On")
    L["properties"].shown, L["properties"].shown_used = shown, set()
    prop_names = [p.findtext("name") for p in root.findall("config/properties/property")]
    for hidden in sorted(set(re.findall(r"SetPropertyAttribs\s*,?\s*\(?\s*(?:C4\s*,\s*)?[\"']([^\"']+)[\"']", lua))):
        if hidden in prop_names and not L["properties"].shown_for(hidden):
            missing.append(f"shown_when: {hidden} (hidden in driver.lua)")

    sec = []  # (anchor, heading, html)

    def add(a, h, body):
        if body and body.strip():
            sec.append((a, h, body.strip()))

    add("setup", "Setup", doc.get("setup"))
    for i, s in enumerate(doc.get("sections") or []):
        add(f"s{i+1}", s["heading"], s["html"])

    # Properties, grouped by LABEL headers
    props = root.findall("config/properties/property")
    if props:
        out = ["<table><tr><th>Property</th><th>Values</th><th>Default</th><th>What it does</th></tr>"]
        batch = []

        def flush():
            out.extend(rows(batch, L["properties"], 3, missing, "property"))
            batch.clear()
        for p in props:
            n, t = p.findtext("name"), p.findtext("type")
            if t == "LABEL":
                flush()
                out.append(f"<tr class=\"grp\"><td colspan=\"4\">{esc(p.findtext('default') or n)}</td></tr>")
                continue
            ro = (p.findtext("readonly") or "").strip().lower() == "true"
            vals = "Read-only" if ro else values_of(p)
            dflt = "" if ro else esc(p.findtext("default"))
            batch.append((n, [vals, dflt]))
        flush()
        out.append("</table>")
        add("properties", "Properties", "\n".join(out))

    acts = root.findall(".//actions/action")
    if acts:
        out = ["<p>Buttons on the driver's Actions tab in Composer.</p>", "<table><tr><th>Action</th><th>What it does</th></tr>"]
        out += rows([(a.findtext("name"), []) for a in acts], L["actions"], 1, missing, "action")
        out.append("</table>")
        add("actions", "Actions", "\n".join(out))

    prog = []
    cmds = root.findall(".//commands/command")
    if cmds:
        prog += ["<h3>Commands</h3>", "<table><tr><th>Command</th><th>Parameters</th><th>What it does</th></tr>"]
        prog += rows([(c.findtext("name"), [param_text(c)]) for c in cmds], L["commands"], 2, missing, "command")
        prog.append("</table>")
    evs = root.findall("events/event")
    if evs:
        prog += ["<h3>Events</h3>", "<table><tr><th>Event</th><th>When it fires</th></tr>"]
        prog += rows([(e.findtext("name"), []) for e in evs], L["events"], 1, missing, "event")
        prog.append("</table>")
    conds = root.findall("conditionals/conditional")
    if conds:
        prog += ["<h3>Conditionals</h3>", "<table><tr><th>Conditional</th><th>True when</th></tr>"]
        prog += rows([(c.findtext("name"), []) for c in conds], L["conditionals"], 1, missing, "conditional")
        prog.append("</table>")
    vs = lua_vars(lua)
    for k in (doc.get("variables") or {}):
        if "#" in k:  # variables made at run time, e.g. CT_#_POWER
            pass
    if vs or doc.get("variables"):
        dyn = [k for k in (doc.get("variables") or {}) if is_pattern(k) or k.startswith("*")]
        prog += ["<h3>Variables</h3>", "<table><tr><th>Variable</th><th>What it holds</th></tr>"]
        prog += rows([(v, []) for v in vs], L["variables"], 1, missing, "variable")
        for k in dyn:
            if k not in L["variables"].used:
                L["variables"].used.add(k)
                lab = L["variables"].rename.get(k) or re.sub(r"\{(.+?)\}", r"<\1>", k.lstrip("*"))
                prog.append(f"<tr><td class=\"n\"><b>{esc(lab)}</b></td><td>{doc['variables'][k]}</td></tr>")
        prog.append("</table>")
    if doc.get("programming"):
        prog.insert(0, doc["programming"].strip())
    add("programming", "Programming", "\n".join(prog))
    ideas = doc.get("ideas")
    has_ideas_sec = any((x.get("heading") or "").strip().lower() == "ideas and examples" for x in (doc.get("sections") or []))
    if ideas:
        out = ["<p>Ways to use this driver, with the reasons behind them. Adjust the names and numbers to your project.</p>"]
        for it in ideas:
            out.append(f"<h3>{esc(it.get('title', ''))}</h3>")
            if it.get("why"):
                out.append(f"<p>{it['why']}</p>")
            if it.get("how"):
                out.append(f"<p><b>How:</b> {it['how']}</p>")
        add("ideas", "Ideas and examples", "\n".join(out))
    elif not has_ideas_sec:
        missing.append("ideas: no Ideas and examples section (add ideas: to doc.yaml)")

    conns = root.findall("connections/connection")
    if conns:
        out = ["<table><tr><th>ID</th><th>Connection</th><th>Type</th><th>What it is for</th></tr>"]
        items = []
        for c in conns:
            cls = ", ".join(sorted({x.text for x in c.iter("classname") if x.text}))
            kind = LINK_TYPES.get((c.findtext("type") or "").strip(), "")
            items.append((c.findtext("connectionname"), [esc(c.findtext("id")), esc(f"{kind} ({cls})" if cls else kind)]))
        # put the id first
        for r in rows(items, L["connections"], 3, missing, "connection"):
            m = re.match(r'<tr><td class="n"><b>(.*?)</b></td><td>(.*?)</td>(.*)', r)
            out.append(f"<tr><td class=\"n\">{m[2]}</td><td><b>{m[1]}</b></td>{m[3]}")
        out.append("</table>")
        if doc.get("connections_note"):
            out.append(doc["connections_note"].strip())
        add("connections", "Connections", "\n".join(out))

    add("troubleshooting", "Troubleshooting", doc.get("troubleshooting"))

    if has_upd:
        add("updates", "Updates", f"""<p>The driver checks <a href="https://github.com/theoryav/{repo}">github.com/theoryav/{repo}</a> for new releases. Versions are dates, YYYY.MM.DD.N (N counts the builds made that day). Run <b>Check for Updates</b> to see what is there: <b>Server Version</b> shows the newest stable release and <b>Available Versions</b> lists every newer one, beta included. Pick one and run <b>Install Selected Version</b>, or run <b>Update to Latest Stable</b>. <b>Automatic Updates</b> (Off by default) installs stable releases once they have been stable for <b>Stable Days</b> days, between 2 and 5 AM. A release marked critical installs in the next 2 to 5 AM window. Every download is checked against its SHA-256 before it is installed.</p>""" + (doc.get("updates_extra") or ""))
    if has_hub:
        ha = doc.get("hub_actions") or ", ".join(dict.fromkeys(re.findall(
            r"\{\s*id\s*=\s*['\"][a-z_]+['\"]\s*,\s*label\s*=\s*['\"]([^'\"]+)['\"]", lua)))
        ha_txt = f" Reports it offers the hub: {esc(ha)}." if ha else ""
        add("hub", "Driver Hub", f"""<p>When the Driver Hub agent is installed, this driver sends it its log, state and read-only reports, so an assistant can read them while the hub's server is on. Nothing is sent while the hub's server is off. Passwords, tokens and signed addresses are never sent, and device ids are shortened.{ha_txt}</p>""")
    add("technical", "Technical reference", doc.get("technical"))
    hist = doc.get("history")
    if isinstance(hist, list) and hist:
        top = str(hist[0]).split(":")[0].split(" ")[0]
        if top != ver:
            missing.append(f"version history: newest entry is {top}, driver is {ver}")
    if isinstance(hist, list):
        out = ["<table><tr><th>Version</th><th>Changes</th></tr>"]
        for h in hist:
            v, _, t = str(h).partition(": ")
            out.append(f"<tr><td class=\"n\">{v}</td><td>{t}</td></tr>")
        out.append("</table>")
        hist = "\n".join(out)
    add("history", "Version history", hist)

    for k, lk in L.items():
        std = STD_PROPS if k == "properties" else STD_ACTIONS if k == "actions" else None
        for u in lk.unused(std):
            stale.append(f"{k[:-1] if k.endswith('s') else k}: {u}")
    for k in shown:
        if not any(n == k or (is_pattern(k) and re.match(key_regex(k), n or "")) for n in prop_names):
            if k != "Stable Days":
                stale.append(f"shown_when: {k}")

    nav = " &middot; ".join(f'<a href="#{a}">{esc(h)}</a>' for a, h, _ in sec)
    body = "\n\n".join(f'<h2 id="{a}">{esc(h)}</h2>\n{b}' for a, h, b in sec)
    lic_line = (root.findtext("copyright") or "").strip()
    if "MIT" not in lic_line:
        missing.append("driver.xml <copyright> must carry the MIT licence line")
    lic = f'<p class="meta">{esc(lic_line)} See the LICENSE file in the source repository.</p>\n' if lic_line else ""
    page = f"""<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>{esc(name)}</title>
<style>{CSS}</style>
</head><body>
<!-- Made by tools/docgen.py from doc.yaml, driver.xml and driver.lua. Edit doc.yaml, not this file. -->
<h1>{esc(name)}</h1>
<p class="meta">THEORY &middot; Steven Stogrin &middot; version {esc(ver)}</p>
{doc['summary'].strip()}
<nav>{nav}</nav>

{body}

{lic}</body></html>
"""
    return page, missing, stale


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--repo", default=None, help="GitHub repo name (default: this folder's name)")
    ap.add_argument("root", nargs="?", default=".")
    a = ap.parse_args()
    repo = a.repo or os.path.basename(os.path.abspath(a.root))
    bad = False
    for y in sorted(glob.glob(os.path.join(a.root, "src", "*", "doc.yaml"))):
        d = os.path.dirname(y)
        page, missing, stale = build(d, repo)
        out = os.path.join(d, "www", "documentation.html")
        rel = os.path.relpath(d, a.root)
        cur = open(out, encoding="utf-8").read() if os.path.exists(out) else ""
        for m in missing:
            print(f"{rel}: not documented: {m}")
        for s in stale:
            print(f"{rel}: doc.yaml describes something the driver does not have: {s}")
        bad |= bool(missing or stale)
        if a.check:
            if cur != page:
                print(f"{rel}: www/documentation.html is out of date (run tools/docgen.py)")
                bad = True
        elif cur != page:
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with open(out, "w", encoding="utf-8") as f:
                f.write(page)
            print(f"wrote {os.path.relpath(out, a.root)}")
    for x in sorted(glob.glob(os.path.join(a.root, "src", "*", "driver.xml"))):
        if not os.path.exists(os.path.join(os.path.dirname(x), "doc.yaml")):
            print(f"{os.path.relpath(os.path.dirname(x), a.root)}: no doc.yaml")
            bad = True
    if a.check:
        print("docs check: " + ("FAILED" if bad else "ok"))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()

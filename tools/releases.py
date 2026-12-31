#!/usr/bin/env python3
"""Maintain releases.json for a THEORY driver family repo.

  add      python3 releases.py add --manifest releases.json --release 1.16.0 --status beta \
               --url-base https://raw.githubusercontent.com/OWNER/REPO/main/c4z/1.16.0 \
               example_bridge.c4z example_device.c4z [--notes "..."]
           Adds (or replaces) a release. Each file's version is read from DRIVER_VERSION in
           its driver.lua; its sha256 is computed. Stable/critical releases get
           stable_since = today (UTC).
  status   python3 releases.py status --manifest releases.json --release 1.16.0 --status stable
           Changes a release's status (alpha, beta, rc, stable, critical, withdrawn).
           Becoming stable/critical sets stable_since = today unless it already had one.
  list     python3 releases.py list --manifest releases.json
"""
import argparse, datetime, hashlib, json, os, re, sys, zipfile

STABLE = {"stable", "critical"}
KNOWN = {"alpha", "beta", "rc", "stable", "critical", "withdrawn"}


def today():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")


def load(path):
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    return {"family": "", "releases": []}


def save(path, m):
    m["releases"].sort(key=lambda r: [int(x) for x in re.findall(r"\d+", r["version"])], reverse=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2)
        f.write("\n")


def c4z_version(path):
    with zipfile.ZipFile(path) as z:
        lua = z.read("driver.lua").decode("utf-8", "replace")
    m = re.search(r"DRIVER_VERSION\s*=\s*['\"]([^'\"]+)['\"]", lua)
    if not m:
        sys.exit(f"{path}: no DRIVER_VERSION in driver.lua")
    return m.group(1)


def cmd_add(a):
    m = load(a.manifest)
    if a.family:
        m["family"] = a.family
    if a.status not in KNOWN:
        print(f"warning: unknown status {a.status!r} (drivers will never auto-install it)")
    files = {}
    for p in a.files:
        name = os.path.basename(p)
        with open(p, "rb") as f:
            data = f.read()
        if data[:2] != b"PK":
            sys.exit(f"{p} is not a .c4z")
        files[name] = {"version": c4z_version(p), "url": a.url_base.rstrip("/") + "/" + name,
                       "sha256": hashlib.sha256(data).hexdigest()}
    rel = {"version": a.release, "status": a.status, "critical": a.status == "critical",
           "published": today(), "stable_since": today() if a.status in STABLE else None,
           "notes": a.notes or "", "files": files}
    m["releases"] = [r for r in m["releases"] if r["version"] != a.release] + [rel]
    save(a.manifest, m)
    print(f"added {a.release} ({a.status}): " + ", ".join(f"{n} {v['version']}" for n, v in files.items()))


def cmd_status(a):
    m = load(a.manifest)
    for r in m["releases"]:
        if r["version"] == a.release:
            r["status"] = a.status
            r["critical"] = a.status == "critical"
            if a.status in STABLE and not r.get("stable_since"):
                r["stable_since"] = today()
            save(a.manifest, m)
            print(f"{a.release} is now {a.status} (stable_since {r.get('stable_since')})")
            return
    sys.exit(f"release {a.release} not found")


def cmd_list(a):
    for r in load(a.manifest)["releases"]:
        print(f"{r['version']:10} {r['status']:10} stable_since={r.get('stable_since')}  " +
              ", ".join(f"{n} {v['version']}" for n, v in r["files"].items()))


p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
sub = p.add_subparsers(dest="cmd", required=True)
s = sub.add_parser("add"); s.add_argument("--manifest", required=True); s.add_argument("--release", required=True)
s.add_argument("--status", required=True); s.add_argument("--url-base", required=True)
s.add_argument("--family"); s.add_argument("--notes"); s.add_argument("files", nargs="+"); s.set_defaults(f=cmd_add)
s = sub.add_parser("status"); s.add_argument("--manifest", required=True); s.add_argument("--release", required=True)
s.add_argument("--status", required=True); s.set_defaults(f=cmd_status)
s = sub.add_parser("list"); s.add_argument("--manifest", required=True); s.set_defaults(f=cmd_list)
a = p.parse_args()
a.f(a)

#!/usr/bin/env python3
"""Build docs/icons.png: one labelled overview of every icon in a driver repo.

Reads releases.json, takes the newest published (not withdrawn) build of each
driver file, opens the .c4z and draws its icons:
  - Composer icons (device_sm / device_lg)
  - Navigator tile icons, one per name (largest size shown, all sizes listed)

Usage:  python3 tools/icon_sheet.py [repo_dir] [--out docs/icons.png]
Needs Pillow. Prints nothing private: it only draws images and file names.
"""
import argparse, hashlib, io, json, os, re, sys, zipfile
from PIL import Image, ImageDraw, ImageFont

SKIP_STATUS = {"withdrawn", "alpha"}
BG = (27, 32, 56)
CARD = (39, 46, 77)
TEXT = (225, 228, 240)
DIM = (150, 158, 185)
TILE = 120          # navigator icon draw size
PAD = 20
COLS = 7
SIZE_RE = re.compile(r"^(.*?)[_-](\d{2,4}|sm|lg|small|large)$", re.I)


def font(size, bold=False):
    name = "DejaVuSans-Bold.ttf" if bold else "DejaVuSans.ttf"
    for d in ("/usr/share/fonts/truetype/dejavu", "/Library/Fonts", "C:/Windows/Fonts"):
        p = os.path.join(d, name)
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()


def vkey(v):
    return tuple(int(x) if x.isdigit() else 0 for x in re.split(r"[.\-]", str(v)))


def published_c4z(repo):
    """{file name: (version, path)} for the newest published build of each file."""
    m = json.load(open(os.path.join(repo, "releases.json")))
    rels = m.get("releases", m) if isinstance(m, dict) else m
    best = {}
    for r in rels:
        if str(r.get("status", "")).lower() in SKIP_STATUS:
            continue
        files = r.get("files") or []
        names = list(files.keys()) if isinstance(files, dict) else \
            [f.get("name") or os.path.basename(f.get("url", "")) for f in files]
        for n in names:
            p = os.path.join(repo, "c4z", r["version"], n)
            if not os.path.exists(p):
                continue
            if n not in best or vkey(r["version"]) > vkey(best[n][0]):
                best[n] = (r["version"], p)
    return best


def driver_name(z):
    try:
        x = z.read("driver.xml").decode("utf-8", "replace")
        m = re.search(r"<name>\s*([^<]+?)\s*</name>", x)
        return m.group(1) if m else None
    except KeyError:
        return None


def collect(path):
    z = zipfile.ZipFile(path)
    composer, tiles, seen = [], {}, set()
    for n in sorted(z.namelist()):
        if not n.lower().endswith((".png", ".gif", ".jpg", ".jpeg")):
            continue
        data = z.read(n)
        h = hashlib.sha1(data).hexdigest()
        if h in seen:
            continue
        seen.add(h)
        try:
            img = Image.open(io.BytesIO(data)).convert("RGBA")
        except Exception:
            continue
        stem = os.path.splitext(os.path.basename(n))[0]
        folder = os.path.dirname(n)
        if stem.lower() in ("device_sm", "device_lg") and folder.lower().endswith("icons"):
            composer.append((stem, img))
            continue
        m = SIZE_RE.match(stem)
        base, size = (m.group(1), m.group(2)) if m else (stem, str(max(img.size)))
        sub = os.path.relpath(folder, "www/icons") if folder.startswith("www/icons") else folder
        key = base
        tiles.setdefault(key, []).append((size, img))
    return driver_name(z), composer, tiles


def pick(variants):
    def score(v):
        s = max(v[1].size)
        return (s <= 300, s) if s <= 300 else (False, -s)
    return max(variants, key=score)[1]


def size_label(variants):
    sizes = sorted({max(v[1].size) for v in variants})
    if len(sizes) > 3:
        return f"{sizes[0]} to {sizes[-1]} px ({len(sizes)} sizes)"
    return ", ".join(map(str, sizes)) + " px"


def render(drivers, out):
    f_h, f_l, f_s = font(22, True), font(14), font(12)
    width = PAD * 2 + COLS * (TILE + PAD) - PAD
    blocks = []
    for d in drivers:
        rows_tiles = (len(d["tiles"]) + COLS - 1) // COLS
        h = 40 + (90 if d["composer"] else 0) + (18 if d["tiles"] else 0) + rows_tiles * (TILE + 60) + (0 if d["tiles"] or d["composer"] else 30) + PAD
        blocks.append(h)
    img = Image.new("RGB", (width, sum(blocks) + PAD), BG)
    dr = ImageDraw.Draw(img)
    y = PAD
    for d, h in zip(drivers, blocks):
        dr.text((PAD, y), d["title"], font=f_h, fill=TEXT)
        dr.text((PAD, y + 26), d["sub"], font=f_s, fill=DIM)
        y += 48
        if not d["composer"] and not d["tiles"]:
            dr.text((PAD, y), "No custom icons: uses Control4's built-in icons.", font=f_l, fill=DIM)
            y += h - 48
            continue
        if d["composer"]:
            x = PAD
            dr.text((x, y), "Composer", font=f_s, fill=DIM)
            x += 90
            for stem, im in d["composer"]:
                s = max(im.size)
                scale = max(1, min(4, 64 // max(1, s))) if s < 64 else 1
                show = im.resize((im.width * scale, im.height * scale), Image.NEAREST) if scale > 1 else im
                if max(show.size) > 64:
                    show = show.copy(); show.thumbnail((64, 64))
                img.paste(show, (x, y), show)
                dr.text((x + 72, y + 20), f"{stem} ({im.width}x{im.height})", font=f_s, fill=TEXT)
                x += 72 + 170
            y += 90
        if d["tiles"]:
            dr.text((PAD, y - 2), "Navigator tile icons (states)", font=f_s, fill=DIM)
            y += 18
        for i, (key, variants) in enumerate(sorted(d["tiles"].items())):
            cx = PAD + (i % COLS) * (TILE + PAD)
            cy = y + (i // COLS) * (TILE + 60)
            dr.rounded_rectangle((cx, cy, cx + TILE, cy + TILE), 14, fill=CARD)
            im = pick(variants).copy()
            im.thumbnail((TILE - 12, TILE - 12))
            img.paste(im, (cx + (TILE - im.width) // 2, cy + (TILE - im.height) // 2), im)
            dr.text((cx, cy + TILE + 6), key[:18], font=f_l, fill=TEXT)
            dr.text((cx, cy + TILE + 26), size_label(variants), font=f_s, fill=DIM)
        y += ((len(d["tiles"]) + COLS - 1) // COLS) * (TILE + 60) + PAD
    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
    img.save(out, optimize=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("repo", nargs="?", default=".")
    ap.add_argument("--out", default=None)
    a = ap.parse_args()
    out = a.out or os.path.join(a.repo, "docs", "icons.png")
    drivers = []
    for fname, (ver, path) in sorted(published_c4z(a.repo).items()):
        name, composer, tiles = collect(path)
        drivers.append({"title": name or fname, "sub": f"{fname}  ·  {ver}", "composer": composer, "tiles": tiles})
    if not drivers:
        sys.exit("no published .c4z found")
    render(drivers, out)
    for d in drivers:
        print(f"{d['sub']}: {len(d['composer'])} Composer, {len(d['tiles'])} tile icons")
    print("wrote", out)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Builds OpenSourceLicenses.json, the data behind the About window's "Open-source licenses" list.

  make_licenses_bundle.py --out FILE --bundle <Contents/Resources>   (make_app.sh: reads the texts that ship)
  make_licenses_bundle.py --out FILE --repo <repo root>              (gates and dev runs: reads the source copies)

NOTICES.txt decides which components exist: every non-indented line holding " — " is one (its leading name is the key);
the indented lines under it are its notes. licenses/components.json adds display name, version, copyright, link and the
license text files. A component NOTICES names but components.json lacks, a key no NOTICES line uses, or a missing text
file stops the build, so the list cannot drift from what ships. A line saying "not shipped" is a build tool and is left out.
"""
import argparse, json, os, re, sys

here = os.path.dirname(os.path.abspath(__file__))
root = os.path.dirname(here)
ap = argparse.ArgumentParser()
ap.add_argument("--out", required=True)
g = ap.add_mutually_exclusive_group(required=True)
g.add_argument("--bundle")
g.add_argument("--repo")
ap.add_argument("--notices", default=os.path.join(root, "NOTICES.txt"))
ap.add_argument("--components", default=os.path.join(root, "licenses", "components.json"))
a = ap.parse_args()

def parse_notices(path):
    entries, cur = [], None
    for n, line in enumerate(open(path, encoding="utf-8").read().splitlines()):
        if not line.strip():
            continue
        if line[0] not in " \t":
            if n == 0 or " — " not in line:
                cur = None
                continue
            parts = line.split(" — ")
            cur = {"notices": parts[0].strip(), "license": parts[1].strip() if len(parts) > 1 else "", "line": line, "notes": []}
            m = re.search(r"https?://[^\s,;)]+", line)
            cur["url"] = m.group(0).rstrip(".") if m else ""
            entries.append(cur)
        elif cur is not None:
            cur["notes"].append(line.strip())
    return entries

def read(spec):
    base = a.bundle if a.bundle else a.repo
    p = os.path.join(base, spec["bundle"] if a.bundle else spec["repo"])
    if not os.path.isfile(p):
        sys.exit("make_licenses_bundle: missing text file %s" % p)
    return {"title": spec["title"], "text": open(p, encoding="utf-8", errors="replace").read().strip()}

meta = json.load(open(a.components, encoding="utf-8"))
comps = meta["components"]
entries = [e for e in parse_notices(a.notices) if "not shipped" not in e["line"]]
used = set()
out = []
for e in entries:
    c = comps.get(e["notices"])
    if c is None:
        sys.exit("make_licenses_bundle: NOTICES.txt names '%s' but licenses/components.json has no entry for it" % e["notices"])
    used.add(e["notices"])
    out.append({"name": c.get("display", e["notices"]), "notices": e["notices"], "version": c.get("version", ""),
                "license": e["license"], "copyright": c.get("copyright", ""), "url": c.get("url", e["url"]),
                "notes": " ".join(e["notes"]), "texts": [read(t) for t in c.get("texts", [])]})
stale = set(comps) - used
if stale:
    sys.exit("make_licenses_bundle: components.json keys not in NOTICES.txt: %s" % sorted(stale))
doc = {"components": out, "own": [read(t) for t in meta.get("own", [])]}
os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
json.dump(doc, open(a.out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
print("OpenSourceLicenses.json: %d components, %d own texts" % (len(out), len(doc["own"])))

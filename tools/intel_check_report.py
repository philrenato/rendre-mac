#!/usr/bin/env python3
"""Turns the zip a Rendre Intel Check run returns into a short markdown report: pass or fail per item against the
arm64 reference run (tools/intel_check_reference.zip, made by the same app on an Apple-silicon Mac).

  python3 -I tools/intel_check_report.py RETURNED.zip [--reference REF.zip] [-o report.md]

Pass means the item ran and matched the reference within the stated tolerance. WARN means it ran but differs or is slow.
FAIL means it did not run, returned NaN, or differs by more than the tolerance. Nothing here says a feature is supported:
the report is the evidence for that decision, one machine at a time."""
import argparse, io, json, os, struct, sys, zipfile, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
IMG_WARN, IMG_FAIL = 3.0, 12.0        # mean absolute difference of 8-bit channels, 0-255
MEAN_WARN, MEAN_FAIL = 0.05, 0.20     # relative difference of the mean linear value


def load_zip(path):
    z = zipfile.ZipFile(path)
    names = z.namelist()
    root = ""
    for n in names:
        if n.endswith("report.json"):
            root = n[: -len("report.json")]
            break
    if not root and "report.json" not in names:
        sys.exit(f"{path}: no report.json inside")
    rep = json.loads(z.read(root + "report.json"))
    return z, root, rep


def png_pixels(data):
    """(width, height, channels, bytes) of an 8-bit, non-interlaced PNG."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    pos, idat, w = 8, b"", None
    while pos < len(data):
        n, typ = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if typ == b"IHDR":
            w, h, depth, ctype, _, _, inter = struct.unpack(">IIBBBBB", body)
            if depth != 8 or inter != 0 or ctype not in (2, 6):
                raise ValueError("unsupported PNG layout")
            ch = 3 if ctype == 2 else 4
        elif typ == b"IDAT":
            idat += body
        pos += 12 + n
    raw = zlib.decompress(idat)
    stride = w * ch
    out = bytearray(h * stride)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        f = raw[p]; p += 1
        line = bytearray(raw[p:p + stride]); p += stride
        if f == 1:
            for i in range(ch, stride): line[i] = (line[i] + line[i - ch]) & 255
        elif f == 2:
            for i in range(stride): line[i] = (line[i] + prev[i]) & 255
        elif f == 3:
            for i in range(stride):
                a = line[i - ch] if i >= ch else 0
                line[i] = (line[i] + ((a + prev[i]) >> 1)) & 255
        elif f == 4:
            for i in range(stride):
                a = line[i - ch] if i >= ch else 0
                b = prev[i]; c = prev[i - ch] if i >= ch else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 255
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, ch, bytes(out)


def image_diff(a, b):
    """Mean absolute 8-bit difference over the color channels, or None when the pictures differ in size."""
    wa, ha, ca, pa = a
    wb, hb, cb, pb = b
    if (wa, ha) != (wb, hb):
        return None
    total = n = 0
    for y in range(ha):
        for x in range(wa):
            ia, ib = (y * wa + x) * ca, (y * wb + x) * cb
            total += abs(pa[ia] - pb[ib]) + abs(pa[ia + 1] - pb[ib + 1]) + abs(pa[ia + 2] - pb[ib + 2])
            n += 3
    return total / max(n, 1)


def get_image(z, root, rel):
    try:
        return png_pixels(z.read(root + rel))
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("zip")
    ap.add_argument("--reference", default=os.path.join(HERE, "intel_check_reference.zip"))
    ap.add_argument("-o", "--out")
    a = ap.parse_args()
    z, root, rep = load_zip(a.zip)
    rz, rroot, ref = load_zip(a.reference) if os.path.exists(a.reference) else (None, "", None)

    lines, tally = [], {"PASS": 0, "WARN": 0, "FAIL": 0, "SKIP": 0}

    def item(status, text):
        tally[status] += 1
        lines.append(f"- **{status}** {text}")

    m = rep.get("machine", {})
    lines.append("# Rendre Intel check report\n")
    lines.append(f"{m.get('model', '?')}, {m.get('cpu', '?')}, {m.get('cores', '?')} cores, "
                 f"{m.get('memoryBytes', 0) / 2**30:.0f} GB, macOS {m.get('macOS', '?')} ({m.get('macOSBuild', '?')}), "
                 f"binary slice {m.get('slice', '?')}{' under Rosetta' if m.get('underRosetta') else ''}.  ")
    k = rep.get("kit", {})
    lines.append(f"Run {k.get('started', '?')}, {rep.get('elapsedSeconds', 0) / 60:.1f} minutes.\n")
    if ref:
        rm = ref.get("machine", {})
        lines.append(f"Reference: {rm.get('model', '?')}, {rm.get('cpu', '?')}, {rm.get('slice', '?')}.\n")
    else:
        lines.append("No reference found: image and count comparisons are skipped.\n")

    lines.append("## GPUs\n")
    lines.append("| # | GPU | memory | ray tracing | Metal 3 | working set | max buffer | profile |")
    lines.append("|---|-----|--------|-------------|---------|-------------|------------|---------|")
    for d in rep.get("devices", []):
        lines.append(f"| {d['index']} | {d['name']}{' (no display, not tested)' if d.get('headless') else ''} | "
                     f"{'unified' if d.get('hasUnifiedMemory') else 'own'} | {'yes' if d.get('supportsRaytracing') else 'no'} | "
                     f"{'yes' if d.get('metal3') else 'no'} | {d.get('recommendedMaxWorkingSetSize', 0) / 2**30:.1f} GiB | "
                     f"{d.get('maxBufferLength', 0) / 2**30:.2f} GiB | {d.get('profile', '?')} |")
    for ad in rep.get("displayAdapters", []):
        if ad.get("sppci_model"):
            lines.append(f"\nAdapter: {ad.get('sppci_model')}, VRAM {ad.get('spdisplays_vram') or ad.get('spdisplays_vram_shared') or '?'}, "
                         f"{ad.get('spdisplays_metal') or ad.get('spdisplays_mtlgpufamilysupport') or ''}")

    if rep.get("cache") is not None:
        lines.append("\n## Second launch (kit 2)\n")
        sec = lambda d: d.get("totalSeconds", 0) if d else 0
        for g in rep["cache"]:
            head = f"GPU {g['gpu']} {g.get('name', '?')}{' (Rendre draws with it)' if g.get('drawsWith') else ''}, {g.get('kernel', '?')} kernel"
            c, re_, asv, fa = g.get("cold", {}), g.get("relaunch", {}), g.get("archiveSave", {}), g.get("fromArchive", {})
            if not c.get("ok"):
                item("FAIL", f"{head}: first compile {c.get('error', 'no result')}"); continue
            item("PASS", f"{head}: first compile {sec(c):.1f} s (library {c.get('librarySeconds', 0):.1f}, pipelines {', '.join(f'{k} {v:.1f}' for k, v in c.get('pipelineSeconds', {}).items())})")
            if re_.get("ok"):
                ratio = sec(re_) / max(sec(c), 1e-6)
                kept = sec(re_) < max(0.25 * sec(c), 2.0)
                item("PASS" if kept else "WARN", f"{head}: second launch {sec(re_):.1f} s ({ratio:.0%} of the first) "
                     + ("- the system cache keeps it" if kept else "- a relaunch compiles again"))
            else:
                item("FAIL", f"{head}: second launch {re_.get('error', 'no result')}")
            if asv.get("ok"):
                item("PASS", f"{head}: archive saved, {asv.get('bytes', 0) / 1e6:.1f} MB, add {sum(asv.get('addSeconds', {}).values()):.1f} s")
            else:
                item("FAIL", f"{head}: archive not saved: {asv.get('error', '?')}")
            if fa.get("ok"):
                item("PASS" if sec(fa) < 10 else "WARN", f"{head}: new process from the archive {sec(fa):.2f} s (library {fa.get('librarySeconds', 0):.2f}, load {fa.get('archiveLoadSeconds', 0):.2f})")
            else:
                item("FAIL", f"{head}: from the archive: {fa.get('error', 'no result')}")
            rs = g.get("renders", [])
            if len(rs) == 2 and all(r.get("ok") for r in rs):
                m1, m2 = rs[0].get("meanLinear", 0), rs[1].get("meanLinear", 0)
                same = abs(m1 - m2) <= 1e-4 * max(abs(m1), 1e-6)
                item("PASS" if same else "FAIL", f"{head}: archive picture mean {m2:.4f} vs first compile {m1:.4f}; {rs[1].get('gpuMsPerFrame', 0):.1f} / {rs[0].get('gpuMsPerFrame', 0):.1f} ms a frame")
            elif rs:
                item("FAIL", f"{head}: pictures: {[r.get('error') for r in rs if not r.get('ok')]}")

    lines.append("\n## Kernel compiles\n")
    refc = {}
    if ref:
        for c in ref.get("compile", []):
            if "variant" in c and "totalSeconds" in c:
                refc.setdefault(c["variant"], c)
    for c in rep.get("compile", []):
        v = c.get("variant")
        if v == "oidn-metal-device":
            item("PASS" if c.get("ok") else "WARN", f"GPU {c['gpu']}: OIDN Metal wrapper on this queue {'made (the Denoiser section says whether OIDN runs on it)' if c.get('ok') else 'not available: ' + str(c.get('error', ''))}")
            continue
        if c.get("skippedBecauseSlow"):
            item("SKIP", f"GPU {c['gpu']} {v}: left out, the first kernel was slow")
            continue
        t = c.get("totalSeconds", 0)
        if not c.get("ok"):
            item("FAIL", f"GPU {c['gpu']} {v} kernel: {'timed out' if c.get('timedOut') else 'skipped' if c.get('skipped') else 'did not compile'} "
                         f"({str(c.get('error', ''))[:160]})")
        else:
            r = refc.get(v)
            slow = t > 180
            item("WARN" if slow else "PASS", f"GPU {c['gpu']} {v} kernel: compiled in {t:.1f} s (library {c.get('librarySeconds', 0):.1f}, "
                 + ", ".join(f"{k2} {v2:.1f}" for k2, v2 in c.get("pipelineSeconds", {}).items())
                 + f"), language {c.get('languageFamily', '?')}" + (f"; arm64 reference {r['totalSeconds']:.1f} s" if r else ""))

    lines.append("\n## Renders\n")
    refr = {}
    if ref:
        for r in ref.get("renders", []):
            if r.get("ok"):
                refr[(r["variant"], r["scene"])] = r
    byscene = {}
    for r in rep.get("renders", []):
        if str(r.get("variant", "")).endswith("+paint"):
            continue
        key = (r.get("variant"), r.get("scene"))
        label = f"GPU {r.get('gpu')} {r.get('variant')} {r.get('scene')}"
        if not r.get("ok"):
            item("FAIL", f"{label}: {str(r.get('error', 'did not run'))[:200]}")
            continue
        notes = [f"{r['gpuMsPerFrame']:.1f} ms a frame", f"{r['triangles']} triangles",
                 f"set-up {r.get('setupSeconds', 0):.1f} s", f"{r.get('residentBytes', 0) / 2**20:.0f} MB resident on the GPU"]
        status = "PASS"
        if r.get("nanCount", 0) > 0:
            status = "FAIL"; notes.append(f"{r['nanCount']} NaN values")
        rr = refr.get(key)
        if rr:
            rel = abs(r["meanLinear"] - rr["meanLinear"]) / max(abs(rr["meanLinear"]), 1e-6)
            if rel > MEAN_FAIL: status = "FAIL"
            elif rel > MEAN_WARN and status == "PASS": status = "WARN"
            notes.append(f"mean differs {rel * 100:.1f}% from arm64")
            img, rimg = get_image(z, root, r["image"]) if r.get("image") else None, get_image(rz, rroot, rr["image"]) if rr.get("image") else None
            if img and rimg:
                dd = image_diff(img, rimg)
                if dd is None:
                    notes.append("picture size differs"); status = "FAIL"
                else:
                    notes.append(f"picture differs {dd:.2f}/255 from arm64")
                    if dd > IMG_FAIL: status = "FAIL"
                    elif dd > IMG_WARN and status == "PASS": status = "WARN"
        byscene.setdefault((r.get("gpu"), r.get("scene")), {})[r.get("variant")] = r
        item(status, f"{label}: " + ", ".join(notes))
    # the two intersection paths on the same machine should agree
    for (gpu, scene), vs in sorted(byscene.items(), key=lambda kv: (str(kv[0][0]), kv[0][1])):
        if "rt-lean" in vs and "bvh-size" in vs and vs["rt-lean"].get("image") and vs["bvh-size"].get("image"):
            ia, ib = get_image(z, root, vs["rt-lean"]["image"]), get_image(z, root, vs["bvh-size"]["image"])
            dd = image_diff(ia, ib) if ia and ib else None
            if dd is not None:
                item("PASS" if dd <= IMG_WARN else "WARN" if dd <= IMG_FAIL else "FAIL", f"GPU {gpu} {scene}: ray tracing and BVH pictures differ {dd:.2f}/255")
        if "bvh-default" in vs and "bvh-size" in vs:
            a1, a2 = vs["bvh-size"]["gpuMsPerFrame"], vs["bvh-default"]["gpuMsPerFrame"]
            lines.append(f"  - GPU {gpu} {scene}: size-optimized {a1:.1f} ms a frame, default {a2:.1f} ms ({(a1 / a2 - 1) * 100:+.0f}%)")

    lines.append("\n## Features (each result decides what stays on)\n")
    ft = rep.get("features", {})
    mv = ft.get("moveParts", {})
    if mv.get("ok"):
        acc = mv.get("accelBuildSeconds")
        item("PASS", f"moving parts (Explodre, Gumball): BVH build {mv['bvhBuildSeconds'] * 1000:.0f} ms for {mv['triangles']} triangles"
             + (f", ray-tracing structure rebuild {min(acc) * 1000:.0f} ms" if acc else ", no hardware ray tracing"))
    else:
        item("FAIL", f"moving parts: {str(mv.get('error', 'no result'))[:160]}")
    wg = ft.get("wrigglerWebGL", {})
    item("PASS" if wg.get("ok") else "FAIL", f"Wriggler's web view: WebGL 2 {'on ' + str(wg.get('renderer')) if wg.get('ok') else 'failed: ' + str(wg.get('error', wg.get('renderer', '')))}")
    for r in rep.get("renders", []):
        if str(r.get("variant", "")).endswith("+paint"):
            base = next((x for x in rep["renders"] if x.get("gpu") == r.get("gpu") and x.get("variant") == r["variant"][:-6] and x.get("scene") == "object"), None)
            if r.get("ok") and base and base.get("ok"):
                changed = abs(r["meanLinear"] - base["meanLinear"]) / max(abs(base["meanLinear"]), 1e-6)
                item("PASS" if changed > 0.01 and r.get("nanCount", 0) == 0 else "FAIL", f"GPU {r['gpu']} {r['variant']}: painting changes the picture {changed * 100:.0f}%")
            else:
                item("FAIL", f"GPU {r.get('gpu')} {r.get('variant')}: {str(r.get('error', 'did not run'))[:160]}")
        if r.get("ok") and r.get("scene") == "object" and "hasRegionBox" in r and "+paint" not in str(r.get("variant")):
            item("PASS" if r["hasRegionBox"] else "WARN", f"GPU {r['gpu']} {r['variant']}: Region Render {'supported by the kernel' if r['hasRegionBox'] else 'not in this kernel (whole frames only)'}")

    lines.append("\n## Denoiser\n")
    dn = rep.get("denoise", {})
    for name in ("cpu", "metal"):
        r = dn.get(name, {})
        if r.get("ok"):
            item("PASS", f"{name} device: {r.get('seconds', 0):.2f} s for {dn.get('width')}x{dn.get('height')}")
        else:
            item("FAIL" if name == "cpu" else "WARN", f"{name} device: {str(r.get('error', 'no result'))[:160]}"
                 + (" (expected on Intel: the Metal device is Apple-silicon only)" if name == "metal" else ""))

    lines.append("\n## CAD import\n")
    cad = rep.get("cad", {})
    rcad = (ref or {}).get("cad", {})
    for k2, label in (("3dm", ".3dm"), ("step", "STEP")):
        r = cad.get(k2, {})
        if r.get("ok"):
            rr = rcad.get(k2, {})
            same = rr and (rr.get("parts"), rr.get("triangles")) == (r.get("parts"), r.get("triangles"))
            item("PASS" if same or not rr else "WARN", f"{label}: {r.get('parts')} parts, {r.get('triangles')} triangles in {r.get('seconds', 0):.1f} s"
                 + ("" if not rr else " (same as arm64)" if same else f" (arm64: {rr.get('parts')} parts, {rr.get('triangles')} triangles)"))
        else:
            item("FAIL", f"{label}: {str(r.get('error', 'no result'))[:200]}")

    probs = rep.get("problems", [])
    lines.append("\n## Problems the run logged\n")
    lines += [f"- {p[:300]}" for p in probs] if probs else ["- none"]
    summary = f"**{tally['PASS']} pass, {tally['WARN']} warn, {tally['FAIL']} fail, {tally['SKIP']} skipped.**"
    lines.insert(2, summary + "\n")
    text = "\n".join(lines).strip() + "\n"
    if a.out:
        open(a.out, "w").write(text)
    print(text)


if __name__ == "__main__":
    main()

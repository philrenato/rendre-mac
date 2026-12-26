#!/bin/bash
# wgsl2msl.sh <in.wgsl> <out.metal> [extra naga flags...]
#
# WGSL -> MSL 3.0 via naga-cli (brew install naga-cli; /opt/homebrew/bin/naga, 30.0.1).
#
# naga-cli has no binding-map flag: it emits every resource parameter as
# [[user(fake0)]], which Metal rejects. This script rewrites those slots:
#   storage / uniform buffer  @binding(B)  -> [[buffer(B)]]
#   texture                   @binding(B)  -> [[texture(B)]]
#   sampler                               -> [[sampler(K)]], K = rank by binding (Metal caps samplers at 16)
#   _mslBufferSizes (arrayLength support) -> [[buffer(30)]]
# Only @group(0) is mapped; any other group is an error (the Rendre kernels use group 0 only).
# _mslBufferSizes.sizeN is the byte size of the N-th module-scope `var` in declaration
# order; the header comment written into <out.metal> lists which field is which buffer.
# Entry point `main` is renamed `main_` by naga (reserved in C++).
set -euo pipefail

NAGA="${NAGA:-/opt/homebrew/bin/naga}"
if [ $# -lt 2 ]; then echo "usage: $0 <in.wgsl> <out.metal> [naga flags...]" >&2; exit 2; fi
IN="$1"; OUT="$2"; shift 2
[ -x "$NAGA" ] || { echo "naga not found at $NAGA (brew install naga-cli)" >&2; exit 2; }

TMP="$(mktemp -t wgsl2msl).metal"
trap 'rm -f "$TMP"' EXIT
"$NAGA" "$IN" "$TMP" --metal-version 3.0 "$@"

/usr/bin/python3 -I - "$IN" "$TMP" "$OUT" <<'PY'
import re, sys
src_path, msl_path, out_path = sys.argv[1:4]
wgsl = open(src_path).read()
msl = open(msl_path).read()
# comments dropped, block comments nesting as WGSL's do: a form's declarations can sit commented out
def uncomment(s):
    out, depth = [], 0
    for tok in re.split(r'(/\*|\*/|//[^\n]*)', s):
        if tok == '/*': depth += 1
        elif tok == '*/' and depth: depth -= 1
        elif not depth and not tok.startswith('//'): out.append(tok)
    return ''.join(out)
wgsl_nc = uncomment(wgsl)

# Module-scope vars in declaration order (naga global handle order).
glob = []   # (name, group, binding, kind)
for m in re.finditer(r'((?:@\w+\s*\(\s*\d+\s*\)\s*)*)\bvar\s*(<[^>]*>)?\s*([A-Za-z_]\w*)\s*:\s*([^;=]+)', wgsl_nc):
    attrs, space, name, ty = m.group(1), m.group(2) or '', m.group(3), m.group(4).strip()
    # Only module scope: a function-local var has an enclosing '{' unclosed before it.
    pre = wgsl_nc[:m.start()]
    if pre.count('{') != pre.count('}'):
        continue
    g = re.search(r'@group\s*\(\s*(\d+)\s*\)', attrs)
    b = re.search(r'@binding\s*\(\s*(\d+)\s*\)', attrs)
    if 'sampler' in ty: kind = 'sampler'
    elif ty.startswith('texture'): kind = 'texture'
    elif 'uniform' in space or 'storage' in space: kind = 'buffer'
    else: kind = 'other'
    glob.append((name, int(g.group(1)) if g else None, int(b.group(1)) if b else None, kind))

bound = [x for x in glob if x[2] is not None]
for name, g, b, k in bound:
    if g != 0:
        sys.exit(f'wgsl2msl: {name} is in @group({g}); only group 0 is mapped')
samplers = sorted([x for x in bound if x[3] == 'sampler'], key=lambda x: x[2])
slot = {}
for name, g, b, k in bound:
    if k == 'buffer':
        if b > 29: sys.exit(f'wgsl2msl: {name} @binding({b}) exceeds buffer slot 29')
        slot[name] = f'buffer({b})'
    elif k == 'texture':
        slot[name] = f'texture({b})'
    elif k == 'sampler':
        slot[name] = f'sampler({samplers.index((name, g, b, k))})'
if len(samplers) > 16: sys.exit('wgsl2msl: more than 16 samplers')

def resolve(pname):
    for cand in (pname, pname.rstrip('_')):
        if cand in slot: return slot[cand]
    return None

missing = []
def fix(m):
    line = m.group(0)
    if '_buffer_sizes' in line:
        return line.replace('[[user(fake0)]]', '[[buffer(30)]]')
    pm = re.search(r'([A-Za-z_]\w*)\s*\[\[user\(fake0\)\]\]', line)
    s = resolve(pm.group(1)) if pm else None
    if s is None:
        missing.append(line.strip()); return line
    return line.replace('[[user(fake0)]]', f'[[{s}]]')
msl = re.sub(r'[^\n]*\[\[user\(fake0\)\]\][^\n]*', fix, msl)
if missing:
    sys.exit('wgsl2msl: unmapped parameters:\n  ' + '\n  '.join(missing))

hdr = ['// wgsl2msl binding map (source: %s)' % src_path.split('/')[-1]]
for name, g, b, k in bound:
    hdr.append(f'//   @binding({b}) {name} -> [[{slot[name]}]]')
sizes = sorted(set(int(n) for n in re.findall(r'\buint size(\d+);', msl)))
for n in sizes:
    hdr.append(f'//   _mslBufferSizes.size{n} = byte size of {glob[n][0]} ([[buffer(30)]])')
open(out_path, 'w').write('\n'.join(hdr) + '\n' + msl)
PY

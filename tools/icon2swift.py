# Converts Chromium .icon vector files into compact Swift path data.
import sys, re, math, os
def arc_to_cubics(x1, y1, rx, ry, phi, fa, fs, x2, y2):
    if rx == 0 or ry == 0: return [('L', x2, y2)]
    if x1 == x2 and y1 == y2: return []
    phi = math.radians(phi); cp, sp = math.cos(phi), math.sin(phi)
    dx, dy = (x1-x2)/2, (y1-y2)/2
    x1p, y1p = cp*dx + sp*dy, -sp*dx + cp*dy
    rx, ry = abs(rx), abs(ry)
    lam = x1p*x1p/(rx*rx) + y1p*y1p/(ry*ry)
    if lam > 1: s = math.sqrt(lam); rx *= s; ry *= s
    num = rx*rx*ry*ry - rx*rx*y1p*y1p - ry*ry*x1p*x1p
    den = rx*rx*y1p*y1p + ry*ry*x1p*x1p
    co = math.sqrt(max(0, num/den)) if den else 0
    if fa == fs: co = -co
    cxp, cyp = co*rx*y1p/ry, -co*ry*x1p/rx
    cx = cp*cxp - sp*cyp + (x1+x2)/2; cy = sp*cxp + cp*cyp + (y1+y2)/2
    def ang(ux, uy, vx, vy):
        a = math.atan2(ux*vy - uy*vx, ux*vx + uy*vy); return a
    t1 = ang(1, 0, (x1p-cxp)/rx, (y1p-cyp)/ry)
    dt = ang((x1p-cxp)/rx, (y1p-cyp)/ry, (-x1p-cxp)/rx, (-y1p-cyp)/ry)
    if not fs and dt > 0: dt -= 2*math.pi
    elif fs and dt < 0: dt += 2*math.pi
    n = max(1, int(math.ceil(abs(dt)/(math.pi/2)-1e-9)))
    d = dt/n; out = []
    k = 4/3*math.tan(d/4)
    for i in range(n):
        a1 = t1 + i*d; a2 = a1 + d
        c1, s1, c2, s2 = math.cos(a1), math.sin(a1), math.cos(a2), math.sin(a2)
        p1 = (c1 - k*s1, s1 + k*c1); p2 = (c2 + k*s2, s2 - k*c2); p3 = (c2, s2)
        def tr(p): return (cx + rx*cp*p[0] - ry*sp*p[1], cy + rx*sp*p[0] + ry*cp*p[1])
        a, b, c = tr(p1), tr(p2), tr(p3)
        out.append(('C', a[0], a[1], b[0], b[1], c[0], c[1]))
    return out

def parse(text):
    text = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    text = re.sub(r'//.*', '', text)
    toks = [t.strip() for t in text.replace('\n', ',').split(',')]
    toks = [t for t in toks if t]
    reps = []; cur = None
    i = 0
    def num(t):
        try: return float(t.rstrip('f'))
        except ValueError: return 0.0
    while i < len(toks):
        t = toks[i]; i += 1
        if not re.match(r'^[A-Z_]+$', t): continue
        args = []
        while i < len(toks) and not re.match(r'^[A-Z_]+$', toks[i]):
            args.append(num(toks[i])); i += 1
        if t == 'CANVAS_DIMENSIONS':
            cur = {'size': args[0], 'paths': [{'nonzero': False, 'ops': []}]}; reps.append(cur); continue
        if cur is None: cur = {'size': 48, 'paths': [{'nonzero': False, 'ops': []}]}; reps.append(cur)
        cur.setdefault('cmds', []).append((t, args))
    return reps

def build(rep):
    paths = []; p = {'nonzero': False, 'ops': []}; paths.append(p)
    x = y = 0.0; sx = sy = 0.0; lastc = None; lastq = None; prev = None
    for (c, a) in rep.get('cmds', []):
        ops = p['ops']
        if c == 'NEW_PATH':
            p = {'nonzero': False, 'ops': []}; paths.append(p); x = y = sx = sy = 0; continue
        if c == 'FILL_RULE_NONZERO': p['nonzero'] = True; continue
        if c in ('MOVE_TO', 'R_MOVE_TO'):
            if c == 'R_MOVE_TO': x += a[0]; y += a[1]
            else: x, y = a[0], a[1]
            sx, sy = x, y; ops.append(('M', x, y))
        elif c in ('LINE_TO', 'R_LINE_TO'):
            if c == 'R_LINE_TO': x += a[0]; y += a[1]
            else: x, y = a[0], a[1]
            ops.append(('L', x, y))
        elif c in ('H_LINE_TO', 'R_H_LINE_TO'):
            x = x + a[0] if c.startswith('R_') else a[0]; ops.append(('L', x, y))
        elif c in ('V_LINE_TO', 'R_V_LINE_TO'):
            y = y + a[0] if c.startswith('R_') else a[0]; ops.append(('L', x, y))
        elif c in ('CUBIC_TO', 'R_CUBIC_TO'):
            if c == 'R_CUBIC_TO': a = [a[0]+x, a[1]+y, a[2]+x, a[3]+y, a[4]+x, a[5]+y]
            ops.append(('C', *a)); lastc = (a[2], a[3]); x, y = a[4], a[5]
        elif c in ('CUBIC_TO_SHORTHAND', 'R_CUBIC_TO_SHORTHAND'):
            if c.startswith('R_'): a = [a[0]+x, a[1]+y, a[2]+x, a[3]+y]
            c1 = (2*x - lastc[0], 2*y - lastc[1]) if prev in ('CUBIC_TO', 'R_CUBIC_TO', 'CUBIC_TO_SHORTHAND', 'R_CUBIC_TO_SHORTHAND') and lastc else (x, y)
            ops.append(('C', c1[0], c1[1], a[0], a[1], a[2], a[3])); lastc = (a[0], a[1]); x, y = a[2], a[3]
        elif c in ('QUADRATIC_TO', 'R_QUADRATIC_TO', 'QUADRATIC_TO_SHORTHAND', 'R_QUADRATIC_TO_SHORTHAND'):
            if 'SHORTHAND' in c:
                q = (2*x - lastq[0], 2*y - lastq[1]) if prev and 'QUADRATIC' in prev and lastq else (x, y)
                e = (a[0]+x, a[1]+y) if c.startswith('R_') else (a[0], a[1])
            else:
                if c.startswith('R_'): q = (a[0]+x, a[1]+y); e = (a[2]+x, a[3]+y)
                else: q = (a[0], a[1]); e = (a[2], a[3])
            ops.append(('C', x + 2/3*(q[0]-x), y + 2/3*(q[1]-y), e[0] + 2/3*(q[0]-e[0]), e[1] + 2/3*(q[1]-e[1]), e[0], e[1]))
            lastq = q; x, y = e
        elif c in ('ARC_TO', 'R_ARC_TO'):
            ex, ey = (a[5]+x, a[6]+y) if c == 'R_ARC_TO' else (a[5], a[6])
            ops.extend(arc_to_cubics(x, y, a[0], a[1], a[2], int(a[3]), int(a[4]), ex, ey)); x, y = ex, ey
        elif c == 'CIRCLE':
            cx, cy, r = a; k = 0.5522847498*r
            ops += [('M', cx+r, cy), ('C', cx+r, cy+k, cx+k, cy+r, cx, cy+r), ('C', cx-k, cy+r, cx-r, cy+k, cx-r, cy), ('C', cx-r, cy-k, cx-k, cy-r, cx, cy-r), ('C', cx+k, cy-r, cx+r, cy-k, cx+r, cy), ('Z',)]
        elif c == 'ROUND_RECT':
            rx0, ry0, w, h, r = a; k = 0.5522847498*r
            ops += [('M', rx0+r, ry0), ('L', rx0+w-r, ry0), ('C', rx0+w-r+k, ry0, rx0+w, ry0+r-k, rx0+w, ry0+r), ('L', rx0+w, ry0+h-r), ('C', rx0+w, ry0+h-r+k, rx0+w-r+k, ry0+h, rx0+w-r, ry0+h), ('L', rx0+r, ry0+h), ('C', rx0+r-k, ry0+h, rx0, ry0+h-r+k, rx0, ry0+h-r), ('L', rx0, ry0+r), ('C', rx0, ry0+r-k, rx0+r-k, ry0, rx0+r, ry0), ('Z',)]
        elif c == 'OVAL':
            cx, cy, rx, ry = a; kx, ky = 0.5522847498*rx, 0.5522847498*ry
            ops += [('M', cx+rx, cy), ('C', cx+rx, cy+ky, cx+kx, cy+ry, cx, cy+ry), ('C', cx-kx, cy+ry, cx-rx, cy+ky, cx-rx, cy), ('C', cx-rx, cy-ky, cx-kx, cy-ry, cx, cy-ry), ('C', cx+kx, cy-ry, cx+rx, cy-ky, cx+rx, cy), ('Z',)]
        elif c == 'CLOSE':
            ops.append(('Z',)); x, y = sx, sy
        prev = c
    return paths

out = ['// Generated from Chromium vector icons (BSD-3-Clause, see Resources/ThirdPartyNotices.txt).', '// Ops: 0=move(x,y) 1=line(x,y) 2=cubic(x1,y1,x2,y2,x,y) 3=close', 'import CoreGraphics', '', 'enum IconData {', '    static let all: [String: (size: CGFloat, paths: [(nonzero: Bool, ops: [Float])])] = [']
for f in sys.argv[2:]:
    name = os.path.basename(f)[:-5]
    reps = parse(open(f).read())
    rep = max(reps, key=lambda r: r['size'])
    paths = [p for p in build(rep) if p['ops']]
    code = {'M': 0, 'L': 1, 'C': 2, 'Z': 3}
    ps = []
    for p in paths:
        fl = []
        for op in p['ops']:
            fl.append(str(code[op[0]])); fl += ['%g' % round(v, 3) for v in op[1:]]
        ps.append('(%s, [%s])' % ('true' if p['nonzero'] else 'false', ','.join(fl)))
    out.append('        "%s": (%g, [%s]),' % (name, rep['size'], ', '.join(ps)))
out += ['    ]', '}', '']
open(sys.argv[1], 'w').write('\n'.join(out))
print('wrote', len(sys.argv) - 2, 'icons')

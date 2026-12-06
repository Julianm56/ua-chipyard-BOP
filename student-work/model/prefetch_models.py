"""Bit-level models of barf NextLine (upstream vs fixed) and AMPM (patched, +/- page limit),
driven by the pf_patterns L1D miss streams, feeding a reference L2 that implements the
new prefetch-accuracy counter definitions (useful/useless/fill/redundant)."""
import random
MASK = (1 << 17) - 1                     # 8 MiB array in 64 B lines
L2_SETS, L2_WAYS = 1024, 8               # 512 KiB, 8-way (Chipyard default InclusiveCache)

# ---------------- workloads (identical arithmetic to pf_patterns4.c) ----------------
def xorshift(s):
    s ^= (s << 13) & 0xFFFFFFFFFFFFFFFF; s ^= s >> 7; s ^= (s << 17) & 0xFFFFFFFFFFFFFFFF
    return s
def stream(kind, n):
    p, s, q = 0, 0x9E3779B97F4A7C15, (MASK + 1) // 2
    if kind == 'interleaved':
        for i in range(0, n, 2):
            yield p; yield q
            p = (p + 4) & MASK; q = (q + 7) & MASK
        return
    for i in range(n):
        yield p
        s = xorshift(s)
        st = {'fixed+4': 4, 'fixed+1': 1, 'alt': 4 + (i & 1), 'mixed': 1 << ((s >> 33) & 3),
              'random': (s & MASK) - p}[kind]
        p = (p + st) & MASK

# ---------------- NextLine (SingleNextLinePrefetcher, ahead=4, !handleVA) ----------------
IDLE, WAIT, ACTIVE, DONE = range(4)
class NextLine:
    def __init__(self, fixed):
        self.fixed = fixed; self.state = IDLE
        self.upper = self.lower = self.pf = 0
    def hit(self, blk):
        return self.state != IDLE and self.upper == blk >> 6 and self.lower <= (blk & 63) <= self.pf
    def snoop(self, blk):
        out = []
        h = self.hit(blk)
        if self.fixed:
            train = self.state == IDLE or (self.state in (WAIT, DONE) and not h)
        else:
            train = self.state == IDLE or (self.state == WAIT and not h)
        if train:
            if (blk & 63) != 63: self.state = ACTIVE
            elif self.fixed: self.state = IDLE
            self.upper, self.lower, self.pf = blk >> 6, blk & 63, ((blk & 63) + 1) & 63
        elif h:
            if self.state != DONE and blk != (self.upper << 6 | self.lower): self.state = ACTIVE
            self.lower, self.upper = blk & 63, blk >> 6
            if (blk & 63) == self.pf: self.pf = (self.pf + 1) & 63
        if self.state == DONE and self.lower == self.pf and not train: self.state = IDLE
        while self.state == ACTIVE:                 # drain: one Hint per fire
            out.append(self.upper << 6 | self.pf)
            delta = self.pf - self.lower
            if self.pf == 63: self.state = DONE     # prefetch stays 63
            else:
                self.state = WAIT if delta >= 4 else ACTIVE
                self.pf += 1
        return out

# ---------------- AMPM (patched forward_map + handshake, optional page limit) ----------------
class AMPM:
    def __init__(self, page_limit):
        self.tab = []; self.page = page_limit
    def snoop(self, line):
        tag, off = line >> 4, line & 15
        ent = next((e for e in self.tab if e[0] == tag), None)
        if ent is None:
            self.tab.append([tag, 1 << off])
            if len(self.tab) > 64: self.tab.pop(0)
            return []
        hist = ent[1]; ent[1] |= 1 << off
        if (hist >> off) & 1: return []
        bit = lambda v, i: (v >> i) & 1 if 0 <= i < 16 else 0
        fwd = [bit(hist, off - j) for j in range(16)]
        bwd = [bit(hist, off + j) for j in range(16)]
        lip = line & 63
        okp = [(lip + k) < 64 or not self.page for k in range(8)]
        okn = [lip >= k or not self.page for k in range(8)]
        pos = [fwd[k] & (fwd[2*k] | fwd[2*k+1]) & (1 - bwd[k]) & okp[k] for k in range(8)]
        neg = [bwd[k] & (bwd[2*k] | bwd[2*k+1]) & (1 - fwd[k]) & okn[k] for k in range(8)]
        d = pos if any(pos) else neg
        if not any(d): return []
        k = d.index(1)
        return [line + k if any(pos) else line - k]

class NoPF:
    def snoop(self, line): return []

# ---------------- reference L2 with the new counter semantics ----------------
class L2:
    def __init__(self):
        self.sets = [dict() for _ in range(L2_SETS)]   # tag -> prefetched bit
        self.rng = random.Random(1)
        self.c = dict(useful=0, useless=0, fill=0, redundant=0, issued=0, demand_miss=0)
    def _insert(self, line, pf):
        st, tag = self.sets[line % L2_SETS], line // L2_SETS
        if len(st) >= L2_WAYS:                          # random victim
            v = self.rng.choice(list(st))
            if st.pop(v): self.c['useless'] += 1
        st[tag] = pf
    def demand(self, line):
        st, tag = self.sets[line % L2_SETS], line // L2_SETS
        if tag in st:
            if st[tag]: self.c['useful'] += 1; st[tag] = False
        else:
            self.c['demand_miss'] += 1; self._insert(line, False)
    def hint(self, line):
        self.c['issued'] += 1
        st, tag = self.sets[line % L2_SETS], line // L2_SETS
        if tag in st: self.c['redundant'] += 1
        else: self.c['fill'] += 1; self._insert(line, True)

def run(pf, kind, warm=20000, iters=65536):
    l2 = L2()
    for ln in stream(kind, warm):
        l2.demand(ln)
        for t in pf.snoop(ln): l2.hint(t & MASK)
    base = dict(l2.c)
    # pf_patterns re-runs the kernel from p=0 for the measured window; L2 and
    # prefetcher state carry over from the warm-up, as in hardware.
    for ln in stream(kind, iters):
        l2.demand(ln)
        for t in pf.snoop(ln): l2.hint(t & MASK)
    c = {k: l2.c[k] - base[k] for k in l2.c}
    resident = sum(v for s in l2.sets for v in s.values())
    return c, resident

if __name__ == '__main__':
    kinds = ['fixed+1', 'fixed+4', 'alt', 'mixed', 'interleaved', 'random']
    cfgs = [('NoPrefetch', lambda: NoPF()),
            ('NextLine-upstream', lambda: NextLine(False)), ('NextLine-fixed', lambda: NextLine(True)),
            ('AMPM-nolimit', lambda: AMPM(False)), ('AMPM-page4K', lambda: AMPM(True))]
    print(f"{'config':18} {'pattern':12} {'issued':>7} {'fill':>7} {'redund':>7} {'useful':>7} {'useless':>7} {'dmiss':>7} {'acc%':>6} {'cov%':>6}")
    for name, mk in cfgs:
        for k in kinds:
            c, _ = run(mk(), k)
            acc = 100 * c['useful'] / c['issued'] if c['issued'] else 0
            cov = 100 * c['useful'] / (c['useful'] + c['demand_miss']) if (c['useful'] + c['demand_miss']) else 0
            print(f"{name:18} {k:12} {c['issued']:7} {c['fill']:7} {c['redundant']:7} {c['useful']:7} {c['useless']:7} {c['demand_miss']:7} {acc:6.1f} {cov:6.1f}")

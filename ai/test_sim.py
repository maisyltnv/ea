"""Hand-made price paths for sim.py. Run: .venv/bin/python test_sim.py"""
import numpy as np
from sim import sim_bundle, TP, SL, BE_SL

PT = 0.01


def path(closes, wick=0.5, warm=60, base=2000.0, mirror=False):
    c = np.r_[np.full(warm, base), np.asarray(closes, float)]
    o = np.r_[base, c[:-1]]
    h = np.maximum(o, c) + wick
    l = np.minimum(o, c) - wick
    h[:warm] = base; l[:warm] = base
    if mirror:  # reflect around base: a sell sees the same story
        o, c, h, l = 2 * base - o, 2 * base - c, 2 * base - l, 2 * base - h
    return o, h, l, c, np.zeros_like(c)


def run(closes, buy=True, mirror=False, **kw):
    o, h, l, c, s = path(closes, mirror=mirror, **kw)
    return sim_bundle(60, buy, o, h, l, c, s, PT)


def check(name, got, pnl, reason, nfill):
    ok = abs(got[0] - pnl) < 0.05 and got[2] == reason and got[1] == nfill
    print(("PASS " if ok else "FAIL ") + f"{name}: pnl={got[0]:.3f} fills={got[1]} reason={got[2]}  want {pnl}/{nfill}/{reason}")
    return ok


step = (80 - PT) / 8
up = np.arange(2001, 2131, 1.0)
be = np.r_[np.arange(2001, 2012, 1.0), np.arange(2010, 1985, -1.0)]
dip_tp = np.r_[np.arange(1999, 1975, -1.0), np.arange(1976, 2126, 1.0)]
down = np.arange(1999, 1905, -1.0)
grid_tp = 120 + (120 + step) + (120 + 2 * step)
all_sl = -(80 + sum(80 - step * g for g in range(1, 8)))

ok = True
for side, mir in ((True, False), (False, True)):
    tag = "BUY " if side else "SELL"
    ok &= check(tag + " straight to TP", run(up, side, mir), 120.0, TP, 0)
    ok &= check(tag + " break-even exit", run(be, side, mir), 0.50, BE_SL, 0)
    ok &= check(tag + " grid fill then TP", run(dip_tp, side, mir), grid_tp, TP, 2)
    ok &= check(tag + " grid fill then SL", run(down, side, mir), all_sl, SL, 7)
# one bar spanning SL and TP -> SL first (pessimistic)
o, h, l, c, s = path([2000.0, 2000.0])
h[60], l[60] = 2130.0, 1910.0
ok &= check("BUY  bar hits SL+TP", sim_bundle(60, True, o, h, l, c, s, PT), all_sl, SL, 7)
# spread: buy enters at ask -> straight TP still +120 but TP is measured from ask entry
o, h, l, c, s = path(up); s[:] = 30
r = sim_bundle(60, True, o, h, l, c, s, PT)
ok &= check("BUY  spread 30 to TP", r, 120.0, TP, 0)
print("ALL PASS" if ok else "SOME FAILED")

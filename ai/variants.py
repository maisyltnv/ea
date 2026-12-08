"""EMAAI variant search (spread fixed 30 pts = $0.30). Same entry rules; SL offset / TP style / max SL vary.
Choose on TRAIN (<2025-11), look at VAL (2025-11..2026-04) and TEST (2026-05..) which were not used to choose.
Usage: .venv/bin/python variants.py
"""
import itertools
import numpy as np
import pandas as pd
import emaai_backtest as E

SPREAD = 30.0
df = pd.read_csv("data/ai_GOLDi_M1.csv", encoding="latin-1").sort_values("time").reset_index(drop=True)
df["dt"] = pd.to_datetime(df["time"], unit="s")
df = df[df.dt >= E.START].reset_index(drop=True)
cl = df.close
E9, E26, E50 = (cl.ewm(span=s, adjust=False).mean().to_numpy() for s in (9, 26, 50))
a = [df[x].to_numpy(np.float64) for x in ("open", "high", "low", "close")]
spr = np.full(len(df), SPREAD)
t_ent = df.dt.to_numpy()


def go(sl_off, tp_fixed, rr, small, maxsl, ladder):
    out = np.zeros((300000, 8))
    k = E.run(*a, spr, E9, E26, E50, sl_off, tp_fixed, rr, small, maxsl, ladder, out)
    t = out[:k]
    tm = t_ent[t[:, 0].astype(int)]
    p = t[:, 6]
    tr = tm < np.datetime64("2025-11-01")
    va = (tm >= np.datetime64("2025-11-01")) & (tm < np.datetime64("2026-05-01"))
    te = tm >= np.datetime64("2026-05-01")
    return dict(n=k, win=100 * (p > 0).mean(), train=p[tr].sum(), val=p[va].sum(), test=p[te].sum(), total=p.sum(),
                dd=(np.maximum.accumulate(np.cumsum(p)) - np.cumsum(p)).max())


rows = []
# family A: fixed TP in $, SL = EMA26 -/+ off, skip if SL dist > maxsl
for off, tp, mx in itertools.product((1, 2, 3, 4), (4.5, 6, 9, 12), (12,)):
    rows.append(("fixedTP", off, tp, mx, go(off, tp, 1.5, 1e9, mx, False)))
# family B: TP = RR x SL distance
for off, rr, mx in itertools.product((1, 2, 3, 4), (1.0, 1.5, 2.0, 3.0), (12,)):
    rows.append(("RR", off, rr, mx, go(off, 4.5, rr, 0.0, mx, False)))
# the spec for reference
rows.append(("SPEC flat", 1, 4.5, 6, go(1.0, 4.5, 1.5, 4.0, 6.0, False)))
rows.append(("SPEC ladder", 1, 4.5, 6, go(1.0, 4.5, 1.5, 4.0, 6.0, True)))
tab = pd.DataFrame([dict(kind=k, sl_off=o, tp_or_rr=t, maxsl=m, **r) for k, o, t, m, r in rows])
pd.set_option("display.width", 220)
print(tab.sort_values("train", ascending=False).round(0).to_string(index=False))
tab.to_csv("data/variants.csv", index=False)

"""EMAAI rules on history (M1, GOLDi 2-digit, bid bars + spread column).

BUY : M1 EMA9 > EMA26 > EMA50, bar CLOSE between EMA26 and EMA9, bar closes green  -> buy at next open (ask)
SELL: mirror (EMA9 < EMA26 < EMA50, close between EMA9 and EMA26, bar closes red)
SL  : EMA26 -/+ 100 points. dist = |entry - SL|
      dist <= 400 pts -> TP 450 pts ; 400 < dist <= 600 -> TP = 1.5*dist ; dist > 600 -> skip
Lot : 0.01 -> 0.02 -> 0.03 after each win; any loss -> 0.01; after the 0.03 trade (win or loss) -> 0.01
One trade at a time. Same-bar SL+TP => SL first (pessimistic). No commission/swap.
Usage: .venv/bin/python emaai_backtest.py
"""
import numpy as np
import pandas as pd
from numba import njit

PT = 0.01
START = pd.Timestamp("2024-03-14")          # M1 history is sparse before this


@njit(cache=True)
def run(o, h, l, c, spr, e9, e26, e50, sl_off, tp_fixed, tp_rr, small, maxsl, ladder, out):
    n = len(c)
    i = 60
    step = 1
    k = 0
    while i < n - 2:
        up = e9[i] > e26[i] and e26[i] > e50[i] and c[i] >= e26[i] and c[i] <= e9[i] and c[i] > o[i]
        dn = e9[i] < e26[i] and e26[i] < e50[i] and c[i] <= e26[i] and c[i] >= e9[i] and c[i] < o[i]
        if not (up or dn):
            i += 1
            continue
        j = i + 1
        sp = spr[j] * PT
        if up:
            entry = o[j] + sp
            sl = e26[i] - sl_off
            d = entry - sl
        else:
            entry = o[j]
            sl = e26[i] + sl_off
            d = sl - entry
        if d <= 0 or d > maxsl:
            i += 1
            continue
        tpd = tp_fixed if d <= small else tp_rr * d
        lot = 0.01 * step if ladder else 0.01
        exit_j = n - 1
        pnl = 0.0
        reason = 3
        done = False
        for t in range(j, n):
            s = spr[t] * PT
            if up:
                if l[t] <= sl:
                    pnl = (sl - entry) * lot * 100.0; reason = 2; exit_j = t; done = True; break
                if h[t] >= entry + tpd:
                    pnl = tpd * lot * 100.0; reason = 1; exit_j = t; done = True; break
            else:
                if h[t] + s >= sl:
                    pnl = (entry - sl) * lot * 100.0; reason = 2; exit_j = t; done = True; break
                if l[t] + s <= entry - tpd:
                    pnl = tpd * lot * 100.0; reason = 1; exit_j = t; done = True; break
        if not done:
            pnl = ((c[n - 1] - entry) if up else (entry - c[n - 1])) * lot * 100.0
        out[k, 0] = j
        out[k, 1] = exit_j
        out[k, 2] = 1.0 if up else -1.0
        out[k, 3] = lot
        out[k, 4] = d
        out[k, 5] = tpd
        out[k, 6] = pnl
        out[k, 7] = reason
        k += 1
        if ladder:
            if pnl > 0 and step < 3:
                step += 1
            else:
                step = 1
        i = exit_j          # next signal may use the bar the trade closed in
        if i <= j:
            i = j
        i += 0
        if exit_j == j:
            i = j
    return k


def stats(t, label):
    if len(t) == 0:
        print(f"{label}: no trades"); return
    eq = t.pnl.cumsum()
    dd = (eq.cummax() - eq).max()
    w = t[t.pnl > 0]; ls = t[t.pnl <= 0]
    print(f"{label:28s} trades {len(t):5d}  win {100*len(w)/len(t):5.1f}%  total ${t.pnl.sum():9.2f}  "
          f"maxDD ${dd:8.2f}  avgW ${w.pnl.mean() if len(w) else 0:6.2f}  avgL ${ls.pnl.mean() if len(ls) else 0:7.2f}  "
          f"worst ${t.pnl.min():7.2f}")


def main():
    df = pd.read_csv("data/ai_GOLDi_M1.csv", encoding="latin-1").sort_values("time").reset_index(drop=True)
    df["dt"] = pd.to_datetime(df["time"], unit="s")
    df = df[df.dt >= START].reset_index(drop=True)
    cl = df.close
    e9, e26, e50 = (cl.ewm(span=s, adjust=False).mean().to_numpy() for s in (9, 26, 50))
    a = [df[x].to_numpy(np.float64) for x in ("open", "high", "low", "close")]
    spr = df.spread.to_numpy(np.float64)
    print(f"M1 bars {len(df)}  {df.dt.iloc[0]} -> {df.dt.iloc[-1]}   median spread {np.median(spr):.0f} pts")

    res = {}
    for name, ladder, small, maxsl in [("EMAAI ladder (spec)", True, 4.0, 6.0),
                                       ("flat 0.01", False, 4.0, 6.0)]:
        out = np.zeros((200000, 8))
        k = run(*a, spr, e9, e26, e50, 1.0, 4.5, 1.5, small, maxsl, ladder, out)
        t = pd.DataFrame(out[:k], columns=["ent", "ext", "dir", "lot", "dist", "tpd", "pnl", "reason"])
        t["time"] = df.dt.to_numpy()[t.ent.astype(int).to_numpy()]
        t["month"] = t.time.dt.to_period("M")
        res[name] = t
        print()
        stats(t, name)
        tt = t[t.time >= "2026-05-01"]
        stats(tt, name + " | last 6m")
        print(f"   BUY {int((t.dir > 0).sum())}  SELL {int((t.dir < 0).sum())}  TP {int((t.reason == 1).sum())}  "
              f"SL {int((t.reason == 2).sum())}  open-at-end {int((t.reason == 3).sum())}  "
              f"TP450 {int((t.tpd.round(2) == 4.5).sum())}  TP1.5R {int((t.tpd.round(2) != 4.5).sum())}  "
              f"lot0.01 {int((t.lot.round(2) == 0.01).sum())} 0.02 {int((t.lot.round(2) == 0.02).sum())} "
              f"0.03 {int((t.lot.round(2) == 0.03).sum())}")
    t = res["EMAAI ladder (spec)"]
    print("\nper month (ladder):")
    m = t.groupby("month").agg(trades=("pnl", "size"), win=("pnl", lambda x: 100 * (x > 0).mean()), pnl=("pnl", "sum"))
    print(m.round(1).to_string())
    print("\nSL distance buckets (ladder, lot-independent: flat run):")
    f = res["flat 0.01"]
    f["bucket"] = pd.cut(f.dist, [0, 2, 3, 4, 5, 6])
    print(f.groupby("bucket", observed=True).agg(trades=("pnl", "size"), win=("pnl", lambda x: 100 * (x > 0).mean()),
                                                 pnl=("pnl", "sum")).round(1).to_string())
    print("\nBUY vs SELL (flat):")
    print(f.groupby("dir").agg(trades=("pnl", "size"), win=("pnl", lambda x: 100 * (x > 0).mean()), pnl=("pnl", "sum")).round(1).to_string())
    t.to_csv("data/emaai_trades.csv", index=False)


if __name__ == "__main__":
    main()

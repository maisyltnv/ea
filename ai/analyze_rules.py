"""What do the user's new entry rules do on history?
  trend: M5 AND M15 EMA50 vs EMA200 must agree (instead of OR)
  stoch: BUY needs %K <= 20, SELL needs %K >= 80 (M1 or M5, closed bar at decision time)
Compared with / without the AI score. Sequential, one bundle at a time (train.backtest).
"""
import json
import numpy as np
import pandas as pd
import lightgbm as lgb
import train as T

ds = pd.read_pickle("data/dataset.pkl").sort_values("time").reset_index(drop=True)
chosen = json.load(open("data/result_cap0.json"))["chosen"]
mb = lgb.Booster(model_file="data/model_buy.txt"); ms = lgb.Booster(model_file="data/model_sell.txt")
X = ds[T.FEATS].to_numpy(np.float32)
ds["pb"], ds["ps"] = mb.predict(X), ms.predict(X)
up5, up15 = ds.m5_e50 > ds.m5_e200, ds.m15_e50 > ds.m15_e200
dn5, dn15 = ds.m5_e50 < ds.m5_e200, ds.m15_e50 < ds.m15_e200
_, va, te = T.split(ds)

RULES = {
    "now: OR trend":            (lambda d: up5[d.index] | up15[d.index], lambda d: dn5[d.index] | dn15[d.index]),
    "a: AND trend":             (lambda d: up5[d.index] & up15[d.index], lambda d: dn5[d.index] & dn15[d.index]),
    "a+b: AND + M1 stoch":      (lambda d: up5[d.index] & up15[d.index] & (d.m1_stk <= 20), lambda d: dn5[d.index] & dn15[d.index] & (d.m1_stk >= 80)),
    "a+b: AND + M5 stoch":      (lambda d: up5[d.index] & up15[d.index] & (d.m5_stk <= 20), lambda d: dn5[d.index] & dn15[d.index] & (d.m5_stk >= 80)),
}


def run(d, rule, ai, thr=None):
    d = d.copy()
    d["buy_ok"], d["sell_ok"] = rule[0](d).to_numpy(), rule[1](d).to_numpy()
    if ai:
        tb, ts = thr
        sb, ss = d.pb.to_numpy(), d.ps.to_numpy()
    else:
        tb = ts = 0.0
        sb = ss = np.zeros(len(d))
    return T.stats(T.backtest(d, sb, ss, tb, ts), "")


rows = []
for name, rule in RULES.items():
    for mode in ("no AI", "AI (current thr)", "AI (thr re-picked on val)"):
        if mode == "no AI":
            rv, rt = run(va, rule, False), run(te, rule, False)
        elif mode == "AI (current thr)":
            th = (chosen["thr_buy"], chosen["thr_sell"])
            rv, rt = run(va, rule, True, th), run(te, rule, True, th)
        else:
            best = None
            for qb in (0.3, 0.5, 0.7, 0.8, 0.9):
                for qs in (0.3, 0.5, 0.7, 0.8, 0.9, 1.01):
                    b_ok = rule[0](va).to_numpy(); s_ok = rule[1](va).to_numpy()
                    if b_ok.sum() < 50:
                        continue
                    tb = np.quantile(va.pb[b_ok], qb)
                    ts = np.inf if (qs > 1 or s_ok.sum() < 50) else np.quantile(va.ps[s_ok], qs)
                    r = run(va, rule, True, (tb, ts))
                    if r["trades"] < 30:
                        continue
                    k = r["total_usd"] + 0.5 * r["max_dd_usd"]
                    if best is None or k > best[0]:
                        best = (k, (tb, ts), r)
            if best is None:
                continue
            rv, rt = best[2], run(te, rule, True, best[1])
        rows.append([name, mode, rv["trades"], rv.get("total_usd", 0), rt["trades"], rt.get("total_usd", 0),
                     rt.get("win_pct", 0), rt.get("sl_hits", 0), rt.get("max_dd_usd", 0)])

out = pd.DataFrame(rows, columns=["rule", "mode", "val_trades", "val_$", "test_trades", "test_$", "test_win%",
                                  "test_SL", "test_maxDD_$"])
pd.set_option("display.width", 200)
print(out.to_string(index=False))
out.to_csv("data/analyze_rules.csv", index=False)

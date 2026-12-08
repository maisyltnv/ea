"""Train BUY/SELL LightGBM models, pick thresholds on validation, test ONCE on the last 6 months.

Sequential backtest = how the bot would trade: one bundle at a time, decision at M5 close,
only sides that pass the MGridBS trend filter (M5 OR M15 EMA50 vs EMA200).
"""
import json
import sys
import numpy as np
import pandas as pd
import lightgbm as lgb

FEATS = ["m5_c_e50", "m5_c_e200", "m5_ediff", "m5_e50slope", "m5_stk", "m5_std", "m5_atr_pts",
         "m5_ret1", "m5_ret3", "m5_ret12", "m5_ret48", "m5_range", "m5_hh48", "m5_ll48",
         "m15_c_e50", "m15_c_e200", "m15_ediff", "m15_stk", "m15_std",
         "m15_atr_ratio", "m1_stk", "m1_dlo", "m1_dhi"]
PURGE = 21 * 86400
TRAIN_END = pd.Timestamp("2025-11-01").value // 10**9
VAL_END = pd.Timestamp("2026-05-01").value // 10**9
SWAP_PER_LEG_NIGHT = 0.50     # $ per 0.01-lot leg per night, sensitivity only (broker value unknown)
MAX_PER_DAY = int(sys.argv[1]) if len(sys.argv) > 1 else 0   # 0 = no daily cap


def split(ds):
    t = ds["time"]
    tr = ds[t < TRAIN_END - PURGE]
    va = ds[(t >= TRAIN_END) & (t < VAL_END - PURGE)]
    te = ds[t >= VAL_END]
    return tr, va, te


def fit(tr, side, kind):
    sub = tr[tr[f"{side}_ok"]]
    y = sub[f"{side}_pnl"]
    p = dict(n_estimators=400, learning_rate=0.03, num_leaves=31, min_child_samples=200,
             subsample=0.8, subsample_freq=1, colsample_bytree=0.8, reg_lambda=1.0, verbose=-1)
    if kind == "reg":
        m = lgb.LGBMRegressor(**p, objective="huber", alpha=20.0)
        m.fit(sub[FEATS].astype(np.float32), y)
    else:
        m = lgb.LGBMClassifier(**p)
        m.fit(sub[FEATS].astype(np.float32), (y > 1.0).astype(int))   # > break-even lock
    return m


def score(m, df, kind):
    X = df[FEATS].astype(np.float32)
    return m.predict(X) if kind == "reg" else m.predict_proba(X)[:, 1]


def backtest(df, sb, ss, tb, ts):
    """One bundle at a time. sb/ss = scores (nan = side not allowed). Returns trade list."""
    t = df["time"].to_numpy(); et = df["entry_time"].to_numpy()
    bok, sok = df["buy_ok"].to_numpy(), df["sell_ok"].to_numpy()
    cols = {s: (df[f"{s}_pnl"].to_numpy(), df[f"{s}_exit_time"].to_numpy(), df[f"{s}_fills"].to_numpy(),
                df[f"{s}_reason"].to_numpy()) for s in ("buy", "sell")}
    busy_until, trades, day, nday = 0, [], -1, 0
    for i in range(len(df)):
        if et[i] < busy_until:
            continue
        d = t[i] // 86400
        if d != day:
            day, nday = d, 0
        if MAX_PER_DAY and nday >= MAX_PER_DAY:
            continue
        cb = bok[i] and sb[i] >= tb
        cs = sok[i] and ss[i] >= ts
        if not (cb or cs):
            continue
        side = "buy" if (cb and (not cs or (sb[i] - tb) >= (ss[i] - ts))) else "sell"
        pnl, ext, nf, rs = (a[i] for a in cols[side])
        nights = int(ext // 86400 - et[i] // 86400)
        trades.append((t[i], side, pnl, nf, rs, nights))
        busy_until, nday = ext, nday + 1
    return pd.DataFrame(trades, columns=["time", "side", "pnl", "fills", "reason", "nights"])


def stats(tr, label):
    if len(tr) == 0:
        return {"label": label, "trades": 0}
    eq = tr["pnl"].cumsum()
    dd = (eq - eq.cummax()).min()
    swap = (tr["nights"] * (1 + tr["fills"])).sum() * SWAP_PER_LEG_NIGHT
    return {"label": label, "trades": len(tr), "buy": int((tr.side == "buy").sum()),
            "sell": int((tr.side == "sell").sum()), "total_usd": round(tr.pnl.sum(), 2),
            "avg_usd": round(tr.pnl.mean(), 2), "win_pct": round((tr.pnl > 0).mean() * 100, 1),
            "sl_hits": int((tr.reason == 2).sum()), "max_dd_usd": round(dd, 2),
            "worst_trade": round(tr.pnl.min(), 2), "swap_est_usd": round(-swap, 2)}


def main():
    ds = pd.read_pickle("data/dataset.pkl").sort_values("time").reset_index(drop=True)
    tr, va, te = split(ds)
    print(f"train {len(tr)}  val {len(va)}  test {len(te)}  (daily cap {MAX_PER_DAY or 'none'})")
    inf = np.full(len(va), -np.inf)
    out = {"baseline": {}, "model": {}}

    # baselines: same trend filter, enter whenever flat
    for name, df in (("val", va), ("test", te)):
        z = np.zeros(len(df))
        out["baseline"][name + "_both"] = stats(backtest(df, z, z, 0, 0), f"baseline both sides {name}")
        out["baseline"][name + "_buyonly"] = stats(backtest(df, z, np.full(len(df), -np.inf), 0, 0),
                                                   f"baseline buy-only {name}")

    best = None
    for kind in ("clf", "reg"):
        mb, ms = fit(tr, "buy", kind), fit(tr, "sell", kind)
        vb, vs = score(mb, va, kind), score(ms, va, kind)
        for qb in (0.5, 0.7, 0.8, 0.9, 0.95):
            for qs in (0.5, 0.7, 0.8, 0.9, 0.95, 1.01):
                tb = np.quantile(vb[va["buy_ok"]], min(qb, 1.0))
                ts = np.inf if qs > 1 else np.quantile(vs[va["sell_ok"]], qs)
                r = stats(backtest(va, vb, vs, tb, ts), f"{kind} qb={qb} qs={qs}")
                if r["trades"] < 30:
                    continue
                key = r["total_usd"] + 0.5 * r["max_dd_usd"]      # reward profit, punish drawdown
                if best is None or key > best[0]:
                    best = (key, kind, qb, qs, tb, ts, mb, ms, r)
    key, kind, qb, qs, tb, ts, mb, ms, rv = best
    out["model"]["val"] = rv
    # final: ONE look at the test period with the thresholds chosen on validation
    tb_, ts_ = score(mb, te, kind), score(ms, te, kind)
    ttr = backtest(te, tb_, ts_, tb, ts)
    out["model"]["test"] = stats(ttr, f"MODEL {kind} test")
    out["chosen"] = {"kind": kind, "q_buy": qb, "q_sell": qs, "thr_buy": float(tb),
                     "thr_sell": (None if not np.isfinite(ts) else float(ts))}
    ttr.to_pickle(f"data/test_trades_cap{MAX_PER_DAY}.pkl")
    ttr["month"] = pd.to_datetime(ttr["time"], unit="s").dt.to_period("M").astype(str)
    out["model"]["test_by_month"] = ttr.groupby("month")["pnl"].agg(["count", "sum"]).round(2).to_dict("index")
    imp = pd.Series(mb.booster_.feature_importance("gain"), FEATS).sort_values(ascending=False)
    out["top_features_buy"] = imp.head(8).round(0).to_dict()
    mb.booster_.save_model("data/model_buy.txt"); ms.booster_.save_model("data/model_sell.txt")
    print(json.dumps(out, indent=1, default=str))
    json.dump(out, open(f"data/result_cap{MAX_PER_DAY}.json", "w"), indent=1, default=str)


if __name__ == "__main__":
    main()

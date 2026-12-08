"""Option 2: AI entry + AI exit, tested on history.

Exit model (one per side): at every M5 close while a bundle is open it predicts
  gain_if_hold = final bundle $ (MGridBS rules from here) - $ if closed now.
Policy: close the whole bundle (all legs, delete pendings) at the first M5 close where
  predicted gain_if_hold < -exit_thr.
Entry + exit thresholds are chosen on VALIDATION; the TEST period is looked at once.
"""
import json
import numpy as np
import pandas as pd
import lightgbm as lgb
from sim import sim_core
from build_dataset import load, HORIZON, PT
import train as T

STATE = ["t_upnl", "t_fills", "t_be", "t_held", "t_dsl", "t_dtp", "t_upnl_risk"]
EXIT_FEATS = T.FEATS + STATE
ENTRY_STEP = 12          # training: one entry per hour of history
CK_STEP = 3              # training: every 3rd M5 checkpoint (15 min)


class Market:
    def __init__(self, ds):
        m1 = load("M1")
        self.t = m1["time"].to_numpy(np.int64)
        self.o, self.h, self.l, self.c = (m1[x].to_numpy(float) for x in ("open", "high", "low", "close"))
        self.s = m1["spread"].to_numpy(float)
        self.ck = ((self.t + 60) % 300) == 0                 # this M1 bar closes an M5 bar
        self.cap = HORIZON // 5 + 10
        self.ds_ct = ds["close_time"].to_numpy(np.int64)       # market features by M5 close time
        self.ds_X = ds[T.FEATS].to_numpy(np.float32)

    def trace(self, i0, is_buy):
        ri = np.zeros(self.cap, np.int64); rv = np.zeros((self.cap, 6))
        r = sim_core(i0, is_buy, self.o, self.h, self.l, self.c, self.s, PT, self.ck, ri, rv, horizon=HORIZON)
        n = r[5]
        return r, ri[:n], rv[:n]

    def features(self, is_buy, i0, ri, rv):
        """Market features at that M5 close + bundle state. Rows without market features dropped."""
        ct = self.t[ri] + 60
        pos = np.searchsorted(self.ds_ct, ct)
        pos = np.minimum(pos, len(self.ds_ct) - 1)
        ok = self.ds_ct[pos] == ct
        X = np.zeros((len(ri), len(EXIT_FEATS)), np.float32)
        X[:, :len(T.FEATS)] = self.ds_X[pos]
        c, s = self.c[ri], self.s[ri] * PT
        px = c if is_buy else c + s
        sl, tp, entry = rv[:, 3], rv[:, 4], rv[:, 5]
        risk = np.abs(entry - sl) / PT * 0.01 * 8            # rough full-grid risk in $
        k = len(T.FEATS)
        X[:, k + 0] = rv[:, 0]
        X[:, k + 1] = rv[:, 1]
        X[:, k + 2] = rv[:, 2]
        X[:, k + 3] = (ri - i0) / 5.0
        X[:, k + 4] = (px - sl) / PT if is_buy else (sl - px) / PT
        X[:, k + 5] = (tp - px) / PT if is_buy else (px - tp) / PT
        X[:, k + 6] = rv[:, 0] / np.maximum(risk, 1e-6)
        return X, ok


def exit_training_rows(mk, tr, side):
    is_buy = side == "buy"
    sub = tr[tr[f"{side}_ok"]].iloc[::ENTRY_STEP]
    Xs, ys = [], []
    for i0 in sub["entry_i"].to_numpy():
        r, ri, rv = mk.trace(int(i0), is_buy)
        if len(ri) == 0:
            continue
        sel = np.arange(0, len(ri), CK_STEP)
        X, ok = mk.features(is_buy, int(i0), ri[sel], rv[sel])
        y = r[0] - rv[sel, 0]
        Xs.append(X[ok]); ys.append(y[ok])
    return np.vstack(Xs), np.concatenate(ys)


def fit_exit(X, y):
    m = lgb.LGBMRegressor(n_estimators=400, learning_rate=0.03, num_leaves=31, min_child_samples=500,
                          subsample=0.8, subsample_freq=1, colsample_bytree=0.8, reg_lambda=1.0,
                          objective="huber", alpha=30.0, verbose=-1)
    m.fit(X, y)
    return m


class Policy:
    """Sequential trading with entry scores + exit model; traces/predictions cached per entry."""
    def __init__(self, mk, df, sb, ss, exit_models):
        self.mk, self.df, self.sb, self.ss, self.em = mk, df, sb, ss, exit_models
        self.cache = {}

    def trade(self, i, side):
        key = (i, side)
        if key not in self.cache:
            is_buy = side == "buy"
            i0 = int(self.df["entry_i"].iat[i])
            r, ri, rv = self.mk.trace(i0, is_buy)
            if len(ri):
                X, ok = self.mk.features(is_buy, i0, ri, rv)
                pred = self.em[side].predict(X)
                pred[~ok] = np.inf                      # no features -> never exit there
            else:
                pred = np.zeros(0)
            self.cache[key] = (r, ri, rv, pred)
        return self.cache[key]

    def run(self, tb, ts, exit_thr):
        df, mk = self.df, self.mk
        t = df["time"].to_numpy(); et = df["entry_time"].to_numpy()
        bok, sok = df["buy_ok"].to_numpy(), df["sell_ok"].to_numpy()
        busy, out = 0, []
        for i in range(len(df)):
            if et[i] < busy:
                continue
            cb = bok[i] and self.sb[i] >= tb
            cs = sok[i] and self.ss[i] >= ts
            if not (cb or cs):
                continue
            side = "buy" if (cb and (not cs or (self.sb[i] - tb) >= (self.ss[i] - ts))) else "sell"
            r, ri, rv, pred = self.trade(i, side)
            pnl, fills, reason, ext = r[0], r[1], r[2], mk.t[r[3]]
            if exit_thr is not None and len(pred):
                hit = np.nonzero(pred < -exit_thr)[0]
                if len(hit):
                    j = hit[0]
                    pnl, fills, reason, ext = rv[j, 0], int(rv[j, 1]), 9, mk.t[ri[j]] + 60
            nights = int(ext // 86400 - et[i] // 86400)
            out.append((t[i], side, pnl, fills, reason, nights))
            busy = ext
        return pd.DataFrame(out, columns=["time", "side", "pnl", "fills", "reason", "nights"])


def main():
    ds = pd.read_pickle("data/dataset.pkl").sort_values("time").reset_index(drop=True)
    tr, va, te = T.split(ds)
    va, te = va.reset_index(drop=True), te.reset_index(drop=True)
    mk = Market(ds)

    em = {}
    for side in ("buy", "sell"):
        X, y = exit_training_rows(mk, tr, side)
        print(f"exit {side}: {len(y)} training rows, mean gain_if_hold ${y.mean():.2f}")
        em[side] = fit_exit(X, y)
    ent = {s: T.fit(tr, s, "reg") for s in ("buy", "sell")}

    def scores(df):
        return T.score(ent["buy"], df, "reg"), T.score(ent["sell"], df, "reg")

    vb, vs = scores(va)
    pv = Policy(mk, va, vb, vs, em)
    zero = np.zeros(len(va))
    pz = Policy(mk, va, zero, zero, em)                   # baseline entries + AI exit
    grid = []
    for q in (None, 0.5, 0.7, 0.9):                          # None = baseline entries (no entry AI)
        pol = pz if q is None else pv
        tb = 0 if q is None else np.quantile(vb[va["buy_ok"]], q)
        ts = 0 if q is None else np.quantile(vs[va["sell_ok"]], q)
        for thr in (None, 0.0, 5.0, 10.0, 20.0, 40.0, 80.0):
            r = T.stats(pol.run(tb, ts, thr), f"entry q={q} exit_thr={thr}")
            if r["trades"] >= 30:
                grid.append((r["total_usd"] + 0.5 * r["max_dd_usd"], q, thr, tb, ts, r))
    grid.sort(key=lambda g: g[0], reverse=True)
    print("VALIDATION top 5:")
    for g in grid[:5]:
        print(" ", g[5])
    _, q, thr, tb, ts, rv_ = grid[0]

    # ---- one look at the test period ----
    tb_s, ts_s = scores(te)
    zt = np.zeros(len(te))
    res = {"chosen": {"entry_q": q, "exit_thr": thr}, "val": rv_}
    pt_ = Policy(mk, te, zt, zt, em) if q is None else Policy(mk, te, tb_s, ts_s, em)
    tt = pt_.run(tb, ts, thr)
    res["test"] = T.stats(tt, "TEST chosen")
    res["test_baseline_no_ai"] = T.stats(Policy(mk, te, zt, zt, em).run(0, 0, None), "TEST baseline")
    tt["month"] = pd.to_datetime(tt["time"], unit="s").dt.to_period("M").astype(str)
    res["test_by_month"] = tt.groupby("month")["pnl"].agg(["count", "sum"]).round(2).to_dict("index")
    res["test_by_reason"] = tt.groupby("reason")["pnl"].agg(["count", "sum"]).round(2).to_dict("index")
    tt.to_pickle("data/test_trades_exit.pkl")
    for s in ("buy", "sell"):
        em[s].booster_.save_model(f"data/exit_{s}.txt"); ent[s].booster_.save_model(f"data/entry_{s}.txt")
    print(json.dumps(res, indent=1, default=str))
    json.dump(res, open("data/result_exit.json", "w"), indent=1, default=str)


if __name__ == "__main__":
    main()

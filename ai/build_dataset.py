"""Features (known at M5 bar close) + MGridBS bundle labels (entry at next M5 open).

Every feature is something MQL5 can compute the same way on closed bars:
  EMA  = ewm(adjust=False)        (MT5 iMA MODE_EMA)
  ATR  = SMA of true range, 14     (MT5 iATR)
  Stoch= MT5 formula: %K = 100*sum_slow(c-LLV)/sum_slow(HHV-LLV), %D = SMA(%K)
M15 / M1 values come from the last bar that had CLOSED at the M5 decision time.
Output: data/dataset.pkl
"""
import numpy as np
import pandas as pd
from sim import sim_many

PT = 0.01
HORIZON = 28800          # M1 bars ~ 20 trading days (MGridBS has no time limit), then close at market
D = "data/ai_GOLDi_{}.csv"


def load(tf):
    df = pd.read_csv(D.format(tf), encoding="latin-1")
    df["time"] = df["time"].astype(np.int64)
    return df.sort_values("time").reset_index(drop=True)


def ema(s, n):
    return s.ewm(span=n, adjust=False).mean()


def atr(df, n=14):
    pc = df["close"].shift(1)
    tr = np.maximum(df["high"] - df["low"], np.maximum((df["high"] - pc).abs(), (df["low"] - pc).abs()))
    tr.iloc[0] = df["high"].iloc[0] - df["low"].iloc[0]
    return tr.rolling(n).mean()


def stoch(df, k=9, d=3, slow=3):
    ll = df["low"].rolling(k).min()
    hh = df["high"].rolling(k).max()
    num = (df["close"] - ll).rolling(slow).sum()
    den = (hh - ll).rolling(slow).sum()
    kk = 100 * num / den.replace(0, np.nan)
    kk = kk.fillna(100.0)            # MT5: den == 0 -> 100
    return kk, kk.rolling(d).mean()


def tf_features(df, prefix, secs):
    a = atr(df)
    e50, e200 = ema(df["close"], 50), ema(df["close"], 200)
    k, d = stoch(df)
    out = pd.DataFrame({
        "close_time": df["time"] + secs,          # moment the bar is closed
        f"{prefix}_e50": e50, f"{prefix}_e200": e200, f"{prefix}_atr": a,
        f"{prefix}_c_e50": (df["close"] - e50) / a,
        f"{prefix}_c_e200": (df["close"] - e200) / a,
        f"{prefix}_ediff": (e50 - e200) / a,
        f"{prefix}_e50slope": (e50 - e50.shift(6)) / a,
        f"{prefix}_stk": k, f"{prefix}_std": d,
    })
    return out


def main():
    m1, m5, m15 = load("M1"), load("M5"), load("M15")

    f5 = tf_features(m5, "m5", 300)
    c5, a5 = m5["close"], f5["m5_atr"]
    f5["m5_atr_pts"] = a5 / PT
    for kk in (1, 3, 12, 48):
        f5[f"m5_ret{kk}"] = (c5 - c5.shift(kk)) / a5
    f5["m5_range"] = (m5["high"] - m5["low"]) / a5
    f5["m5_hh48"] = (m5["high"].rolling(48).max() - c5) / a5
    f5["m5_ll48"] = (c5 - m5["low"].rolling(48).min()) / a5
    f5["m5_spread"] = m5["spread"].astype(float)
    t = pd.to_datetime(m5["time"], unit="s")
    f5["hour"] = t.dt.hour.astype(float)          # server time
    f5["dow"] = t.dt.day_of_week.astype(float)
    f5["m5_close"] = c5
    f5["time"] = m5["time"]

    # M15: last CLOSED bar at the M5 close time
    f15 = tf_features(m15, "m15", 900)
    f15 = f15.drop(columns=["m15_e50slope"])
    f15["m15_atr_ratio"] = f15["m15_atr"]          # converted below
    ds = pd.merge_asof(f5.sort_values("close_time"), f15.sort_values("close_time"),
                       on="close_time", direction="backward", allow_exact_matches=True)
    ds["m15_atr_ratio"] = ds["m15_atr"] / ds["m5_atr"]

    # M1: stoch + distance to the 50-bar swing (drives the SL distance)
    k1, _ = stoch(m1)
    m1f = pd.DataFrame({"close_time": m1["time"] + 60, "m1_stk": k1,
                        "m1_sw_lo": m1["low"].rolling(49).min(),
                        "m1_sw_hi": m1["high"].rolling(49).max()})
    ds = pd.merge_asof(ds, m1f, on="close_time", direction="backward", allow_exact_matches=True)
    ds["m1_dlo"] = (ds["m5_close"] - ds["m1_sw_lo"]) / ds["m5_atr"]
    ds["m1_dhi"] = (ds["m1_sw_hi"] - ds["m5_close"]) / ds["m5_atr"]

    # trend filter exactly like MGridBS entry filter (M5 OR M15 EMA50 vs EMA200)
    ds["buy_ok"] = (ds["m5_e50"] > ds["m5_e200"]) | (ds["m15_e50"] > ds["m15_e200"])
    ds["sell_ok"] = (ds["m5_e50"] < ds["m5_e200"]) | (ds["m15_e50"] < ds["m15_e200"])

    # entry = first M1 bar at/after the M5 close; skip if the market was closed (gap > 10 min)
    mt = m1["time"].to_numpy()
    ei = np.searchsorted(mt, ds["close_time"].to_numpy())
    ei = np.minimum(ei, len(mt) - 1)
    gap = mt[ei] - ds["close_time"].to_numpy()
    ds["entry_i"] = ei
    ds["entry_time"] = mt[ei]
    ds = ds[(gap >= 0) & (gap <= 600)].copy()
    ds = ds.iloc[400:]                                  # indicator warm-up (EMA200 on M15)
    ds = ds.dropna().reset_index(drop=True)

    o, h, l, c = (m1[x].to_numpy(float) for x in ("open", "high", "low", "close"))
    s = m1["spread"].to_numpy(float)
    idx = ds["entry_i"].to_numpy(np.int64)
    for side, isb in (("buy", True), ("sell", False)):
        pnl, nf, rs, ex, sd = sim_many(idx, isb, o, h, l, c, s, PT, HORIZON)
        ds[f"{side}_pnl"], ds[f"{side}_fills"], ds[f"{side}_reason"] = pnl, nf, rs
        ds[f"{side}_exit_i"], ds[f"{side}_sldist"] = ex, sd
        ds[f"{side}_exit_time"] = mt[ex]
    ds.to_pickle("data/dataset.pkl")
    print("rows", len(ds), "from", pd.to_datetime(ds["time"].iloc[0], unit="s"),
          "to", pd.to_datetime(ds["time"].iloc[-1], unit="s"))
    for side in ("buy", "sell"):
        sub = ds[ds[f"{side}_ok"]]
        r = sub[f"{side}_reason"].value_counts(normalize=True).sort_index()
        print(f"{side.upper()} (trend ok, every bar): n={len(sub)}  mean $={sub[f'{side}_pnl'].mean():.2f}  "
              f"win%={(sub[f'{side}_pnl'] > 0).mean() * 100:.1f}  reasons(1TP 2SL 3BE 4TO)={r.round(3).to_dict()}")


if __name__ == "__main__":
    main()

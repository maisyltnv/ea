"""Compare MT5 (AIGoldCheck.mq5 -> aigold_parity.csv) with Python (data/parity_ref.csv).
Usage: .venv/bin/python compare_parity.py <path to aigold_parity.csv>
"""
import sys
import numpy as np
import pandas as pd
import train as T

mt = pd.read_csv(sys.argv[1], encoding="latin-1")
py = pd.read_csv("data/parity_ref.csv")
mt.columns = ["time"] + T.FEATS + ["buy_ok", "sell_ok", "pred_buy", "pred_sell"]
m = py.merge(mt, on="time", suffixes=("_py", "_mt"))
print(f"matched bars: {len(m)} (python {len(py)}, mt5 {len(mt)})")
if len(m) == 0:
    sys.exit("no common bars")
print(f"{'feature':16s} {'max |diff|':>11s} {'median |diff|':>14s}  python-range")
for f in T.FEATS + ["pred_buy", "pred_sell"]:
    d = (m[f + "_py"] - m[f + "_mt"]).abs()
    print(f"{f:16s} {d.max():11.5f} {d.median():14.6f}  [{m[f + '_py'].min():.2f} .. {m[f + '_py'].max():.2f}]")
for s in ("buy_ok", "sell_ok"):
    print(s, "agree:", float((m[s + "_py"].astype(int) == m[s + "_mt"].astype(int)).mean()))

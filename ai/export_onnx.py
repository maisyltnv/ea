"""Export the entry models to ONNX for MQL5 and write a parity file.

Out: ../AIGold_buy.onnx, ../AIGold_sell.onnx (embedded into AIGold.ex5 as resources),
     data/parity_ref.csv  (Python features + predictions for the last 300 M5 bars, to
                           compare with AIGoldCheck.mq5 output on the same GOLDi chart).
"""
import json
import numpy as np
import pandas as pd
import lightgbm as lgb
import onnxruntime as ort
from onnxmltools import convert_lightgbm
from onnxmltools.convert.common.data_types import FloatTensorType
import train as T

N = len(T.FEATS)
res = json.load(open("data/result_cap0.json"))["chosen"]
ds = pd.read_pickle("data/dataset.pkl").sort_values("time").reset_index(drop=True)
X = ds[T.FEATS].to_numpy(np.float32)
for side in ("buy", "sell"):
    b = lgb.Booster(model_file=f"data/model_{side}.txt")
    assert b.num_feature() == N, (b.num_feature(), N)
    onx = convert_lightgbm(b, initial_types=[("input", FloatTensorType([None, N]))], target_opset=12)
    path = f"../AIGold_{side}.onnx"
    open(path, "wb").write(onx.SerializeToString())
    sess = ort.InferenceSession(path)
    p_onnx = sess.run(None, {"input": X[-5000:]})[0].ravel()
    p_lgb = b.predict(X[-5000:])
    print(side, "outputs", [(o.name, o.shape) for o in sess.get_outputs()],
          "max |onnx-lgb| =", float(np.abs(p_onnx - p_lgb).max()))
    ds[f"pred_{side}"] = b.predict(X)

ref = ds.tail(300)[["time"] + T.FEATS + ["buy_ok", "sell_ok", "pred_buy", "pred_sell"]]
ref.to_csv("data/parity_ref.csv", index=False)
print("features", N, T.FEATS)
print("thresholds buy %.4f sell %.4f" % (res["thr_buy"], res["thr_sell"]))

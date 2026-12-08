//+------------------------------------------------------------------+
//| AIGoldCheck.mq5 — READ-ONLY. Writes the AI's 23 inputs + predictions
//| for the last closed M5 bars to MQL5/Files/aigold_parity.csv, so they
//| can be compared with Python (ai/data/parity_ref.csv). No trading.
//+------------------------------------------------------------------+
#property script_show_inputs
#property version "1.00"
#include "AIGoldFeatures.mqh"
#resource "AIGold_buy.onnx" as uchar g_buyOnnx[]
#resource "AIGold_sell.onnx" as uchar g_sellOnnx[]

input int BarsToCheck = 1000;

void OnStart() {
  const string sym = _Symbol;
  if (!AIFeaturesInit(sym)) { Print("AIGoldCheck: indicator init failed"); return; }
  long hb = AIModelCreate(g_buyOnnx), hs = AIModelCreate(g_sellOnnx);
  if (hb == INVALID_HANDLE || hs == INVALID_HANDLE) { Print("AIGoldCheck: ONNX load failed, err ", GetLastError()); return; }
  Sleep(3000);   // let indicators calculate
  int fh = FileOpen("aigold_parity.csv", FILE_WRITE | FILE_CSV | FILE_ANSI, ',');
  if (fh == INVALID_HANDLE) { Print("AIGoldCheck: cannot write file"); return; }
  FileWrite(fh, "time", "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "f13",
            "f14", "f15", "f16", "f17", "f18", "f19", "f20", "f21", "f22", "buy_ok", "sell_ok", "pred_buy", "pred_sell");
  int ok = 0;
  for (int j = BarsToCheck; j >= 1; j--) {
    const datetime T = iTime(sym, PERIOD_M5, j) + 300;     // decision time after M5 bar j closed
    float f[]; bool bOk, sOk; datetime bt; string err;
    if (!AIComputeFeatures(sym, T, f, bOk, sOk, bt, err)) continue;
    double pb, ps;
    if (!AIPredict(hb, f, pb) || !AIPredict(hs, f, ps)) continue;
    string line = IntegerToString((long)bt);
    for (int i = 0; i < AI_NFEAT; i++) line += "," + DoubleToString(f[i], 6);
    line += "," + (bOk ? "1" : "0") + "," + (sOk ? "1" : "0") + "," + DoubleToString(pb, 4) + "," + DoubleToString(ps, 4);
    FileWriteString(fh, line + "\r\n");
    ok++;
  }
  FileClose(fh);
  OnnxRelease(hb); OnnxRelease(hs); AIFeaturesDeinit();
  PrintFormat("AIGoldCheck done: %d bars written to MQL5/Files/aigold_parity.csv (%s)", ok, sym);
}

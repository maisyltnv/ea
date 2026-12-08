//+------------------------------------------------------------------+
//| AIGoldFeatures.mqh — the 23 AI inputs, same math as ai/build_dataset.py
//| All values come from bars that were CLOSED at decision time T
//| (T = open time of the new M5 bar). Distances use price units, so
//| 2-digit (GOLDi) and 3-digit (XAUUSD) brokers give the same numbers.
//+------------------------------------------------------------------+
#property strict

#define AI_NFEAT 23
#define AI_PRICE_UNIT 0.01     // "point" of the training data (GOLDi, 2 digits)

int g_aiE50_5 = INVALID_HANDLE, g_aiE200_5 = INVALID_HANDLE, g_aiAtr_5 = INVALID_HANDLE, g_aiSto_5 = INVALID_HANDLE;
int g_aiE50_15 = INVALID_HANDLE, g_aiE200_15 = INVALID_HANDLE, g_aiAtr_15 = INVALID_HANDLE, g_aiSto_15 = INVALID_HANDLE;
int g_aiSto_1 = INVALID_HANDLE;

bool AIFeaturesInit(const string sym) {
  g_aiE50_5   = iMA(sym, PERIOD_M5, 50, 0, MODE_EMA, PRICE_CLOSE);
  g_aiE200_5  = iMA(sym, PERIOD_M5, 200, 0, MODE_EMA, PRICE_CLOSE);
  g_aiAtr_5   = iATR(sym, PERIOD_M5, 14);
  g_aiSto_5   = iStochastic(sym, PERIOD_M5, 9, 3, 3, MODE_SMA, STO_LOWHIGH);
  g_aiE50_15  = iMA(sym, PERIOD_M15, 50, 0, MODE_EMA, PRICE_CLOSE);
  g_aiE200_15 = iMA(sym, PERIOD_M15, 200, 0, MODE_EMA, PRICE_CLOSE);
  g_aiAtr_15  = iATR(sym, PERIOD_M15, 14);
  g_aiSto_15  = iStochastic(sym, PERIOD_M15, 9, 3, 3, MODE_SMA, STO_LOWHIGH);
  g_aiSto_1   = iStochastic(sym, PERIOD_M1, 9, 3, 3, MODE_SMA, STO_LOWHIGH);
  return g_aiE50_5 != INVALID_HANDLE && g_aiE200_5 != INVALID_HANDLE && g_aiAtr_5 != INVALID_HANDLE &&
         g_aiSto_5 != INVALID_HANDLE && g_aiE50_15 != INVALID_HANDLE && g_aiE200_15 != INVALID_HANDLE &&
         g_aiAtr_15 != INVALID_HANDLE && g_aiSto_15 != INVALID_HANDLE && g_aiSto_1 != INVALID_HANDLE;
}

void AIFeaturesDeinit() {
  int hs[] = {g_aiE50_5, g_aiE200_5, g_aiAtr_5, g_aiSto_5, g_aiE50_15, g_aiE200_15, g_aiAtr_15, g_aiSto_15, g_aiSto_1};
  for (int i = 0; i < ArraySize(hs); i++) if (hs[i] != INVALID_HANDLE) IndicatorRelease(hs[i]);
}

// one indicator value at a shift
bool AIBuf(const int h, const int buf, const int shift, double &v) {
  double a[];
  if (CopyBuffer(h, buf, shift, 1, a) != 1) return false;
  v = a[0];
  return MathIsValidNumber(v);
}

// shift of the last bar of `tf` that was closed at time T
int AIClosedShift(const string sym, const ENUM_TIMEFRAMES tf, const datetime T) {
  const int sec = PeriodSeconds(tf);
  int s = iBarShift(sym, tf, T - sec, false);
  if (s < 0) return -1;
  while (s < Bars(sym, tf) - 1 && iTime(sym, tf, s) + sec > T) s++;
  return s;
}

// f[] gets the 23 features in ai/train.py FEATS order.
bool AIComputeFeatures(const string sym, const datetime T, float &f[], bool &buyOk, bool &sellOk,
                       datetime &barTime, string &err) {
  ArrayResize(f, AI_NFEAT);
  const int s5 = AIClosedShift(sym, PERIOD_M5, T);
  const int s15 = AIClosedShift(sym, PERIOD_M15, T);
  const int s1 = AIClosedShift(sym, PERIOD_M1, T);
  if (s5 < 0 || s15 < 0 || s1 < 0) { err = "no closed bars"; return false; }
  barTime = iTime(sym, PERIOD_M5, s5);

  double c5[], h5[], l5[];
  ArraySetAsSeries(c5, true); ArraySetAsSeries(h5, true); ArraySetAsSeries(l5, true);
  if (CopyClose(sym, PERIOD_M5, s5, 49, c5) != 49 || CopyHigh(sym, PERIOD_M5, s5, 48, h5) != 48 ||
      CopyLow(sym, PERIOD_M5, s5, 48, l5) != 48) { err = "M5 history"; return false; }
  double h1[], l1[];
  if (CopyHigh(sym, PERIOD_M1, s1, 49, h1) != 49 || CopyLow(sym, PERIOD_M1, s1, 49, l1) != 49) { err = "M1 history"; return false; }
  const double c15 = iClose(sym, PERIOD_M15, s15);

  double e50, e50b, e200, atr, k5, d5, e50q, e200q, atrq, k15, d15, k1;
  if (!AIBuf(g_aiE50_5, 0, s5, e50) || !AIBuf(g_aiE50_5, 0, s5 + 6, e50b) || !AIBuf(g_aiE200_5, 0, s5, e200) ||
      !AIBuf(g_aiAtr_5, 0, s5, atr) || !AIBuf(g_aiSto_5, 0, s5, k5) || !AIBuf(g_aiSto_5, 1, s5, d5) ||
      !AIBuf(g_aiE50_15, 0, s15, e50q) || !AIBuf(g_aiE200_15, 0, s15, e200q) || !AIBuf(g_aiAtr_15, 0, s15, atrq) ||
      !AIBuf(g_aiSto_15, 0, s15, k15) || !AIBuf(g_aiSto_15, 1, s15, d15) || !AIBuf(g_aiSto_1, 0, s1, k1)) {
    err = "indicators not ready"; return false;
  }
  if (atr <= 0.0 || atrq <= 0.0 || c15 <= 0.0) { err = "atr/close zero"; return false; }

  const double c = c5[0];
  const double hh48 = h5[ArrayMaximum(h5)], ll48 = l5[ArrayMinimum(l5)];
  const double swHi = h1[ArrayMaximum(h1)], swLo = l1[ArrayMinimum(l1)];
  f[0]  = (float)((c - e50) / atr);
  f[1]  = (float)((c - e200) / atr);
  f[2]  = (float)((e50 - e200) / atr);
  f[3]  = (float)((e50 - e50b) / atr);
  f[4]  = (float)k5;
  f[5]  = (float)d5;
  f[6]  = (float)(atr / AI_PRICE_UNIT);
  f[7]  = (float)((c - c5[1]) / atr);
  f[8]  = (float)((c - c5[3]) / atr);
  f[9]  = (float)((c - c5[12]) / atr);
  f[10] = (float)((c - c5[48]) / atr);
  f[11] = (float)((iHigh(sym, PERIOD_M5, s5) - iLow(sym, PERIOD_M5, s5)) / atr);
  f[12] = (float)((hh48 - c) / atr);
  f[13] = (float)((c - ll48) / atr);
  f[14] = (float)((c15 - e50q) / atrq);
  f[15] = (float)((c15 - e200q) / atrq);
  f[16] = (float)((e50q - e200q) / atrq);
  f[17] = (float)k15;
  f[18] = (float)d15;
  f[19] = (float)(atrq / atr);
  f[20] = (float)k1;
  f[21] = (float)((c - swLo) / atr);
  f[22] = (float)((swHi - c) / atr);
  buyOk  = (e50 > e200) || (e50q > e200q);
  sellOk = (e50 < e200) || (e50q < e200q);
  return true;
}

// EMA50 vs EMA200 on the last CLOSED M5 and M15 bars at time T (+1 up, -1 down, 0 equal)
bool AITrend(const string sym, const datetime T, int &dir5, int &dir15) {
  const int s5 = AIClosedShift(sym, PERIOD_M5, T), s15 = AIClosedShift(sym, PERIOD_M15, T);
  if (s5 < 0 || s15 < 0) return false;
  double a, b, c, d;
  if (!AIBuf(g_aiE50_5, 0, s5, a) || !AIBuf(g_aiE200_5, 0, s5, b) ||
      !AIBuf(g_aiE50_15, 0, s15, c) || !AIBuf(g_aiE200_15, 0, s15, d)) return false;
  dir5 = (a > b) ? 1 : (a < b ? -1 : 0);
  dir15 = (c > d) ? 1 : (c < d ? -1 : 0);
  return true;
}

// ONNX model: input float[1,23] -> output float[1,1] (predicted bundle $ at 0.01 lot)
long AIModelCreate(const uchar &buf[]) {
  long h = OnnxCreateFromBuffer(buf, ONNX_DEFAULT);
  if (h == INVALID_HANDLE) return INVALID_HANDLE;
  ulong in_shape[] = {1, AI_NFEAT};
  ulong out_shape[] = {1, 1};
  if (!OnnxSetInputShape(h, 0, in_shape) || !OnnxSetOutputShape(h, 0, out_shape)) {
    OnnxRelease(h);
    return INVALID_HANDLE;
  }
  return h;
}

bool AIPredict(const long h, const float &f[], double &out) {
  matrixf x(1, AI_NFEAT);
  for (int i = 0; i < AI_NFEAT; i++) x[0][i] = f[i];
  matrixf y(1, 1);
  if (!OnnxRun(h, ONNX_NO_CONVERSION, x, y)) return false;
  out = (double)y[0][0];
  return MathIsValidNumber(out);
}

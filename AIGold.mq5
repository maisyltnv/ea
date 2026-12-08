//+------------------------------------------------------------------+
//| AIGold.mq5 — opens GOLD bundles by itself (DEMO TEST ONLY)
//|
//| v1.10 rule-only robot (UseAI=false). Every new M5 bar, when no bundle is open:
//|   1. trend: EMA50 vs EMA200 on the last closed M5 AND M15 bars must agree
//|      (TrendBothTF=false -> M5 OR M15, as v1.00 / MGridBS)
//|   2. Stoch 9/3/3 on StochTF (M15), last closed bar: BUY %K <= 20, SELL %K >= 80
//|   3. UseAI=true: also the AI score (ONNX, ai/) must be >= its threshold
//| Only ONE chart may run AIGold per symbol+magic (lock); a 2nd copy refuses to start.
//| Bundle = MGridBS rules: SL from M1 swing (>= MinSLDistance), 7 equal grid
//| limit legs entry->SL, TP = entry + RR x SL distance on every leg,
//| break-even: least-profit entry +BETrigger -> all SL = entry +BELock, grid removed.
//| One bundle at a time. History test (May-Nov 2026): it LOST money — watch only.
//+------------------------------------------------------------------+
#property copyright "AIGold"
#property version   "1.10"
#property strict

#include <Trade\Trade.mqh>
#include "AIGoldFeatures.mqh"
#resource "AIGold_buy.onnx" as uchar g_buyOnnx[]
#resource "AIGold_sell.onnx" as uchar g_sellOnnx[]

input group "Safety"
input bool   AllowRealAccount   = false;   // false: refuses to trade on any non-demo account
input long   MagicNumber        = 777001;
input double DailyLossPercent   = 20.0;    // equity vs day-start base: close all + stop until next server day (0=off)
input int    MaxBundlesPerDay   = 0;       // bundles opened per server day (0=no limit; always max 1 open at once)
input group "Entry rules"
input bool   TrendBothTF        = true;    // true: M5 AND M15 EMA50/EMA200 must agree; false: M5 OR M15
input bool   UseStochFilter     = true;
input ENUM_TIMEFRAMES StochTF   = PERIOD_M15; // Stoch 9/3/3 timeframe (last closed bar)
input double StochBuyMax        = 20.0;    // BUY needs %K <= this
input double StochSellMin       = 80.0;    // SELL needs %K >= this
input group "AI"
input bool   UseAI              = false;   // false = rule-only robot (AI score only logged); true = AI score must also pass
input double BuyThreshold       = 14.63;   // open BUY when predicted bundle $ >= this (chosen on validation)
input double SellThreshold      = 12.13;   // open SELL when predicted bundle $ >= this
input group "Bundle (same as MGridBS, price distances in $)"
input double LotPerLeg          = 0.01;
input int    GridLegs           = 7;
input int    SwingLookbackM1    = 50;      // swing = lowest low / highest high of the last 49 closed M1 bars + price now
input double SwingBuffer        = 2.00;    // SL = swing -/+ this (MGridBS 200 points on GOLDi)
input double MinSLDistance      = 80.00;   // SL at least this far from entry (MGridBS 8000 points)
input double TPRiskReward       = 1.5;     // TP = entry +/- this x SL distance
input double BETrigger          = 10.00;   // least-profit entry in profit >= this -> break-even (MGridBS 1000 points)
input double BELock             = 0.50;    // break-even SL = that entry +/- this (MGridBS 50 points)
input int    SlippagePoints     = 30;

CTrade trade;
long     g_hBuy = INVALID_HANDLE, g_hSell = INVALID_HANDLE;
datetime g_lastBar = 0;
double   g_lastPB = 0.0, g_lastPS = 0.0;
bool     g_lastBOk = false, g_lastSOk = false;
string   g_status = "";
string   g_gvBase, g_gvDay, g_gvStop, g_gvLock, g_gvBeat;
int      g_stoHandle = INVALID_HANDLE;
double   g_token = 0.0;          // this chart's lock id
bool     g_aiReady = false;
string   g_lastRule = "";

//--- one-chart lock: owner refreshes a heartbeat every 5 s; a lock older than 30 s is free
bool LockFreeOrMine() {
  if (!GlobalVariableCheck(g_gvLock)) return true;
  if (GlobalVariableGet(g_gvLock) == g_token) return true;
  return (double)TimeLocal() - GlobalVariableGet(g_gvBeat) > 30.0;
}
bool HoldLock() {
  if (!LockFreeOrMine()) return false;
  GlobalVariableSet(g_gvLock, g_token);
  GlobalVariableSet(g_gvBeat, (double)TimeLocal());
  return true;
}

bool IsDemo() { return AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO; }
bool TradingAllowedAccount() { return IsDemo() || AllowRealAccount; }
double Np(const double p) { return NormalizeDouble(p, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS)); }

double NormLot(const double lots) {
  const double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
  const double mn = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN), mx = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
  double v = (step > 0) ? MathFloor(lots / step + 1e-9) * step : lots;
  return MathMax(mn, MathMin(mx, v));
}

int OnInit() {
  if (!TradingAllowedAccount()) {
    Alert("AIGold: this is NOT a demo account — AIGold refuses to trade (AllowRealAccount=false).");
    return INIT_FAILED;
  }
  const string s = _Symbol;
  if (StringFind(s, "XAU") < 0 && StringFind(s, "GOLD") < 0) {
    Alert("AIGold: attach to a gold chart (XAUUSD / GOLD), not ", s);
    return INIT_FAILED;
  }
  g_gvLock = StringFormat("AIGold_lock_%s_%I64d", s, MagicNumber);
  g_gvBeat = StringFormat("AIGold_beat_%s_%I64d", s, MagicNumber);
  MathSrand((uint)(GetTickCount() ^ (uint)ChartID()));
  g_token = 1.0 + (double)(MathRand() * 32768 + MathRand());
  if (!HoldLock()) {
    Alert("AIGold: already running on another ", s, " chart — remove it there first. This copy will not trade.");
    return INIT_FAILED;
  }
  if (!AIFeaturesInit(s)) { Alert("AIGold: indicator init failed"); return INIT_FAILED; }
  g_stoHandle = iStochastic(s, StochTF, 9, 3, 3, MODE_SMA, STO_LOWHIGH);
  if (g_stoHandle == INVALID_HANDLE) { Alert("AIGold: Stochastic init failed"); return INIT_FAILED; }
  g_hBuy = AIModelCreate(g_buyOnnx);
  g_hSell = AIModelCreate(g_sellOnnx);
  g_aiReady = (g_hBuy != INVALID_HANDLE && g_hSell != INVALID_HANDLE);
  if (!g_aiReady && UseAI) {
    Alert("AIGold: AI model (ONNX) failed to load, error ", GetLastError());
    return INIT_FAILED;
  }
  trade.SetExpertMagicNumber(MagicNumber);
  trade.SetDeviationInPoints(SlippagePoints);
  trade.SetTypeFillingBySymbol(s);
  g_gvBase = StringFormat("AIGold_base_%I64d", MagicNumber);
  g_gvDay  = StringFormat("AIGold_day_%I64d", MagicNumber);
  g_gvStop = StringFormat("AIGold_stop_%I64d", MagicNumber);
  PrintFormat("AIGold 1.10 started on %s, account %I64d (%s): trend %s, Stoch %s %s (BUY<=%.0f SELL>=%.0f), AI %s",
              s, AccountInfoInteger(ACCOUNT_LOGIN), IsDemo() ? "DEMO" : "REAL",
              TrendBothTF ? "M5 AND M15" : "M5 OR M15", UseStochFilter ? "on" : "off", EnumToString(StochTF),
              StochBuyMax, StochSellMin, UseAI ? StringFormat("on (BUY %.2f SELL %.2f)", BuyThreshold, SellThreshold) : "off");
  EventSetTimer(5);
  return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) {
  EventKillTimer();
  if (GlobalVariableCheck(g_gvLock) && GlobalVariableGet(g_gvLock) == g_token) {
    GlobalVariableDel(g_gvLock);
    GlobalVariableDel(g_gvBeat);
  }
  if (g_stoHandle != INVALID_HANDLE) IndicatorRelease(g_stoHandle);
  if (g_hBuy != INVALID_HANDLE) OnnxRelease(g_hBuy);
  if (g_hSell != INVALID_HANDLE) OnnxRelease(g_hSell);
  AIFeaturesDeinit();
  Comment("");
}

//--- bundle state ---------------------------------------------------
int CountPositions(int &side, double &worst, double &minSL, double &maxSL) {
  int n = 0; side = -1; worst = 0.0; minSL = DBL_MAX; maxSL = 0.0;
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong tk = PositionGetTicket(i);
    if (tk == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
    const int t = (int)PositionGetInteger(POSITION_TYPE);
    const double e = PositionGetDouble(POSITION_PRICE_OPEN), sl = PositionGetDouble(POSITION_SL);
    if (n == 0 || (t == POSITION_TYPE_BUY ? e > worst : e < worst)) worst = e;   // least-profit entry
    side = t; n++;
    minSL = MathMin(minSL, sl); maxSL = MathMax(maxSL, sl);
  }
  return n;
}

int CountPendings() {
  int n = 0;
  for (int i = OrdersTotal() - 1; i >= 0; i--) {
    const ulong ot = OrderGetTicket(i);
    if (ot == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;
    n++;
  }
  return n;
}

void DeletePendings() {
  for (int i = OrdersTotal() - 1; i >= 0; i--) {
    const ulong ot = OrderGetTicket(i);
    if (ot == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;
    if (!trade.OrderDelete(ot)) Print("AIGold: delete pending #", ot, " failed ", trade.ResultRetcodeDescription());
  }
}

void CloseAll(const string why) {
  DeletePendings();
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong tk = PositionGetTicket(i);
    if (tk == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
    if (!trade.PositionClose(tk)) Print("AIGold: close #", tk, " failed ", trade.ResultRetcodeDescription());
  }
  Print("AIGold: closed all — ", why);
}

//--- break-even: least-profit entry +BETrigger -> every SL = entry +/- BELock, grid removed
void ManageBreakEven() {
  int side; double worst, minSL, maxSL;
  if (CountPositions(side, worst, minSL, maxSL) == 0) return;
  const bool isBuy = (side == POSITION_TYPE_BUY);
  const double px = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
  const double beSL = Np(isBuy ? worst + BELock : worst - BELock);
  const double pt = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
  // already at break-even (stateless: survives restart)
  if (isBuy ? (minSL >= beSL - pt) : (maxSL > 0.0 && maxSL <= beSL + pt)) {
    if (CountPendings() > 0) DeletePendings();
    return;
  }
  if ((isBuy ? px - worst : worst - px) < BETrigger) return;
  DeletePendings();
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong tk = PositionGetTicket(i);
    if (tk == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
    const double sl = PositionGetDouble(POSITION_SL), tp = PositionGetDouble(POSITION_TP);
    if (isBuy ? (sl >= beSL - pt) : (sl > 0.0 && sl <= beSL + pt)) continue;
    if (!trade.PositionModify(tk, beSL, tp)) Print("AIGold: BE modify #", tk, " failed ", trade.ResultRetcodeDescription());
  }
  PrintFormat("AIGold: break-even — least-profit entry %.2f, every SL -> %.2f", worst, beSL);
}

//--- daily loss + bundles per day (server day)
datetime ServerDayStart() { return (datetime)((long)TimeCurrent() / 86400 * 86400); }

bool DailyStopActive() {
  const datetime d = ServerDayStart();
  if ((datetime)GlobalVariableGet(g_gvDay) != d) {
    GlobalVariableSet(g_gvDay, (double)d);
    GlobalVariableSet(g_gvBase, MathMin(AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoDouble(ACCOUNT_EQUITY)));
    GlobalVariableSet(g_gvStop, 0.0);
  }
  if (GlobalVariableGet(g_gvStop) > 0.5) return true;
  if (DailyLossPercent <= 0.0) return false;
  const double base = GlobalVariableGet(g_gvBase);
  if (base > 0.0 && AccountInfoDouble(ACCOUNT_EQUITY) - base <= -base * DailyLossPercent / 100.0) {
    GlobalVariableSet(g_gvStop, 1.0);
    CloseAll(StringFormat("daily loss %.1f%% of %.2f reached", DailyLossPercent, base));
    return true;
  }
  return false;
}

int BundlesOpenedToday() {
  if (!HistorySelect(ServerDayStart(), TimeCurrent() + 60)) return 0;
  int n = 0;
  for (int i = HistoryDealsTotal() - 1; i >= 0; i--) {
    const ulong d = HistoryDealGetTicket(i);
    if (HistoryDealGetInteger(d, DEAL_MAGIC) != MagicNumber || HistoryDealGetString(d, DEAL_SYMBOL) != _Symbol) continue;
    if (HistoryDealGetInteger(d, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
    if (HistoryDealGetString(d, DEAL_COMMENT) == "AIGold") n++;
  }
  return n;
}

//--- open a bundle
bool OpenBundle(const bool isBuy) {
  const double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK), bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
  const double entry = isBuy ? ask : bid;
  double lo[], hi[];
  const int n = SwingLookbackM1 - 1;
  if (CopyLow(_Symbol, PERIOD_M1, 1, n, lo) != n || CopyHigh(_Symbol, PERIOD_M1, 1, n, hi) != n) return false;
  double sl;
  if (isBuy) {
    sl = MathMin(lo[ArrayMinimum(lo)], bid) - SwingBuffer;
    if (entry - sl < MinSLDistance) sl = entry - MinSLDistance;
  } else {
    sl = MathMax(hi[ArrayMaximum(hi)], bid) + SwingBuffer;
    if (sl - entry < MinSLDistance) sl = entry + MinSLDistance;
  }
  const double dist = MathAbs(entry - sl);
  const double tp = Np(isBuy ? entry + TPRiskReward * dist : entry - TPRiskReward * dist);
  sl = Np(sl);
  const double lot = NormLot(LotPerLeg);
  const bool ok = isBuy ? trade.Buy(lot, _Symbol, 0.0, sl, tp, "AIGold") : trade.Sell(lot, _Symbol, 0.0, sl, tp, "AIGold");
  if (!ok || (trade.ResultRetcode() != TRADE_RETCODE_DONE && trade.ResultRetcode() != TRADE_RETCODE_PLACED)) {
    Print("AIGold: open ", isBuy ? "BUY" : "SELL", " failed ", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
    return false;
  }
  const double fill = (trade.ResultPrice() > 0.0) ? trade.ResultPrice() : entry;
  // grid legs spread evenly between the real fill and the SL
  const double pt = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
  const double minD = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL), 1.0) * pt;
  const double span = isBuy ? fill - (sl + minD) : (sl - minD) - fill;
  const double step = span / (GridLegs + 1);
  int placed = 0;
  for (int g = 1; g <= GridLegs && step > 0.0; g++) {
    const double p = Np(isBuy ? fill - step * g : fill + step * g);
    const bool r = isBuy ? trade.BuyLimit(lot, p, _Symbol, sl, tp, ORDER_TIME_GTC, 0, StringFormat("AIGold-g%d", g))
                         : trade.SellLimit(lot, p, _Symbol, sl, tp, ORDER_TIME_GTC, 0, StringFormat("AIGold-g%d", g));
    if (r) placed++; else Print("AIGold: grid leg ", g, " failed ", trade.ResultRetcodeDescription());
  }
  PrintFormat("AIGold: OPEN %s %.2f lot @ %.2f  SL %.2f (%.2f away)  TP %.2f  grid %d legs step %.2f  [%s]",
              isBuy ? "BUY" : "SELL", lot, fill, sl, dist, tp, placed, step, g_lastRule);
  return true;
}

//--- main ------------------------------------------------------------
void ShowStatus() {
  Comment(StringFormat("AIGold 1.10  %s  %s\nlast M5 bar: %s\nAI %s: BUY %.2f  SELL %.2f\n%s",
                       _Symbol, IsDemo() ? "DEMO" : "REAL", g_lastRule,
                       UseAI ? "on" : "off (log only)", g_lastPB, g_lastPS, g_status));
}

void Work() {
  if (!TradingAllowedAccount()) { g_status = "NOT DEMO — stopped"; ShowStatus(); return; }
  if (!HoldLock()) { g_status = "another chart runs AIGold — this copy does nothing"; ShowStatus(); return; }
  int side; double worst, minSL, maxSL;
  const int npos = CountPositions(side, worst, minSL, maxSL);
  if (npos == 0 && CountPendings() > 0) DeletePendings();      // bundle ended at SL/TP -> remove leftover grid
  if (npos > 0) ManageBreakEven();
  const bool stopped = DailyStopActive();

  const datetime bar = iTime(_Symbol, PERIOD_M5, 0);
  if (bar == 0 || bar == g_lastBar) { ShowStatus(); return; }
  // rules: trend (M5 AND/OR M15) + Stoch on StochTF, all from bars closed at `bar`
  int d5, d15;
  if (!AITrend(_Symbol, bar, d5, d15)) { g_status = "waiting: trend indicators"; ShowStatus(); return; }
  const bool tUp = TrendBothTF ? (d5 > 0 && d15 > 0) : (d5 > 0 || d15 > 0);
  const bool tDn = TrendBothTF ? (d5 < 0 && d15 < 0) : (d5 < 0 || d15 < 0);
  double k = 50.0;
  if (UseStochFilter) {
    const int ss = AIClosedShift(_Symbol, StochTF, bar);
    if (ss < 0 || !AIBuf(g_stoHandle, 0, ss, k)) { g_status = "waiting: Stochastic"; ShowStatus(); return; }
  }
  const bool bOk = tUp && (!UseStochFilter || k <= StochBuyMax);
  const bool sOk = tDn && (!UseStochFilter || k >= StochSellMin);
  // AI score: required only when UseAI, otherwise just logged
  double pb = 0.0, ps = 0.0;
  bool aiOk = false;
  if (g_aiReady) {
    float f[]; bool fb, fs; datetime bt; string err;
    aiOk = AIComputeFeatures(_Symbol, bar, f, fb, fs, bt, err) && AIPredict(g_hBuy, f, pb) && AIPredict(g_hSell, f, ps);
  }
  if (UseAI && !aiOk) { g_status = "waiting: AI inputs"; ShowStatus(); return; }
  g_lastBar = bar; g_lastPB = pb; g_lastPS = ps; g_lastBOk = bOk; g_lastSOk = sOk;
  g_lastRule = StringFormat("trend M5 %s M15 %s | Stoch %s %.1f | BUY %s  SELL %s",
                            d5 > 0 ? "up" : (d5 < 0 ? "down" : "flat"), d15 > 0 ? "up" : (d15 < 0 ? "down" : "flat"),
                            StringSubstr(EnumToString(StochTF), 7), k, bOk ? "OK" : "no", sOk ? "OK" : "no");
  PrintFormat("AIGold bar %s: %s  [AI %s buy %.2f sell %.2f]", TimeToString(iTime(_Symbol, PERIOD_M5, 1)), g_lastRule,
              UseAI ? "on" : "off", pb, ps);

  if (stopped) { g_status = "daily loss stop — no new bundles until next server day"; ShowStatus(); return; }
  if (npos > 0 || CountPendings() > 0) { g_status = "bundle open — waiting for SL / TP / break-even"; ShowStatus(); return; }
  if (MaxBundlesPerDay > 0 && BundlesOpenedToday() >= MaxBundlesPerDay) { g_status = "daily bundle limit reached"; ShowStatus(); return; }
  const bool cb = bOk && (!UseAI || pb >= BuyThreshold), cs = sOk && (!UseAI || ps >= SellThreshold);
  if (!cb && !cs) { g_status = "no signal"; ShowStatus(); return; }
  if (TimeCurrent() - bar > 120) { g_status = "signal came late in the bar (restart?) — skipped"; ShowStatus(); return; }
  const bool goBuy = cb && (!cs || !UseAI || (pb - BuyThreshold) >= (ps - SellThreshold));
  g_status = OpenBundle(goBuy) ? "bundle opened" : "open failed — see Experts log";
  ShowStatus();
}

void OnTick() { Work(); }
void OnTimer() { Work(); }

//+------------------------------------------------------------------+
//| EMAAI.mq5 — M1 EMA pullback scalper for GOLD (DEMO TEST ONLY)
//|
//| v1.00  Rules (as written by the user; distances are price $, 100 points on GOLDi = $1.00):
//|   BUY : M1 EMA9 > EMA26 > EMA50, the last CLOSED M1 bar closes between EMA26 and EMA9
//|         and is green  -> BUY at market on the next bar open.
//|   SELL: mirror (EMA9 < EMA26 < EMA50, close between EMA9 and EMA26, bar is red).
//|   SL  : EMA26 -/+ SLOffset ($1.00). dist = distance from the fill to SL.
//|         dist <= SmallSLMax ($4.00) -> TP = TPFixed ($4.50)
//|         dist <= MaxSL ($6.00)       -> TP = TPRiskReward x dist
//|         dist >  MaxSL               -> no trade.
//|   Lot : 0.01 -> 0.02 -> 0.03 after each WIN; any loss -> 0.01; after the 0.03 trade -> 0.01.
//|   One trade at a time. Only ONE chart per symbol+magic may run it (lock).
//|   History test (ai/emaai_backtest.py): with a 21-30 point spread it LOST money — demo watch only.
//+------------------------------------------------------------------+
#property copyright "EMAAI"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

input group "Safety"
input bool   AllowRealAccount = false;   // false: refuses to trade on any non-demo account
input long   MagicNumber      = 777002;
input double DailyLossPercent = 20.0;    // equity vs day-start base: close all + stop until next server day (0=off)
input group "Entry (M1)"
input int    EmaFast          = 9;
input int    EmaMid           = 26;
input int    EmaSlow          = 50;
input double MaxSpread        = 0.0;     // skip the signal when spread (price $) is above this; 0 = no filter (spec)
input int    LateSeconds      = 20;      // skip a signal seen later than this after the bar opened
input group "SL / TP (price $)"
input double SLOffset         = 1.00;    // SL = EMA26 -/+ this (100 points on GOLDi)
input double SmallSLMax       = 4.00;    // SL distance <= this: fixed TP (400 points)
input double TPFixed          = 4.50;    // fixed TP (450 points)
input double TPRiskReward     = 1.5;     // SL distance > SmallSLMax: TP = this x SL distance
input double MaxSL            = 6.00;    // SL distance > this: skip the trade (600 points)
input group "Lot ladder"
input double LotStart         = 0.01;
input double LotStep          = 0.01;    // added after each win
input double LotMax           = 0.03;    // after the trade at this lot (win or loss) -> back to LotStart
input int    SlippagePoints   = 30;

CTrade   trade;
int      g_hF = INVALID_HANDLE, g_hM = INVALID_HANDLE, g_hS = INVALID_HANDLE;
datetime g_lastBar = 0;
double   g_token = 0.0;
string   g_gvBase, g_gvDay, g_gvStop, g_gvLock, g_gvBeat;
string   g_status = "", g_lastLine = "";

bool IsDemo() { return AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO; }
bool TradingAllowedAccount() { return IsDemo() || AllowRealAccount; }
double Np(const double p) { return NormalizeDouble(p, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS)); }

double NormLot(const double lots) {
  const double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
  const double mn = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN), mx = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
  double v = (step > 0) ? MathFloor(lots / step + 1e-9) * step : lots;
  return MathMax(mn, MathMin(mx, v));
}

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

int OnInit() {
  if (!TradingAllowedAccount()) {
    Alert("EMAAI: this is NOT a demo account — EMAAI refuses to trade (AllowRealAccount=false).");
    return INIT_FAILED;
  }
  const string s = _Symbol;
  if (StringFind(s, "XAU") < 0 && StringFind(s, "GOLD") < 0) {
    Alert("EMAAI: attach to a gold chart (XAUUSD / GOLD), not ", s);
    return INIT_FAILED;
  }
  if (!(EmaFast < EmaMid && EmaMid < EmaSlow)) { Alert("EMAAI: need EmaFast < EmaMid < EmaSlow"); return INIT_FAILED; }
  g_gvLock = StringFormat("EMAAI_lock_%s_%I64d", s, MagicNumber);
  g_gvBeat = StringFormat("EMAAI_beat_%s_%I64d", s, MagicNumber);
  MathSrand((uint)(GetTickCount() ^ (uint)ChartID()));
  g_token = 1.0 + (double)(MathRand() * 32768 + MathRand());
  if (!HoldLock()) {
    Alert("EMAAI: already running on another ", s, " chart — remove it there first. This copy will not trade.");
    return INIT_FAILED;
  }
  g_hF = iMA(s, PERIOD_M1, EmaFast, 0, MODE_EMA, PRICE_CLOSE);
  g_hM = iMA(s, PERIOD_M1, EmaMid, 0, MODE_EMA, PRICE_CLOSE);
  g_hS = iMA(s, PERIOD_M1, EmaSlow, 0, MODE_EMA, PRICE_CLOSE);
  if (g_hF == INVALID_HANDLE || g_hM == INVALID_HANDLE || g_hS == INVALID_HANDLE) { Alert("EMAAI: EMA init failed"); return INIT_FAILED; }
  trade.SetExpertMagicNumber(MagicNumber);
  trade.SetDeviationInPoints(SlippagePoints);
  trade.SetTypeFillingBySymbol(s);
  g_gvBase = StringFormat("EMAAI_base_%I64d", MagicNumber);
  g_gvDay  = StringFormat("EMAAI_day_%I64d", MagicNumber);
  g_gvStop = StringFormat("EMAAI_stop_%I64d", MagicNumber);
  PrintFormat("EMAAI 1.00 started on %s, account %I64d (%s): M1 EMA %d/%d/%d, SL EMA%d -/+ %.2f, TP %.2f (SL<=%.2f) else %.1fR, skip SL>%.2f, lot %.2f..%.2f",
              s, AccountInfoInteger(ACCOUNT_LOGIN), IsDemo() ? "DEMO" : "REAL", EmaFast, EmaMid, EmaSlow, EmaMid,
              SLOffset, TPFixed, SmallSLMax, TPRiskReward, MaxSL, LotStart, LotMax);
  EventSetTimer(5);
  return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) {
  EventKillTimer();
  if (GlobalVariableCheck(g_gvLock) && GlobalVariableGet(g_gvLock) == g_token) {
    GlobalVariableDel(g_gvLock);
    GlobalVariableDel(g_gvBeat);
  }
  if (g_hF != INVALID_HANDLE) IndicatorRelease(g_hF);
  if (g_hM != INVALID_HANDLE) IndicatorRelease(g_hM);
  if (g_hS != INVALID_HANDLE) IndicatorRelease(g_hS);
  Comment("");
}

bool OneValue(const int h, const int shift, double &v) {
  double a[];
  if (CopyBuffer(h, 0, shift, 1, a) != 1) return false;
  v = a[0];
  return MathIsValidNumber(v) && v > 0.0;
}

int CountPositions() {
  int n = 0;
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong tk = PositionGetTicket(i);
    if (tk == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
    n++;
  }
  return n;
}

void CloseAll(const string why) {
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong tk = PositionGetTicket(i);
    if (tk == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
    if (!trade.PositionClose(tk)) Print("EMAAI: close #", tk, " failed ", trade.ResultRetcodeDescription());
  }
  Print("EMAAI: closed all — ", why);
}

//--- daily loss (server day)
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

//--- lot ladder from this EA's closed deals (stateless: survives restart). Win -> +1 step, loss or max reached -> 1.
double NextLot() {
  const int maxStep = (int)MathMax(1.0, MathRound((LotMax - LotStart) / MathMax(LotStep, 1e-9)) + 1.0);
  int step = 1;
  if (HistorySelect(TimeCurrent() - 30 * 86400, TimeCurrent() + 60)) {
    for (int i = 0; i < HistoryDealsTotal(); i++) {
      const ulong d = HistoryDealGetTicket(i);
      if (HistoryDealGetInteger(d, DEAL_MAGIC) != MagicNumber || HistoryDealGetString(d, DEAL_SYMBOL) != _Symbol) continue;
      if (HistoryDealGetInteger(d, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;
      const double pr = HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP) + HistoryDealGetDouble(d, DEAL_COMMISSION);
      if (pr > 0.0 && step < maxStep) step++; else step = 1;
    }
  }
  return NormLot(LotStart + LotStep * (step - 1));
}

bool Open(const bool isBuy, const double ema26, const string why) {
  const double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK), bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
  const double entry = isBuy ? ask : bid;
  double sl = isBuy ? ema26 - SLOffset : ema26 + SLOffset;
  const double dist = isBuy ? entry - sl : sl - entry;
  if (dist <= 0.0) { g_status = "skip: SL on the wrong side of price"; return false; }
  if (dist > MaxSL) { g_status = StringFormat("skip: SL %.2f > MaxSL %.2f", dist, MaxSL); return false; }
  const double tpd = (dist <= SmallSLMax) ? TPFixed : TPRiskReward * dist;
  const double stops = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
  if (dist < stops || tpd < stops) { g_status = "skip: SL/TP closer than broker stop level"; return false; }
  const double tp = Np(isBuy ? entry + tpd : entry - tpd);
  sl = Np(sl);
  const double lot = NextLot();
  const bool ok = isBuy ? trade.Buy(lot, _Symbol, 0.0, sl, tp, "EMAAI") : trade.Sell(lot, _Symbol, 0.0, sl, tp, "EMAAI");
  if (!ok || (trade.ResultRetcode() != TRADE_RETCODE_DONE && trade.ResultRetcode() != TRADE_RETCODE_PLACED)) {
    g_status = StringFormat("open failed %d %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
    Print("EMAAI: ", g_status);
    return false;
  }
  PrintFormat("EMAAI: OPEN %s %.2f lot @ %.2f  SL %.2f (%.2f away)  TP %.2f (%.2f)  spread %.2f  [%s]",
              isBuy ? "BUY" : "SELL", lot, (trade.ResultPrice() > 0.0 ? trade.ResultPrice() : entry), sl, dist, tp, tpd, ask - bid, why);
  g_status = "trade opened";
  return true;
}

void ShowStatus() {
  Comment(StringFormat("EMAAI 1.00  %s  %s\n%s\nnext lot %.2f\n%s", _Symbol, IsDemo() ? "DEMO" : "REAL", g_lastLine, NextLot(), g_status));
}

void Work() {
  if (!TradingAllowedAccount()) { g_status = "NOT DEMO — stopped"; ShowStatus(); return; }
  if (!HoldLock()) { g_status = "another chart runs EMAAI — this copy does nothing"; ShowStatus(); return; }
  const bool stopped = DailyStopActive();
  const datetime bar = iTime(_Symbol, PERIOD_M1, 0);
  if (bar == 0 || bar == g_lastBar) return;
  // the last CLOSED M1 bar is shift 1
  double f, m, s;
  if (!OneValue(g_hF, 1, f) || !OneValue(g_hM, 1, m) || !OneValue(g_hS, 1, s)) { g_status = "waiting: EMA values"; return; }
  const double c = iClose(_Symbol, PERIOD_M1, 1), o = iOpen(_Symbol, PERIOD_M1, 1);
  g_lastBar = bar;
  const bool up = f > m && m > s && c >= m && c <= f && c > o;
  const bool dn = f < m && m < s && c <= m && c >= f && c < o;
  g_lastLine = StringFormat("M1 %s: EMA%d %.2f EMA%d %.2f EMA%d %.2f  close %.2f %s  -> %s", TimeToString(iTime(_Symbol, PERIOD_M1, 1), TIME_MINUTES),
                            EmaFast, f, EmaMid, m, EmaSlow, s, c, c > o ? "green" : (c < o ? "red" : "doji"),
                            up ? "BUY signal" : (dn ? "SELL signal" : "no signal"));
  if (!up && !dn) { g_status = "no signal"; ShowStatus(); return; }
  PrintFormat("EMAAI signal: %s", g_lastLine);
  if (stopped) { g_status = "daily loss stop — no new trades until next server day"; ShowStatus(); return; }
  if (CountPositions() > 0) { g_status = "trade open — one at a time"; ShowStatus(); return; }
  if (TimeCurrent() - bar > LateSeconds) { g_status = "signal came late in the bar (restart?) — skipped"; ShowStatus(); return; }
  const double spread = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
  if (MaxSpread > 0.0 && spread > MaxSpread) { g_status = StringFormat("skip: spread %.2f > MaxSpread %.2f", spread, MaxSpread); ShowStatus(); return; }
  Open(up, m, up ? "BUY" : "SELL");
  ShowStatus();
}

void OnTick() { Work(); }
void OnTimer() { Work(); }

//+------------------------------------------------------------------+
//| EMAGuard.mq5 — YOU open the trades by hand, the EA checks them
//|                (demo only unless AllowRealAccount=true)
//|
//| v6.30  The ladder state (step, base lot, open step, per-order flags) is also saved to a file in MQL5\Files
//|        (EMAGuard_state_<symbol>_<account>.txt) and restored when the EA starts. Before, the step went back to 1
//|        whenever MT5 was restarted without a clean shutdown (the terminal's own saved-variables file stayed empty).
//| v6.20  AllowPendings (default TRUE): your pending orders are kept. Nothing is checked while pending; the checks
//|        run when one FILLS: first order of a step -> EMA table (if UseEmaFilter), SL/TP, lot limit;
//|        old step still open -> opposite direction is closed at once, same direction is an extra order (steps 2+).
//|        A step may start in either direction (BUY 0.10 wins -> next step SELL 0.25 is fine).
//| v6.10  UseEmaFilter (default FALSE): false = no EMA check, BUY or SELL freely; true = the EMA table below.
//|        Either way only ONE direction at a time: extra orders must match the first order's direction.
//| v6.00  5 steps, each x2.5 of the step before (rounded to the nearest lot step):
//|        from 0.10 : 0.10, 0.25, 0.63, 1.56, 3.91      from 0.01 : 0.01, 0.03, 0.06, 0.16, 0.39
//|        WARNING: one SL at step 5 from 0.10 is about -$1,955 (3.91 lot x 500 points).
//| v5.00  Ladder in STEPS. A step starts with your FIRST order and ends when all its orders are closed.
//|   Step 1 : ONE order only, up to MaxFirstLot (0.10).
//|   Steps 2..LadderSteps : several orders, open total up to step-1 lot x LadderMult^(step-1).
//|   An order bigger than what is left is CUT DOWN (partial close), not rejected.
//|   First order of a step : must pass the EMA table; SL = SLPoints (500), TP = TPPoints (750).
//|   Extra orders          : same direction, no EMA check, same SL and TP PRICES as the first order
//|                           (move the first order's TP and they follow). None after the first is closed.
//|   WIN : the first order closes with >= WinPercent (80%) of TPPoints = 600 points, by TP or by hand.
//|         Win -> next step; anything else, or after the last step -> step 1.
//| EMA table (M1 EMA26 / EMA50, current bid price, checked only at open):
//|        EMA26 > EMA50, price above EMA26 : BUY ok,     SELL closed
//|        EMA26 > EMA50, price under EMA26 : BUY ok,     SELL ok
//|        EMA26 < EMA50, price under EMA26 : BUY closed, SELL ok
//|        EMA26 < EMA50, price above EMA26 : BUY ok,     SELL ok
//|        EMA26 = EMA50 : both closed.
//| SL is LOCKED. TP may be moved, never closer to the first order's entry than TPPoints.
//| Pending orders are kept when AllowPendings=true (deleted when false). You can close any position by hand whenever you like.
//| Algo Trading OFF: red warning + alert; EMAGuard CANNOT protect then.
//| 1 point = $0.01 of gold price. EMAAI / AIGold trades (other magics) are not touched.
//+------------------------------------------------------------------+
#property copyright "EMAGuard"
#property version   "6.30"
#property strict

#include <Trade\Trade.mqh>

input group "Safety"
input bool   AllowRealAccount = true;    // false: refuses to run on any non-demo account
input long   ManagedMagic     = 0;       // 0 = trades you open by hand
input group "Rules (M1)"
input bool   UseEmaFilter     = false;   // true: the first order of a step must pass the EMA26/EMA50 table; false: BUY or SELL freely
input int    EmaMid           = 26;
input int    EmaSlow          = 50;
input int    SLPoints         = 500;     // SL from the first order, gold points (500 = $5.00 of price), locked
input int    TPPoints         = 750;     // TP from the first order, gold points; may be moved further, never closer
input double WinPercent       = 80.0;    // win = first order closed with at least this % of TPPoints
input group "Lot ladder"
input double MaxFirstLot      = 0.10;    // step 1: one order up to this lot
input double BoxLot           = 0.10;    // starting value of the lot box on the chart
input bool   UseLadder        = true;    // false: every trade is step 1
input double LadderMult       = 2.5;     // step limit multiplier after each win
input int    LadderSteps      = 5;       // after this step -> step 1 again
input bool   ShowButtons      = true;    // BUY / SELL buttons on the chart
input group "Behaviour"
input bool   LockSLTP         = true;    // enforce the SL lock and the minimum TP
input bool   AllowPendings    = true;    // true: keep your pending orders (checked when they fill); false: delete them
input int    AdoptSeconds     = 60;      // first order already open longer than this when first seen: adopted, not checked
input int    MaxTries         = 10;      // failed SL/TP or trim attempts before the position is closed for safety

const double GOLD_POINT = 0.01;
const string BTN_BUY = "EMAGuard_BUY", BTN_SELL = "EMAGuard_SELL", WARN = "EMAGuard_WARN", BOX = "EMAGuard_LOT";

CTrade   trade;
int      g_hM = INVALID_HANDLE, g_hS = INVALID_HANDLE;
double   g_token = 0.0, g_boxLot = 0.0;
double   SLDist = 0.0, TPMin = 0.0;
string   g_gvLock, g_gvBeat, g_gvBox, g_pre;   // g_pre: prefix of the step state (symbol + account)
string   g_stateFile, g_lastSnap;
bool     g_saveFailed = false;
datetime g_lastClean = 0, g_lastWarn = 0;
bool     g_wasOff = false, g_boxLocked = false;

//--- small helpers ----------------------------------------------------
bool IsDemo() { return AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO; }
bool TradingAllowedAccount() { return IsDemo() || AllowRealAccount; }
double Np(const double p) { return NormalizeDouble(p, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS)); }
double VolStep() { return SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP); }
double VolMin()  { return SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN); }
double Eps()     { return VolStep() * 0.5; }
double NormLot(const double lots) {
  const double step = VolStep();
  double v = (step > 0) ? MathFloor(lots / step + 1e-7) * step : lots;
  return NormalizeDouble(MathMax(VolMin(), MathMin(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX), v)), 8);
}
// step state, kept in terminal global variables so it survives a restart
double G(const string k) { return GlobalVariableCheck(g_pre + k) ? GlobalVariableGet(g_pre + k) : 0.0; }
void   S(const string k, const double v) { GlobalVariableSet(g_pre + k, v); }
// per-position flags: m = member of the current step, ok = passed the EMA check, try = failures, trim = last trim time
string PK(const string kind, const ulong id) { return StringFormat("EMAG_%s_%I64u", kind, id); }
bool   Has(const string kind, const ulong id) { return GlobalVariableCheck(PK(kind, id)); }

bool GroupActive() { return G("active") > 0.5; }
int StepNow() {
  const int s = (int)G("step");
  if (!UseLadder || s < 1 || s > LadderSteps || (s > 1 && G("base") <= 0.0)) return 1;
  return s;
}
// step limits are rounded to the NEAREST lot step (0.625 -> 0.63, 1.5625 -> 1.56, 3.906 -> 3.91)
double LimitFor(const int step) {
  if (step <= 1) return NormLot(MaxFirstLot);
  const double u = VolStep();
  const double raw = G("base") * MathPow(LadderMult, step - 1);
  return NormLot(u > 0 ? MathFloor(raw / u + 0.5 + 1e-7) * u : raw);
}

//--- state file: survives a restart of MT5 --------------------------------
bool IsStateName(const string n) {
  return StringFind(n, g_pre) == 0 || StringFind(n, "EMAG_") == 0 || n == g_gvBox;
}
string Snapshot() {
  string out = "";
  const int total = GlobalVariablesTotal();
  for (int i = 0; i < total; i++) {
    const string n = GlobalVariableName(i);
    if (IsStateName(n)) out += n + "=" + DoubleToString(GlobalVariableGet(n), 8) + "\n";
  }
  return out;
}
// written only when something changed; written to a temp file first, then moved over the real one
void SaveState() {
  if (g_stateFile == "" || g_pre == "") return;         // the EA did not finish starting
  const string snap = Snapshot();
  if (snap == g_lastSnap) return;
  const string tmp = g_stateFile + ".tmp";
  const int h = FileOpen(tmp, FILE_WRITE | FILE_TXT | FILE_ANSI);
  bool ok = (h != INVALID_HANDLE);
  if (ok) { FileWriteString(h, snap); FileClose(h); ok = FileMove(tmp, 0, g_stateFile, FILE_REWRITE); }
  if (ok) { g_lastSnap = snap; g_saveFailed = false; }
  else if (!g_saveFailed) { g_saveFailed = true; PrintFormat("EMAGuard: could not save the state file %s (error %d)", g_stateFile, GetLastError()); }
}
// the file is always at least as new as the terminal's own variables, so it replaces them
void LoadState() {
  if (!FileIsExist(g_stateFile)) return;
  const int h = FileOpen(g_stateFile, FILE_READ | FILE_TXT | FILE_ANSI);
  if (h == INVALID_HANDLE) return;
  string names[]; double vals[];
  int n = 0;
  while (!FileIsEnding(h)) {
    string ln = FileReadString(h);
    StringTrimLeft(ln); StringTrimRight(ln);
    const int eq = StringFind(ln, "=");
    if (eq <= 0) continue;
    const string name = StringSubstr(ln, 0, eq);
    if (!IsStateName(name)) continue;
    ArrayResize(names, n + 1); ArrayResize(vals, n + 1);
    names[n] = name; vals[n] = StringToDouble(StringSubstr(ln, eq + 1)); n++;
  }
  FileClose(h);
  if (n == 0) return;                                   // empty file: keep what the terminal has
  for (int i = GlobalVariablesTotal() - 1; i >= 0; i--) {
    const string gn = GlobalVariableName(i);
    if (IsStateName(gn)) GlobalVariableDel(gn);
  }
  for (int i = 0; i < n; i++) GlobalVariableSet(names[i], vals[i]);
  PrintFormat("EMAGuard: restored %d saved state values from %s", n, g_stateFile);
}

//--- one-chart lock ---------------------------------------------------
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

//--- chart objects ----------------------------------------------------
void Place(const string name, const ENUM_OBJECT type, const int y, const int h, const color fg, const color bg) {
  if (ObjectFind(0, name) < 0) ObjectCreate(0, name, type, 0, 0, 0);
  ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_LOWER);
  ObjectSetInteger(0, name, OBJPROP_XDISTANCE, 12);
  ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
  ObjectSetInteger(0, name, OBJPROP_XSIZE, 130);
  ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
  ObjectSetInteger(0, name, OBJPROP_COLOR, fg);
  ObjectSetInteger(0, name, OBJPROP_BGCOLOR, bg);
  ObjectSetInteger(0, name, OBJPROP_BORDER_COLOR, clrBlack);
  ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 11);
}

int OnInit() {
  if (!TradingAllowedAccount()) {
    Alert("EMAGuard: this is NOT a demo account — EMAGuard refuses to run (AllowRealAccount=false).");
    return INIT_FAILED;
  }
  const string s = _Symbol;
  if (StringFind(s, "XAU") < 0 && StringFind(s, "GOLD") < 0) {
    Alert("EMAGuard: attach to a gold chart (XAUUSD / GOLD), not ", s);
    return INIT_FAILED;
  }
  if (AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING) {
    Alert("EMAGuard: this needs a HEDGING account (each order must stay a separate position).");
    return INIT_FAILED;
  }
  SLDist = SLPoints * GOLD_POINT;
  TPMin = TPPoints * GOLD_POINT;
  if (!(EmaMid < EmaSlow) || SLPoints <= 0 || TPPoints <= 0 || MaxFirstLot <= 0.0 || LadderMult < 1.0 || LadderSteps < 1 || WinPercent <= 0.0) {
    Alert("EMAGuard: check the inputs (EmaMid < EmaSlow, SL/TP points, MaxFirstLot, ladder, WinPercent)");
    return INIT_FAILED;
  }
  g_gvLock = StringFormat("EMAGuard_lock_%s", s);
  g_gvBeat = StringFormat("EMAGuard_beat_%s", s);
  MathSrand((uint)(GetTickCount() ^ (uint)ChartID()));
  g_token = 1.0 + (double)(MathRand() * 32768 + MathRand());
  if (!HoldLock()) {
    Alert("EMAGuard: already running on another ", s, " chart — remove it there first. This copy will not run.");
    return INIT_FAILED;
  }
  g_hM = iMA(s, PERIOD_M1, EmaMid, 0, MODE_EMA, PRICE_CLOSE);
  g_hS = iMA(s, PERIOD_M1, EmaSlow, 0, MODE_EMA, PRICE_CLOSE);
  if (g_hM == INVALID_HANDLE || g_hS == INVALID_HANDLE) { Alert("EMAGuard: EMA init failed"); return INIT_FAILED; }
  trade.SetDeviationInPoints(30);
  trade.SetTypeFillingBySymbol(s);
  trade.SetExpertMagicNumber(ManagedMagic);
  g_pre = StringFormat("EMAG5_%s_%I64d_", s, AccountInfoInteger(ACCOUNT_LOGIN));
  g_gvBox = StringFormat("EMAGuard_box_%s_%I64d", s, AccountInfoInteger(ACCOUNT_LOGIN));
  g_stateFile = StringFormat("EMAGuard_state_%s_%I64d.txt", s, AccountInfoInteger(ACCOUNT_LOGIN));
  g_lastSnap = "";
  LoadState();
  if (!GlobalVariableCheck(g_pre + "step")) S("step", 1);
  g_boxLot = GlobalVariableCheck(g_gvBox) ? GlobalVariableGet(g_gvBox) : BoxLot;
  if (g_boxLot <= 0.0 || g_boxLot > MaxFirstLot) g_boxLot = MathMin(BoxLot, MaxFirstLot);
  g_boxLocked = false;
  if (ShowButtons) {
    Place(BOX, OBJ_EDIT, 124, 28, clrBlack, clrWhite);
    ObjectSetInteger(0, BOX, OBJPROP_ALIGN, ALIGN_CENTER);
    ObjectSetInteger(0, BOX, OBJPROP_READONLY, false);
    ObjectSetString(0, BOX, OBJPROP_TEXT, StringFormat("%.2f", g_boxLot));
    Place(BTN_BUY, OBJ_BUTTON, 90, 34, clrWhite, clrSeaGreen);
    Place(BTN_SELL, OBJ_BUTTON, 50, 34, clrWhite, clrFireBrick);
    ChartRedraw();
  }
  PrintFormat("EMAGuard 6.30 started on %s, account %I64d (%s): EMA filter %s, pendings %s, SL %d, TP %d, win >= %.0f points, step 1 up to %.2f, x%.1f, %d steps; now step %d%s",
              s, AccountInfoInteger(ACCOUNT_LOGIN), IsDemo() ? "DEMO" : "REAL", UseEmaFilter ? "ON" : "OFF", AllowPendings ? "kept" : "deleted", SLPoints, TPPoints, TPPoints * WinPercent / 100.0,
              MaxFirstLot, LadderMult, LadderSteps, StepNow(), GroupActive() ? " (trade open)" : "");
  EventSetMillisecondTimer(250);
  return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) {
  EventKillTimer();
  if (GlobalVariableCheck(g_gvLock) && GlobalVariableGet(g_gvLock) == g_token) {
    GlobalVariableDel(g_gvLock);
    GlobalVariableDel(g_gvBeat);
  }
  if (g_hM != INVALID_HANDLE) IndicatorRelease(g_hM);
  if (g_hS != INVALID_HANDLE) IndicatorRelease(g_hS);
  ObjectDelete(0, BTN_BUY);
  ObjectDelete(0, BTN_SELL);
  ObjectDelete(0, WARN);
  ObjectDelete(0, BOX);
  if (reason == REASON_REMOVE || reason == REASON_PARAMETERS) GlobalVariableDel(g_gvBox);
  SaveState();
  Comment("");
}

//--- market / rules ---------------------------------------------------
// current EMA26 (m), EMA50 (s) and bid price
bool Market(double &m, double &s, double &price) {
  double a[], b[];
  if (CopyBuffer(g_hM, 0, 0, 1, a) != 1 || CopyBuffer(g_hS, 0, 0, 1, b) != 1) return false;
  m = a[0]; s = b[0];
  price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
  return MathIsValidNumber(m) && MathIsValidNumber(s) && m > 0.0 && s > 0.0 && price > 0.0;
}

// the entry table: with-trend side always, counter-trend side only after price crossed EMA26
bool Allowed(const bool isBuy, const double m, const double s, const double price) {
  if (!UseEmaFilter) return true;
  if (m > s) return isBuy ? true : price < m;
  if (m < s) return isBuy ? price > m : true;
  return false;
}

// SL / TP of a first order at `entry`
bool Levels(const bool isBuy, const double entry, double &sl, double &tp) {
  const double stops = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
  if (SLDist < stops || TPMin < stops) return false;
  sl = Np(isBuy ? entry - SLDist : entry + SLDist);
  tp = Np(isBuy ? entry + TPMin : entry - TPMin);
  return true;
}

//--- actions ----------------------------------------------------------
void ClosePos(const ulong ticket, const string why) {
  if (trade.PositionClose(ticket)) PrintFormat("EMAGuard: CLOSED #%I64u — %s", ticket, why);
  else PrintFormat("EMAGuard: close #%I64u failed (%s) — %s", ticket, trade.ResultRetcodeDescription(), why);
}

// count a failure; close the position after MaxTries
void Failed(const ulong ticket, const ulong id, const string what) {
  const double n = (Has("try", id) ? GlobalVariableGet(PK("try", id)) : 0.0) + 1.0;
  GlobalVariableSet(PK("try", id), n);
  PrintFormat("EMAGuard: %s #%I64u failed (%s), try %.0f/%d", what, ticket, trade.ResultRetcodeDescription(), n, MaxTries);
  if (n >= MaxTries) ClosePos(ticket, what + " failed too often — closed for safety");
}

// cut a position down to `keep` lots (waits 3 s before sending again, so it cannot cut twice)
void Trim(const ulong ticket, const ulong id, const double vol, const double keep) {
  if (Has("trim", id) && (double)TimeLocal() - GlobalVariableGet(PK("trim", id)) < 3.0) return;
  const double excess = NormalizeDouble(MathRound((vol - keep) / VolStep()) * VolStep(), 8);
  if (excess < VolMin() - Eps()) return;
  GlobalVariableSet(PK("trim", id), (double)TimeLocal());
  if (trade.PositionClosePartial(ticket, excess) && (trade.ResultRetcode() == TRADE_RETCODE_DONE || trade.ResultRetcode() == TRADE_RETCODE_PLACED))
    PrintFormat("EMAGuard: CUT #%I64u from %.2f to %.2f lot (limit)", ticket, vol, keep);
  else Failed(ticket, id, "cut to the limit");
}

// put SL / TP on a position; true when they are there
bool SetStops(const ulong ticket, const ulong id, const double sl, const double tp) {
  if (!PositionSelectByTicket(ticket)) return false;
  const double half = SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 0.5;
  if (MathAbs(PositionGetDouble(POSITION_SL) - sl) > half || MathAbs(PositionGetDouble(POSITION_TP) - tp) > half) {
    if (!trade.PositionModify(ticket, sl, tp)) { Failed(ticket, id, "set SL/TP"); return false; }
  }
  GlobalVariableDel(PK("try", id));
  return true;
}

// add the missing SL / TP to an adopted first order when the price is still inside them (never closes it)
void Protect(const ulong ticket) {
  if (!PositionSelectByTicket(ticket)) return;
  const bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
  const double sl = PositionGetDouble(POSITION_SL), tp = PositionGetDouble(POSITION_TP);
  if (sl > 0.0 && tp > 0.0) return;
  double nsl, ntp;
  if (!Levels(isBuy, PositionGetDouble(POSITION_PRICE_OPEN), nsl, ntp)) return;
  const double px = SymbolInfoDouble(_Symbol, isBuy ? SYMBOL_BID : SYMBOL_ASK);
  if (sl > 0.0) nsl = sl;
  else if (isBuy ? px <= nsl : px >= nsl) { Alert(StringFormat("EMAGuard: #%I64u has NO SL and price is already past %.2f — protect or close it yourself", ticket, nsl)); nsl = 0.0; }
  if (tp > 0.0) ntp = tp;
  else if (isBuy ? px >= ntp : px <= ntp) ntp = 0.0;
  if (nsl == sl && ntp == tp) return;
  if (trade.PositionModify(ticket, nsl, ntp)) PrintFormat("EMAGuard: added protection to #%I64u  SL %.2f  TP %.2f", ticket, nsl, ntp);
  else PrintFormat("EMAGuard: could not add SL/TP to #%I64u (%s)", ticket, trade.ResultRetcodeDescription());
}

//--- step state -------------------------------------------------------
void StartGroup(const ulong id, const bool isBuy, const double sl, const double tp, const int step, const double vol) {
  if (step == 1) S("base", vol);
  S("leader", (double)id);
  S("dir", isBuy ? 1.0 : -1.0);
  S("gsl", sl);
  S("gtp", tp);
  S("gstep", step);
  S("glimit", step == 1 ? vol : LimitFor(step));
  S("active", 1);
  GlobalVariableDel(g_pre + "gone");
  GlobalVariableSet(PK("m", id), 1.0);
  PrintFormat("EMAGuard: STEP %d started — first order #%I64u %s %.2f lot, SL %.2f TP %.2f, step limit %.2f",
              step, id, isBuy ? "BUY" : "SELL", vol, sl, tp, G("glimit"));
}

// all orders of the step are closed: judge the first order and move the ladder
bool Finalize() {
  const ulong leader = (ulong)G("leader");
  double vin = 0.0, vout = 0.0, openPx = 0.0, lastOut = 0.0;
  if (HistorySelectByPosition((long)leader)) {
    for (int i = 0; i < HistoryDealsTotal(); i++) {
      const ulong d = HistoryDealGetTicket(i);
      if (d == 0) continue;
      const long entry = HistoryDealGetInteger(d, DEAL_ENTRY);
      const double v = HistoryDealGetDouble(d, DEAL_VOLUME);
      if (entry == DEAL_ENTRY_IN) { vin += v; openPx = HistoryDealGetDouble(d, DEAL_PRICE); }
      else { vout += v; lastOut = HistoryDealGetDouble(d, DEAL_PRICE); }
    }
  }
  bool win = false;
  double points = 0.0;
  if (vin <= 0.0 || vout < vin - Eps()) {                 // history not complete yet: wait up to 10 s
    if (!GlobalVariableCheck(g_pre + "gone")) S("gone", (double)TimeLocal());
    if ((double)TimeLocal() - G("gone") < 10.0) return false;
    PrintFormat("EMAGuard: no closing deal found for #%I64u — counted as NOT a win", leader);
  } else {
    points = (G("dir") > 0 ? lastOut - openPx : openPx - lastOut) / GOLD_POINT;
    win = points >= TPPoints * WinPercent / 100.0 - 0.5;
  }
  const int step = (int)G("gstep");
  const int next = (UseLadder && win && step < LadderSteps && G("base") <= MaxFirstLot + Eps()) ? step + 1 : 1;
  S("step", next);
  S("active", 0);
  GlobalVariableDel(g_pre + "gone");
  PrintFormat("EMAGuard: STEP %d ended — first order %.0f points: %s. Next: step %d, limit %.2f", step, points, win ? "WIN" : "not a win", next, LimitFor(next));
  return true;
}

//--- new positions ----------------------------------------------------
// first order of a step
void NewLeader(const ulong ticket) {
  if (!PositionSelectByTicket(ticket)) return;
  const ulong id = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
  const bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
  const double open = PositionGetDouble(POSITION_PRICE_OPEN), vol = PositionGetDouble(POSITION_VOLUME);
  const bool byButton = (PositionGetString(POSITION_COMMENT) == "EMAGuard");       // already checked before the order
  const long age = (long)TimeCurrent() - (long)PositionGetInteger(POSITION_TIME);
  const int step = StepNow();
  // accepted before but state lost, or opened while EMAGuard could not act: adopt, never cut or close it here
  if (Has("m", id) || (age > AdoptSeconds && !Has("try", id) && !Has("trim", id))) {
    Protect(ticket);
    if (!PositionSelectByTicket(ticket)) return;
    PrintFormat("EMAGuard: adopted #%I64u (open %I64d s, not checked)", ticket, age);
    StartGroup(id, isBuy, PositionGetDouble(POSITION_SL), PositionGetDouble(POSITION_TP), step, vol);
    return;
  }
  if (!Has("ok", id)) {
    if (!byButton) {
      double m = 0.0, s = 0.0, price = 0.0;
      if (UseEmaFilter && !Market(m, s, price)) return;                            // decide on the next tick
      if (!Allowed(isBuy, m, s, price)) {
        ClosePos(ticket, StringFormat("%s not allowed: EMA%d %.2f EMA%d %.2f price %.2f", isBuy ? "BUY" : "SELL", EmaMid, m, EmaSlow, s, price));
        return;
      }
    }
    GlobalVariableSet(PK("ok", id), 1.0);
  }
  const double limit = LimitFor(step);
  if (vol > limit + Eps()) { Trim(ticket, id, vol, limit); return; }
  double sl, tp;
  if (!Levels(isBuy, open, sl, tp)) { ClosePos(ticket, "SL/TP closer than the broker stop level"); return; }
  if (SetStops(ticket, id, sl, tp)) StartGroup(id, isBuy, sl, tp, step, vol);
}

// extra order while a step is running; false = stop processing more orders this round
bool NewFollower(const ulong ticket, const bool leaderOpen, double &openVol) {
  if (!PositionSelectByTicket(ticket)) return true;
  const ulong id = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
  const bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
  const double vol = PositionGetDouble(POSITION_VOLUME);
  if ((int)G("gstep") <= 1) { ClosePos(ticket, "step 1 allows one order only"); return true; }
  if (!leaderOpen) { ClosePos(ticket, "the first order is closed — no new orders until all are closed"); return true; }
  if (isBuy != (G("dir") > 0)) { ClosePos(ticket, "opposite direction to the first order"); return true; }
  if (G("gsl") <= 0.0) { ClosePos(ticket, "the first order has no SL"); return true; }
  const double left = G("glimit") - openVol;
  if (left < VolMin() - Eps()) { ClosePos(ticket, StringFormat("step limit %.2f is already full", G("glimit"))); return true; }
  if (vol > left + Eps()) { Trim(ticket, id, vol, NormLot(left)); return false; }
  if (!SetStops(ticket, id, G("gsl"), G("gtp"))) return false;
  GlobalVariableSet(PK("m", id), 1.0);
  openVol += vol;
  PrintFormat("EMAGuard: extra order #%I64u %.2f lot added — open %.2f of %.2f", ticket, vol, openVol, G("glimit"));
  return true;
}

// SL locked; only the first order's TP may move (not closer than TPPoints) and the others follow
void Enforce(const ulong ticket) {
  if (!LockSLTP || !PositionSelectByTicket(ticket)) return;
  const bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
  const double open = PositionGetDouble(POSITION_PRICE_OPEN);
  const double sl = PositionGetDouble(POSITION_SL), tp = PositionGetDouble(POSITION_TP);
  const double half = SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 0.5;
  double gsl = G("gsl"), gtp = G("gtp");
  if ((ulong)PositionGetInteger(POSITION_IDENTIFIER) == (ulong)G("leader")) {
    if (gsl == 0.0 && sl > 0.0) { gsl = sl; S("gsl", gsl); }   // adopted without SL: first SL becomes the lock
    if (MathAbs(tp - gtp) > half && tp > 0.0 && (isBuy ? tp - open : open - tp) >= TPMin - half) {
      PrintFormat("EMAGuard: TP moved %.2f -> %.2f (accepted)", gtp, tp);
      gtp = tp;
      S("gtp", gtp);
    }
  }
  if (MathAbs(sl - gsl) <= half && MathAbs(tp - gtp) <= half) return;
  // price already through a level that is missing on the position: close, do not leave it unprotected
  const double px = SymbolInfoDouble(_Symbol, isBuy ? SYMBOL_BID : SYMBOL_ASK);
  if (gsl > 0.0 && MathAbs(sl - gsl) > half && (isBuy ? px <= gsl : px >= gsl)) { ClosePos(ticket, "price is already past the locked SL"); return; }
  if (gtp > 0.0 && MathAbs(tp - gtp) > half && (isBuy ? px >= gtp : px <= gtp)) { ClosePos(ticket, "price is already past the TP"); return; }
  if (trade.PositionModify(ticket, gsl, gtp)) PrintFormat("EMAGuard: SL/TP set back on #%I64u — had SL %.2f TP %.2f, now SL %.2f TP %.2f", ticket, sl, tp, gsl, gtp);
  else PrintFormat("EMAGuard: restore #%I64u failed (%s)", ticket, trade.ResultRetcodeDescription());
}

// my managed positions on this symbol, oldest first
int MyPositions(ulong &tk[]) {
  long ms[];
  int n = 0;
  ArrayResize(tk, 0);
  for (int i = PositionsTotal() - 1; i >= 0; i--) {
    const ulong t = PositionGetTicket(i);
    if (t == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != ManagedMagic) continue;
    ArrayResize(tk, n + 1); ArrayResize(ms, n + 1);
    tk[n] = t; ms[n] = PositionGetInteger(POSITION_TIME_MSC); n++;
  }
  for (int a = 0; a < n - 1; a++)
    for (int b = 0; b < n - 1 - a; b++)
      if (ms[b] > ms[b + 1]) { const ulong tt = tk[b]; tk[b] = tk[b + 1]; tk[b + 1] = tt; const long mm = ms[b]; ms[b] = ms[b + 1]; ms[b + 1] = mm; }
  return n;
}

// open volume of the step's members, whether the first order is still open, how many positions are not members yet
void GroupInfo(const ulong &tk[], const int n, int &members, double &openVol, bool &leaderOpen, int &unknown) {
  members = 0; openVol = 0.0; leaderOpen = false; unknown = 0;
  for (int j = 0; j < n; j++) {
    if (!PositionSelectByTicket(tk[j])) continue;
    const ulong id = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
    if (!Has("m", id)) { unknown++; continue; }
    members++;
    openVol += PositionGetDouble(POSITION_VOLUME);
    if (id == (ulong)G("leader")) leaderOpen = true;
  }
}

void CleanOldKeys() {
  if (TimeLocal() - g_lastClean < 30) return;
  g_lastClean = TimeLocal();
  for (int i = GlobalVariablesTotal() - 1; i >= 0; i--) {
    const string name = GlobalVariableName(i);
    if (StringFind(name, "EMAG_") != 0) continue;                       // per-position flags only
    const int us = StringFind(name, "_", 5);
    if (us < 0) continue;
    const ulong id = (ulong)StringToInteger(StringSubstr(name, us + 1));
    bool open = false;
    for (int p = PositionsTotal() - 1; p >= 0 && !open; p--) {
      const ulong tk = PositionGetTicket(p);
      if (tk != 0 && (ulong)PositionGetInteger(POSITION_IDENTIFIER) == id) open = true;
    }
    if (!open) GlobalVariableDel(name);
  }
}

int CountMyPendings() {
  int c = 0;
  for (int i = OrdersTotal() - 1; i >= 0; i--) {
    const ulong ot = OrderGetTicket(i);
    if (ot == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != ManagedMagic) continue;
    const ENUM_ORDER_TYPE type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
    if (type != ORDER_TYPE_BUY && type != ORDER_TYPE_SELL) c++;
  }
  return c;
}

void DeleteMyPendings() {
  for (int i = OrdersTotal() - 1; i >= 0; i--) {
    const ulong ot = OrderGetTicket(i);
    if (ot == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != ManagedMagic) continue;
    const ENUM_ORDER_TYPE type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
    if (type == ORDER_TYPE_BUY || type == ORDER_TYPE_SELL) continue;     // a market order being filled
    if (trade.OrderDelete(ot)) PrintFormat("EMAGuard: DELETED pending order #%I64u — AllowPendings is false", ot);
    else PrintFormat("EMAGuard: delete pending #%I64u failed (%s)", ot, trade.ResultRetcodeDescription());
  }
}

//--- lot box and buttons ----------------------------------------------
// the lot typed in the box; false + reason when it is not a usable first lot
bool BoxValue(double &lot, string &why) {
  string t = ObjectFind(0, BOX) >= 0 ? ObjectGetString(0, BOX, OBJPROP_TEXT) : StringFormat("%.2f", g_boxLot);
  StringReplace(t, ",", ".");
  const double v = StringToDouble(t);
  if (v < VolMin() - 1e-9) { why = "lot box: '" + t + "' is not a valid lot"; return false; }
  if (v > MaxFirstLot + 1e-9) { why = StringFormat("lot box: %.2f is above MaxFirstLot %.2f", v, MaxFirstLot); return false; }
  lot = NormLot(v);
  return true;
}

void Refused(const string side, const string why) { Alert("EMAGuard: " + side + " button refused — " + why); }

// BUY / SELL button: rules checked BEFORE the order, SL/TP sent with it
void OpenByButton(const bool isBuy) {
  const string side = isBuy ? "BUY" : "SELL";
  if (!TradingAllowedAccount() || !HoldLock()) { Refused(side, "not demo / another chart runs EMAGuard"); return; }
  ulong tk[];
  const int n = MyPositions(tk);
  int members, unknown; double openVol; bool leaderOpen;
  GroupInfo(tk, n, members, openVol, leaderOpen, unknown);
  if (unknown > 0 || (GroupActive() && members == 0)) { Refused(side, "still handling the last order, click again in a moment"); return; }
  double lot = 0.0, sl = 0.0, tp = 0.0;
  if (GroupActive()) {
    if ((int)G("gstep") <= 1) { Refused(side, "step 1 allows one order only"); return; }
    if (!leaderOpen) { Refused(side, "the first order is closed — wait until all are closed"); return; }
    if (isBuy != (G("dir") > 0)) { Refused(side, "opposite direction to the first order"); return; }
    if (G("glimit") - openVol < VolMin() - Eps()) { Refused(side, "the step limit is already full"); return; }
    lot = NormLot(G("glimit") - openVol);
    sl = G("gsl"); tp = G("gtp");
  } else {
    double m = 0.0, s = 0.0, price = 0.0;
    if (UseEmaFilter && !Market(m, s, price)) { Refused(side, "EMA values not ready"); return; }
    if (!Allowed(isBuy, m, s, price)) { Refused(side, StringFormat("EMA%d %.2f EMA%d %.2f price %.2f", EmaMid, m, EmaSlow, s, price)); return; }
    const int step = StepNow();
    string why;
    if (step > 1) lot = LimitFor(step);
    else if (!BoxValue(lot, why)) { Refused(side, why); return; }
    if (!Levels(isBuy, SymbolInfoDouble(_Symbol, isBuy ? SYMBOL_ASK : SYMBOL_BID), sl, tp)) { Refused(side, "SL/TP closer than the broker stop level"); return; }
  }
  const bool ok = isBuy ? trade.Buy(lot, _Symbol, 0.0, sl, tp, "EMAGuard") : trade.Sell(lot, _Symbol, 0.0, sl, tp, "EMAGuard");
  if (!ok || (trade.ResultRetcode() != TRADE_RETCODE_DONE && trade.ResultRetcode() != TRADE_RETCODE_PLACED))
    PrintFormat("EMAGuard: %s button failed %d %s", side, trade.ResultRetcode(), trade.ResultRetcodeDescription());
  else
    PrintFormat("EMAGuard: %s button OPEN %.2f lot  SL %.2f  TP %.2f", side, lot, sl, tp);
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam) {
  if (id == CHARTEVENT_OBJECT_ENDEDIT && sparam == BOX && !g_boxLocked) {
    double v; string why;
    if (BoxValue(v, why)) { g_boxLot = v; GlobalVariableSet(g_gvBox, v); }
    else Alert("EMAGuard: " + why);
    ObjectSetString(0, BOX, OBJPROP_TEXT, StringFormat("%.2f", g_boxLot));
    ChartRedraw();
    return;
  }
  if (id != CHARTEVENT_OBJECT_CLICK) return;
  if (sparam == BTN_BUY || sparam == BTN_SELL) {
    ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
    OpenByButton(sparam == BTN_BUY);
    ChartRedraw();
  }
}

//--- Algo Trading off -------------------------------------------------
bool CanTrade() {
  return TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && MQLInfoInteger(MQL_TRADE_ALLOWED) &&
         AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) && AccountInfoInteger(ACCOUNT_TRADE_EXPERT);
}

// big red warning; alert when it starts, and every 60 s while a managed trade is open
void WarnOff() {
  if (ObjectFind(0, WARN) < 0) ObjectCreate(0, WARN, OBJ_LABEL, 0, 0, 0);
  ObjectSetInteger(0, WARN, OBJPROP_CORNER, CORNER_LEFT_UPPER);
  ObjectSetInteger(0, WARN, OBJPROP_XDISTANCE, 12);
  ObjectSetInteger(0, WARN, OBJPROP_YDISTANCE, 130);
  ObjectSetInteger(0, WARN, OBJPROP_COLOR, clrRed);
  ObjectSetInteger(0, WARN, OBJPROP_FONTSIZE, 18);
  ObjectSetString(0, WARN, OBJPROP_FONT, "Arial Bold");
  ObjectSetString(0, WARN, OBJPROP_TEXT, "ALGO TRADING IS OFF - NO PROTECTION");
  ulong tk[];
  const bool open = MyPositions(tk) > 0;
  if (!g_wasOff || (open && TimeLocal() - g_lastWarn >= 60)) {
    g_lastWarn = TimeLocal();
    Alert("EMAGuard: ALGO TRADING IS OFF — no SL/TP, no checks. ", open ? "You have an OPEN trade without protection from EMAGuard!" : "Turn it on before you trade.");
  }
  g_wasOff = true;
  ChartRedraw();
}

//--- panel ------------------------------------------------------------
void Panel() {
  ulong tk[];
  const int n = MyPositions(tk);
  int members, unknown; double openVol; bool leaderOpen;
  GroupInfo(tk, n, members, openVol, leaderOpen, unknown);
  const bool active = GroupActive();
  const int step = active ? (int)G("gstep") : StepNow();
  const double limit = active ? G("glimit") : LimitFor(step);
  const double left = !active ? limit : ((step > 1 && leaderOpen) ? MathMax(0.0, limit - openVol) : 0.0);
  const bool freeLot = !active && step <= 1;
  if (ShowButtons) {
    if (!freeLot) {                                         // the box shows what may still be opened, locked
      g_boxLocked = true;
      ObjectSetInteger(0, BOX, OBJPROP_READONLY, true);
      ObjectSetInteger(0, BOX, OBJPROP_BGCOLOR, clrSilver);
      ObjectSetString(0, BOX, OBJPROP_TEXT, StringFormat("%.2f", left));
    } else if (g_boxLocked) {                               // free again: give back your own value
      g_boxLocked = false;
      ObjectSetInteger(0, BOX, OBJPROP_READONLY, false);
      ObjectSetInteger(0, BOX, OBJPROP_BGCOLOR, clrWhite);
      ObjectSetString(0, BOX, OBJPROP_TEXT, StringFormat("%.2f", g_boxLot));
    }
    const double shown = freeLot ? g_boxLot : left;
    ObjectSetString(0, BTN_BUY, OBJPROP_TEXT, StringFormat("BUY %.2f", shown));
    ObjectSetString(0, BTN_SELL, OBJPROP_TEXT, StringFormat("SELL %.2f", shown));
  }
  double m = 0.0, s = 0.0, price = 0.0;
  string sides = "waiting";
  if (!UseEmaFilter) { Market(m, s, price); sides = "EMA filter OFF: BUY or SELL (one direction at a time)"; }
  else if (Market(m, s, price)) sides = StringFormat("BUY %s   SELL %s", Allowed(true, m, s, price) ? "allowed" : "NOT allowed", Allowed(false, m, s, price) ? "allowed" : "NOT allowed");
  string state;
  if (active) state = StringFormat("STEP %d of %d: %s open %.2f of %.2f", step, LadderSteps, G("dir") > 0 ? "BUY" : "SELL", openVol, limit);
  else state = StringFormat("next: STEP %d of %d, %s %.2f", step, LadderSteps, step <= 1 ? "one order up to" : "total up to", limit);
  Comment(StringFormat("EMAGuard 6.30  %s  %s\nM1 EMA%d %.2f  EMA%d %.2f  price %.2f\nfirst order: %s\n%s\nSL %d locked   TP min %d   win >= %.0f points%s",
                       _Symbol, IsDemo() ? "DEMO" : "REAL", EmaMid, m, EmaSlow, s, price, sides, state, SLPoints, TPPoints, TPPoints * WinPercent / 100.0,
                       AllowPendings ? StringFormat("\npending orders: %d (checked when they fill)", CountMyPendings()) : "\npending orders: deleted"));
}

//--- main -------------------------------------------------------------
void Work() {
  if (!TradingAllowedAccount()) { Comment("EMAGuard: NOT DEMO — stopped"); return; }
  if (!HoldLock()) { Comment("EMAGuard: another chart runs EMAGuard — this copy does nothing"); return; }
  if (!CanTrade()) { WarnOff(); return; }                 // nothing can be sent: warn, do not retry
  if (g_wasOff) { g_wasOff = false; ObjectDelete(0, WARN); Print("EMAGuard: trading is allowed again"); }
  if (!TerminalInfoInteger(TERMINAL_CONNECTED)) { Comment("EMAGuard: NOT CONNECTED"); return; }
  if (!AllowPendings) DeleteMyPendings();

  ulong tk[];
  const int n = MyPositions(tk);
  int members, unknown; double openVol; bool leaderOpen;
  GroupInfo(tk, n, members, openVol, leaderOpen, unknown);

  if (GroupActive() && members == 0 && !Finalize()) { SaveState(); Panel(); return; }   // waiting for the closing deal

  if (!GroupActive()) {
    if (n > 0) NewLeader(tk[0]);                          // one first order at a time; the rest next round
  } else {
    for (int j = 0; j < n; j++) {                         // members first (oldest = first order)
      if (!PositionSelectByTicket(tk[j])) continue;
      if (Has("m", (ulong)PositionGetInteger(POSITION_IDENTIFIER))) Enforce(tk[j]);
    }
    for (int j = 0; j < n; j++) {                         // then new extra orders
      if (!PositionSelectByTicket(tk[j])) continue;
      if (Has("m", (ulong)PositionGetInteger(POSITION_IDENTIFIER))) continue;
      if (!NewFollower(tk[j], leaderOpen, openVol)) break;
    }
  }
  CleanOldKeys();
  SaveState();
  Panel();
}

void OnTick() { Work(); }
void OnTimer() { Work(); }
void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &req, const MqlTradeResult &res) { Work(); }

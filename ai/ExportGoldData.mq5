//+------------------------------------------------------------------+
//| ExportGoldData.mq5 - read-only: writes OHLC history to CSV        |
//| Output: MQL5/Files/ai_<symbol>_<TF>.csv  (no trading at all)      |
//+------------------------------------------------------------------+
#property script_show_inputs
#property version "1.00"

input string ExportSymbol = "";        // empty = chart symbol
input int    YearsBack    = 3;         // how many years to request

void ExportTF(const string sym, const ENUM_TIMEFRAMES tf, const string name)
{
   datetime to   = TimeCurrent();
   datetime from = to - (datetime)(YearsBack * 365 * 86400);
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = -1;
   for (int i = 0; i < 20 && n <= 0; i++)   // history may still be loading
   {
      n = CopyRates(sym, tf, from, to, r);
      if (n <= 0) Sleep(500);
   }
   if (n <= 0) { PrintFormat("Export %s %s: no data (err %d)", sym, name, GetLastError()); return; }

   string fn = StringFormat("ai_%s_%s.csv", sym, name);
   int h = FileOpen(fn, FILE_WRITE | FILE_CSV | FILE_ANSI, ',');
   if (h == INVALID_HANDLE) { PrintFormat("Export: cannot open %s (err %d)", fn, GetLastError()); return; }
   int dg = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   FileWrite(h, "time", "open", "high", "low", "close", "tick_volume", "spread");
   for (int i = 0; i < n; i++)
      FileWrite(h, (long)r[i].time,
                DoubleToString(r[i].open, dg), DoubleToString(r[i].high, dg),
                DoubleToString(r[i].low, dg),  DoubleToString(r[i].close, dg),
                (long)r[i].tick_volume, r[i].spread);
   FileClose(h);
   PrintFormat("Export %s %s: %d bars  %s -> %s  file %s", sym, name, n,
               TimeToString(r[0].time), TimeToString(r[n - 1].time), fn);
}

void OnStart()
{
   string sym = (ExportSymbol == "") ? _Symbol : ExportSymbol;
   SymbolSelect(sym, true);
   PrintFormat("Export start %s  point=%g digits=%d  maxbars=%d", sym,
               SymbolInfoDouble(sym, SYMBOL_POINT), (int)SymbolInfoInteger(sym, SYMBOL_DIGITS),
               TerminalInfoInteger(TERMINAL_MAXBARS));
   ExportTF(sym, PERIOD_M1,  "M1");
   ExportTF(sym, PERIOD_M5,  "M5");
   ExportTF(sym, PERIOD_M15, "M15");
   Print("Export done");
}

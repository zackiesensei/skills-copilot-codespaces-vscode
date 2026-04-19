//+------------------------------------------------------------------+
//| MARKET STEWARDS V4 - XAUUSD M5 AI-Style Adaptive Engine          |
//+------------------------------------------------------------------+
#property strict
#include <Trade/Trade.mqh>
CTrade trade;

input double RiskPercent = 1.0;

// --- base config
const int    MAGIC_NUMBER              = 520021;
const int    ATR_Period                = 14;
const double ATR_SL_Multiplier         = 1.8;
const double StrongBodyATRMultiplier   = 0.6;
const int    SwingLookback             = 8;
const int    MaxSpreadPoints           = 300;
const int    MinTradeGapMinutesBase    = 5;
const int    SignalExpiryBars          = 2;
const double SignalMaxDistanceATR      = 1.0;
const double BreakEvenTriggerPercent   = 0.55;
const int    BreakEvenLockPoints       = 20;
const int    PartialProfitLockPoints   = 10;
const double PartialCloseRatio         = 0.50;

// --- protection
const double DailyLossLimitPercent     = 3.0;
const double DailyProfitTargetPercent  = 4.0;
const double MaxDrawdownPercent        = 10.0;
const int    MaxConsecutiveLosses      = 3;
const int    NewsBlockMinutesBefore    = 30;
const int    NewsBlockMinutesAfter     = 30;

// --- TF
const ENUM_TIMEFRAMES STRATEGY_TF = PERIOD_M5;
const ENUM_TIMEFRAMES BIAS_TF     = PERIOD_M15;

// --- enums
#define MARKET_TREND 1
#define MARKET_RANGE 2
#define VOL_HIGH     1
#define VOL_NORMAL   2
#define VOL_LOW      3

// --- indicators
int hEMA21_M5 = INVALID_HANDLE;
int hEMA50_M5 = INVALID_HANDLE;
int hEMA200_M5 = INVALID_HANDLE;
int hEMA50_M15 = INVALID_HANDLE;
int hEMA200_M15 = INVALID_HANDLE;
int hATR_M5 = INVALID_HANDLE;

// --- state
datetime lastProcessedBarTime = 0;
datetime lastTradeBarTime = 0;
datetime lastTradeTime = 0;

bool   signalLocked = false;
int    signalDirection = 0;
int    signalBarIndex = 0;
double signalEntryPrice = 0.0;
int    signalEntryType = 0; // 1 primary,2 secondary

// performance/risk state
int g_winStreak = 0;
int g_lossStreak = 0;
int g_consecLosses = 0;
int g_tradesToday = 0;
int g_pauseUntilBar = 0;

bool g_riskStopped = false;
string g_riskStopReason = "NONE";
datetime g_dayStartTime = 0;
double g_dayStartBalance = 0.0;
double g_peakEquity = 0.0;

// trade management state
double g_initialRiskDistance = 0.0;
bool   g_partialTaken = false;
string g_lastSignalType = "NONE";
string g_lastExitType = "NONE";

// adaptive params recalculated each bar
double g_adaptivePullbackATR = 0.35;
double g_adaptiveTP1RR = 1.0;
double g_adaptiveTrailMult = 1.0;
double g_adaptiveRiskPercent = 1.0;
int    g_adaptiveMaxTrades = 8;
int    g_adaptiveTradeGapMinutes = MinTradeGapMinutesBase;
int    g_marketMode = MARKET_RANGE;
int    g_volatilityState = VOL_NORMAL;
string g_tradeMode = "DEFENSIVE";

// dashboard ids
#define MS_PANEL "MS_PANEL"
#define MS_PANEL_SHADOW "MS_PANEL_SHADOW"
#define MS_TITLE "MS_TITLE"
#define MS_TITLE_GLOW "MS_TITLE_GLOW"
#define MS_MARKET_LABEL "MS_MARKET_LABEL"
#define MS_MARKET_VALUE "MS_MARKET_VALUE"
#define MS_VOL_LABEL "MS_VOL_LABEL"
#define MS_VOL_VALUE "MS_VOL_VALUE"
#define MS_MODE_LABEL "MS_MODE_LABEL"
#define MS_MODE_VALUE "MS_MODE_VALUE"
#define MS_SIGNAL_LABEL "MS_SIGNAL_LABEL"
#define MS_SIGNAL_VALUE "MS_SIGNAL_VALUE"
#define MS_TRADE_LABEL "MS_TRADE_LABEL"
#define MS_TRADE_VALUE "MS_TRADE_VALUE"
#define MS_PNL_LABEL "MS_PNL_LABEL"
#define MS_PNL_VALUE "MS_PNL_VALUE"
#define MS_RISK_LABEL "MS_RISK_LABEL"
#define MS_RISK_VALUE "MS_RISK_VALUE"
#define MS_NEWS_LABEL "MS_NEWS_LABEL"
#define MS_NEWS_VALUE "MS_NEWS_VALUE"
#define MS_PULLBACK_LABEL "MS_PULLBACK_LABEL"
#define MS_PULLBACK_VALUE "MS_PULLBACK_VALUE"
#define MS_TP_LABEL "MS_TP_LABEL"
#define MS_TP_VALUE "MS_TP_VALUE"
#define MS_TRAIL_LABEL "MS_TRAIL_LABEL"
#define MS_TRAIL_VALUE "MS_TRAIL_VALUE"

int OnInit()
{
   hEMA21_M5 = iMA(_Symbol, STRATEGY_TF, 21, 0, MODE_EMA, PRICE_CLOSE);
   hEMA50_M5 = iMA(_Symbol, STRATEGY_TF, 50, 0, MODE_EMA, PRICE_CLOSE);
   hEMA200_M5 = iMA(_Symbol, STRATEGY_TF, 200, 0, MODE_EMA, PRICE_CLOSE);
   hEMA50_M15 = iMA(_Symbol, BIAS_TF, 50, 0, MODE_EMA, PRICE_CLOSE);
   hEMA200_M15 = iMA(_Symbol, BIAS_TF, 200, 0, MODE_EMA, PRICE_CLOSE);
   hATR_M5 = iATR(_Symbol, STRATEGY_TF, ATR_Period);
   if(!AreHandlesValid()) return INIT_FAILED;

   trade.SetExpertMagicNumber(MAGIC_NUMBER);
   trade.SetDeviationInPoints(20);

   ResetDailyState();
   UpdateAdaptiveParameters();
   CreateDashboard();
   UpdateDashboard();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   ReleaseHandle(hEMA21_M5); ReleaseHandle(hEMA50_M5); ReleaseHandle(hEMA200_M5);
   ReleaseHandle(hEMA50_M15); ReleaseHandle(hEMA200_M15); ReleaseHandle(hATR_M5);
   DeleteDashboard();
}

void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request, const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(trans.deal == 0) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != MAGIC_NUMBER) return;

   if(HistoryDealGetInteger(trans.deal, DEAL_ENTRY) == DEAL_ENTRY_OUT)
   {
      double p = HistoryDealGetDouble(trans.deal, DEAL_PROFIT) + HistoryDealGetDouble(trans.deal, DEAL_SWAP) + HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
      g_tradesToday++;
      if(p < 0.0)
      {
         g_lossStreak++; g_winStreak = 0; g_consecLosses++;
         if(g_lossStreak >= 3)
            g_pauseUntilBar = iBars(_Symbol, STRATEGY_TF) + 5;
      }
      else
      {
         g_winStreak++; g_lossStreak = 0; g_consecLosses = 0;
      }
   }
}

void OnTick()
{
   RefreshDailyState();
   CheckEquityProtection();

   ManageTrade();
   UpdateDashboard();

   if(!IsNewBar()) return;

   UpdateAdaptiveParameters(); // once per new bar

   if(PositionSelect(_Symbol)) return;
   if(g_riskStopped) return;
   if(IsNewsTime()) return;
   if(g_tradesToday >= g_adaptiveMaxTrades) return;
   if(g_consecLosses >= MaxConsecutiveLosses) return;
   if(iBars(_Symbol, STRATEGY_TF) < g_pauseUntilBar) return;

   if(lastTradeTime > 0 && (TimeCurrent() - lastTradeTime) < (g_adaptiveTradeGapMinutes * 60)) return;

   datetime closedBarTime = iTime(_Symbol, STRATEGY_TF, 1);
   if(closedBarTime <= 0 || closedBarTime == lastTradeBarTime) return;
   if(!IsSpreadAcceptable()) return;

   SignalLockManager(closedBarTime);
}

//================ ADAPTIVE ENGINE =====================
int GetVolatilityState()
{
   double atrNow = 0.0, atrAvg = 0.0;
   if(!GetBufferValue(hATR_M5, 0, 1, atrNow)) return VOL_NORMAL;
   if(!GetATRMean(10, atrAvg)) return VOL_NORMAL;
   if(atrAvg <= 0.0) return VOL_NORMAL;

   if(atrNow > atrAvg * 1.2) return VOL_HIGH;
   if(atrNow < atrAvg * 0.8) return VOL_LOW;
   return VOL_NORMAL;
}

string GetPerformanceState()
{
   if(g_winStreak >= 2) return "WINNING";
   if(g_lossStreak >= 2) return "LOSING";
   return "NEUTRAL";
}

double AdjustRisk()
{
   double risk = RiskPercent;

   if(g_lossStreak == 1) risk *= 0.8;
   else if(g_lossStreak == 2) risk *= 0.6;
   else if(g_lossStreak >= 3) risk *= 0.5;
   else if(g_winStreak >= 2) risk *= 1.2;
   else if(g_winStreak >= 3) risk *= 1.3;

   double maxRisk = RiskPercent * 1.5;
   if(risk > maxRisk) risk = maxRisk;
   if(risk < 0.1) risk = 0.1;
   return risk;
}

void UpdateAdaptiveParameters()
{
   g_marketMode = GetMarketMode();
   g_volatilityState = GetVolatilityState();

   // Volatility adaptation
   if(g_volatilityState == VOL_HIGH)
   {
      g_adaptivePullbackATR = 0.27;
      g_adaptiveTP1RR = 0.8;
      g_adaptiveTrailMult = 0.8;
      g_adaptiveMaxTrades = 6;
   }
   else if(g_volatilityState == VOL_LOW)
   {
      g_adaptivePullbackATR = 0.50;
      g_adaptiveTP1RR = 1.3;
      g_adaptiveTrailMult = 1.3;
      g_adaptiveMaxTrades = 10;
   }
   else
   {
      g_adaptivePullbackATR = 0.35;
      g_adaptiveTP1RR = 1.0;
      g_adaptiveTrailMult = 1.0;
      g_adaptiveMaxTrades = 8;
   }

   // Market mode adaptation
   if(g_marketMode == MARKET_TREND)
   {
      g_tradeMode = "AGGRESSIVE";
      if(g_adaptivePullbackATR < 0.40) g_adaptivePullbackATR += 0.03;
   }
   else
   {
      g_tradeMode = "DEFENSIVE";
      g_adaptivePullbackATR *= 0.85; // tighter in range
   }

   g_adaptiveRiskPercent = AdjustRisk();

   // frequency tweak by performance
   if(g_winStreak >= 2) g_adaptiveTradeGapMinutes = 2;
   else g_adaptiveTradeGapMinutes = MinTradeGapMinutesBase;

   SelfTuneParameters();

   // hard safety clamps
   g_adaptivePullbackATR = MathMax(0.25, MathMin(0.60, g_adaptivePullbackATR));
   g_adaptiveTP1RR = MathMax(0.70, MathMin(1.50, g_adaptiveTP1RR));
   g_adaptiveTrailMult = MathMax(0.50, MathMin(1.50, g_adaptiveTrailMult));
   g_adaptiveRiskPercent = MathMax(0.10, MathMin(RiskPercent * 1.50, g_adaptiveRiskPercent));
}

void SelfTuneParameters()
{
   if(g_lossStreak >= 2)
   {
      g_adaptivePullbackATR += 0.05;
      g_adaptiveTP1RR -= 0.10;
   }

   if(g_winStreak >= 2)
   {
      g_adaptivePullbackATR -= 0.02;
      g_adaptiveTP1RR += 0.10;
   }
}

//================ SIGNAL/ENTRY =====================
void SignalLockManager(const datetime closedBarTime)
{
   if(signalLocked)
   {
      int age = iBars(_Symbol, STRATEGY_TF) - signalBarIndex;
      if(age > SignalExpiryBars) { ResetSignalLock(); return; }

      double atr = 0.0;
      if(!GetBufferValue(hATR_M5, 0, 1, atr) || atr <= 0.0) { ResetSignalLock(); return; }
      double c1 = iClose(_Symbol, STRATEGY_TF, 1);
      if(MathAbs(c1 - signalEntryPrice) > (atr * SignalMaxDistanceATR)) { ResetSignalLock(); return; }

      bool valid = false;
      if(signalDirection == 1) valid = (signalEntryType == 1) ? IsPrimaryBuy() : IsSecondaryBuy();
      if(signalDirection == -1) valid = (signalEntryType == 1) ? IsPrimarySell() : IsSecondarySell();
      if(!valid) { ResetSignalLock(); return; }

      if(signalEntryType == 2 && g_marketMode == MARKET_RANGE) { ResetSignalLock(); return; }

      bool isBuy = (signalDirection == 1);
      string sigType = (signalEntryType == 1 ? "PRIMARY" : "SECONDARY");
      if(ExecuteTrade(isBuy, sigType))
      {
         lastTradeBarTime = closedBarTime;
         lastTradeTime = TimeCurrent();
         g_lastSignalType = sigType;
         ResetSignalLock();
      }
      return;
   }

   if(IsPrimaryBuy())  { LockSignal(1,1); return; }
   if(IsPrimarySell()) { LockSignal(-1,1); return; }

   if(g_marketMode == MARKET_TREND)
   {
      if(IsSecondaryBuy())  { LockSignal(1,2); return; }
      if(IsSecondarySell()) { LockSignal(-1,2); return; }
   }
}

int GetMarketMode()
{
   double ema50m5=0.0, ema50m5Prev=0.0, ema200m15=0.0, atrNow=0.0, atrAvg=0.0;
   if(!GetBufferValue(hEMA50_M5,0,1,ema50m5)) return MARKET_RANGE;
   if(!GetBufferValue(hEMA50_M5,0,4,ema50m5Prev)) return MARKET_RANGE;
   if(!GetBufferValue(hEMA200_M15,0,1,ema200m15)) return MARKET_RANGE;
   if(!GetBufferValue(hATR_M5,0,1,atrNow)) return MARKET_RANGE;
   if(!GetATRMean(10,atrAvg)) return MARKET_RANGE;
   if(atrNow<=0.0 || atrAvg<=0.0) return MARKET_RANGE;

   double distance = MathAbs(ema50m5 - ema200m15);
   double slope = MathAbs(ema50m5 - ema50m5Prev);
   bool atrExpanding = atrNow > atrAvg * 1.1;
   bool atrCompressed = atrNow < atrAvg * 0.9;

   if(distance > atrNow*0.8 || slope > atrNow*0.25 || atrExpanding) return MARKET_TREND;
   if(distance < atrNow*0.35 && atrCompressed) return MARKET_RANGE;
   return MARKET_TREND;
}

bool IsPrimaryBuy()
{
   double ema21=0.0, ema50=0.0, atr=0.0;
   if(!GetCoreValues(ema21,ema50,atr)) return false;

   bool trend = (ema21 > ema50);
   bool pullback = IsNearEma21(ema21, atr, g_adaptivePullbackATR);
   bool sweep = DetectLiquiditySweepBuy();
   bool confirm = (g_marketMode == MARKET_RANGE) ? DetectStrongRejectionBuy() : (IsBullishCandle(1) || DetectRejectionBuy());

   return (trend && pullback && sweep && confirm);
}

bool IsPrimarySell()
{
   double ema21=0.0, ema50=0.0, atr=0.0;
   if(!GetCoreValues(ema21,ema50,atr)) return false;

   bool trend = (ema21 < ema50);
   bool pullback = IsNearEma21(ema21, atr, g_adaptivePullbackATR);
   bool sweep = DetectLiquiditySweepSell();
   bool confirm = (g_marketMode == MARKET_RANGE) ? DetectStrongRejectionSell() : (IsBearishCandle(1) || DetectRejectionSell());

   return (trend && pullback && sweep && confirm);
}

bool IsSecondaryBuy()
{
   double ema21=0.0, ema50=0.0, atr=0.0;
   if(!GetCoreValues(ema21,ema50,atr)) return false;
   double c1=iClose(_Symbol,STRATEGY_TF,1);
   return (ema21>ema50 && IsNearEma21(ema21,atr,g_adaptivePullbackATR) && IsStrongBullishCandle(1,atr) && MathAbs(c1-ema21)<atr*0.8);
}

bool IsSecondarySell()
{
   double ema21=0.0, ema50=0.0, atr=0.0;
   if(!GetCoreValues(ema21,ema50,atr)) return false;
   double c1=iClose(_Symbol,STRATEGY_TF,1);
   return (ema21<ema50 && IsNearEma21(ema21,atr,g_adaptivePullbackATR) && IsStrongBearishCandle(1,atr) && MathAbs(c1-ema21)<atr*0.8);
}

//================ EXECUTION =====================
bool ExecuteTrade(const bool isBuy, const string signalType)
{
   double entry = isBuy ? SymbolInfoDouble(_Symbol,SYMBOL_ASK) : SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double atr=0.0; if(!GetBufferValue(hATR_M5,0,1,atr) || atr<=0.0) return false;

   double atrDist = atr * ATR_SL_Multiplier;
   double swing = isBuy ? GetSwingLow(SwingLookback) : GetSwingHigh(SwingLookback);
   if(swing<=0.0) return false;

   double swingDist = isBuy ? (entry-swing) : (swing-entry);
   if(swingDist<=0.0) swingDist = atrDist;

   double slDist = MathMax(atrDist, swingDist);
   if(!IsAlignedWithM15Bias(isBuy)) slDist*=1.10;

   double sl = isBuy ? (entry-slDist) : (entry+slDist);
   double tp = 0.0;
   if(!ValidateStops(isBuy,entry,sl,tp)) return false;

   double lot = CalculateLotSize(slDist);
   if(lot<=0.0) return false;

   bool ok = isBuy ? trade.Buy(lot,_Symbol,entry,sl,tp) : trade.Sell(lot,_Symbol,entry,sl,tp);
   if(!ok) return false;

   g_initialRiskDistance = slDist;
   g_partialTaken = false;
   g_lastSignalType = signalType;
   g_lastExitType = "TRAILING";
   return true;
}

void ManageTrade()
{
   if(!PositionSelect(_Symbol))
   {
      g_initialRiskDistance=0.0; g_partialTaken=false; return;
   }

   ManageAdaptiveTP();

   long posType = PositionGetInteger(POSITION_TYPE);
   double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
   double sl = PositionGetDouble(POSITION_SL);
   double tp = PositionGetDouble(POSITION_TP);
   double current = (posType==POSITION_TYPE_BUY) ? SymbolInfoDouble(_Symbol,SYMBOL_BID) : SymbolInfoDouble(_Symbol,SYMBOL_ASK);

   if(g_initialRiskDistance>0.0)
   {
      double profitDist = (posType==POSITION_TYPE_BUY)?(current-openPrice):(openPrice-current);
      if(profitDist >= g_initialRiskDistance*BreakEvenTriggerPercent)
      {
         double beSL = (posType==POSITION_TYPE_BUY)?(openPrice + BreakEvenLockPoints*_Point):(openPrice - BreakEvenLockPoints*_Point);
         beSL = NormalizeDouble(beSL,_Digits);
         if(ShouldMoveSL(posType,sl,beSL)) trade.PositionModify(_Symbol,beSL,tp);
      }
   }

   double atr=0.0; if(!GetBufferValue(hATR_M5,0,1,atr) || atr<=0.0) return;
   double mult = g_partialTaken ? (g_adaptiveTrailMult*0.70) : g_adaptiveTrailMult;
   double trailSL = (posType==POSITION_TYPE_BUY)?(current-atr*mult):(current+atr*mult);
   trailSL = NormalizeDouble(trailSL,_Digits);
   if(ShouldMoveSL(posType,sl,trailSL)) if(trade.PositionModify(_Symbol,trailSL,tp)) g_lastExitType="TRAILING";

   ManageSmartExit();
}

void ManageAdaptiveTP()
{
   if(!PositionSelect(_Symbol) || g_partialTaken || g_initialRiskDistance<=0.0) return;

   long posType=PositionGetInteger(POSITION_TYPE);
   double openPrice=PositionGetDouble(POSITION_PRICE_OPEN);
   double volume=PositionGetDouble(POSITION_VOLUME);
   if(volume<=0.0) return;

   double target = (posType==POSITION_TYPE_BUY)?(openPrice+g_initialRiskDistance*g_adaptiveTP1RR):(openPrice-g_initialRiskDistance*g_adaptiveTP1RR);
   double current=(posType==POSITION_TYPE_BUY)?SymbolInfoDouble(_Symbol,SYMBOL_BID):SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   bool hit=(posType==POSITION_TYPE_BUY)?(current>=target):(current<=target);
   if(!hit) return;

   double minVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN), step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   double closeVol=NormalizeVolume(volume*PartialCloseRatio,minVol,step);
   if(closeVol<minVol || closeVol>=volume) return;

   if(trade.PositionClosePartial(_Symbol,closeVol))
   {
      g_partialTaken=true;
      double sl=PositionGetDouble(POSITION_SL), tp=PositionGetDouble(POSITION_TP);
      double lockSL=(posType==POSITION_TYPE_BUY)?(openPrice+PartialProfitLockPoints*_Point):(openPrice-PartialProfitLockPoints*_Point);
      lockSL=NormalizeDouble(lockSL,_Digits);
      if(ShouldMoveSL(posType,sl,lockSL)) trade.PositionModify(_Symbol,lockSL,tp);
   }
}

int SmartExitScore()
{
   if(!PositionSelect(_Symbol)) return 0;
   long posType=PositionGetInteger(POSITION_TYPE);

   double ema21=0.0, ema50=0.0, atr=0.0;
   if(!GetCoreValues(ema21,ema50,atr)) return 0;

   int score=0;
   bool opposite=(posType==POSITION_TYPE_BUY)?IsPrimarySell():IsPrimaryBuy();
   if(opposite) score+=2;

   double c1=iClose(_Symbol,STRATEGY_TF,1);
   bool emaCross=(posType==POSITION_TYPE_BUY)?(c1<ema21):(c1>ema21);
   if(emaCross) score+=1;

   double body=MathAbs(iClose(_Symbol,STRATEGY_TF,1)-iOpen(_Symbol,STRATEGY_TF,1));
   if(body < atr*0.2) score+=1;

   return score;
}

void ManageSmartExit()
{
   if(!PositionSelect(_Symbol)) return;

   long posType = PositionGetInteger(POSITION_TYPE);
   double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
   double current = (posType==POSITION_TYPE_BUY)?SymbolInfoDouble(_Symbol,SYMBOL_BID):SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double profitDist = (posType==POSITION_TYPE_BUY)?(current-openPrice):(openPrice-current);

   bool profitGate = g_partialTaken || (g_initialRiskDistance>0.0 && profitDist >= g_initialRiskDistance*0.5);
   if(!profitGate) return;

   int score = SmartExitScore();

   // strong trend protection via EMA50 slope
   double emaNow=0.0, emaPrev=0.0;
   bool strongTrend=false;
   if(GetBufferValue(hEMA50_M5,0,1,emaNow) && GetBufferValue(hEMA50_M5,0,4,emaPrev))
   {
      double slope=MathAbs(emaNow-emaPrev);
      double atr=0.0; if(GetBufferValue(hATR_M5,0,1,atr) && atr>0.0)
         strongTrend = slope > atr*0.3;
   }

   if(score>=2 && !strongTrend)
   {
      if(trade.PositionClose(_Symbol)) g_lastExitType="SMART EXIT";
   }
}

//================ RISK / PROTECTION =====================
double CalculateLotSize(const double slDistance)
{
   if(slDistance<=0.0 || g_adaptiveRiskPercent<=0.0) return 0.0;

   double balance=AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney=balance*(g_adaptiveRiskPercent/100.0);

   double tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   double tickSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   if(tickValue<=0.0 || tickSize<=0.0) return 0.0;

   double valuePerPointPerLot=tickValue/tickSize;
   double riskPerLot=slDistance*valuePerPointPerLot;
   if(riskPerLot<=0.0) return 0.0;

   double rawLot=riskMoney/riskPerLot;
   double minVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN), maxVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX), step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   double lot=NormalizeVolume(rawLot,minVol,step);
   if(lot<minVol) lot=minVol; if(lot>maxVol) lot=maxVol;
   return lot;
}

bool IsNewsTime()
{
   datetime now=TimeTradeServer();
   datetime from=now-NewsBlockMinutesBefore*60;
   datetime to=now+NewsBlockMinutesAfter*60;

   MqlCalendarValue values[];
   int count=CalendarValueHistory(values,from,to,NULL,"USD");
   if(count<=0) return false;

   for(int i=0;i<count;i++)
   {
      MqlCalendarEvent ev;
      if(!CalendarEventById(values[i].event_id,ev)) continue;
      if(ev.importance==CALENDAR_IMPORTANCE_HIGH) return true;
   }
   return false;
}

void ResetDailyState()
{
   MqlDateTime dt; TimeToStruct(TimeTradeServer(),dt);
   dt.hour=0; dt.min=0; dt.sec=0;
   g_dayStartTime=StructToTime(dt);

   g_dayStartBalance=AccountInfoDouble(ACCOUNT_BALANCE);
   g_peakEquity=AccountInfoDouble(ACCOUNT_EQUITY);
   g_tradesToday=0; g_consecLosses=0; g_winStreak=0; g_lossStreak=0;
   g_riskStopped=false; g_riskStopReason="NONE"; g_pauseUntilBar=0;
}

void RefreshDailyState()
{
   MqlDateTime dt; TimeToStruct(TimeTradeServer(),dt);
   dt.hour=0; dt.min=0; dt.sec=0;
   datetime todayStart=StructToTime(dt);
   if(todayStart!=g_dayStartTime) ResetDailyState();

   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq>g_peakEquity) g_peakEquity=eq;
}

void CheckEquityProtection()
{
   double bal=AccountInfoDouble(ACCOUNT_BALANCE);
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);

   double dailyPct=(g_dayStartBalance>0.0)?((bal-g_dayStartBalance)/g_dayStartBalance*100.0):0.0;
   double ddPct=(g_peakEquity>0.0)?((g_peakEquity-eq)/g_peakEquity*100.0):0.0;

   if(dailyPct<=-DailyLossLimitPercent){g_riskStopped=true; g_riskStopReason="DAILY LOSS LIMIT";}
   else if(dailyPct>=DailyProfitTargetPercent){g_riskStopped=true; g_riskStopReason="DAILY PROFIT LOCK";}
   else if(ddPct>=MaxDrawdownPercent){g_riskStopped=true; g_riskStopReason="MAX DRAWDOWN";}
   else if(g_tradesToday>=g_adaptiveMaxTrades){g_riskStopped=true; g_riskStopReason="MAX TRADES";}
   else if(g_consecLosses>=MaxConsecutiveLosses){g_riskStopped=true; g_riskStopReason="CONSEC LOSSES";}
}

//================ DASHBOARD =====================
void CreateDashboard()
{
   CreatePanel(MS_PANEL_SHADOW,7,17,404,344,clrBlack,clrNONE,60);
   CreatePanel(MS_PANEL,10,20,398,338,(color)0x1A1A1A,(color)0x4A4A4A,120);
   ObjectSetInteger(0,MS_PANEL,OBJPROP_BORDER_TYPE,BORDER_RAISED);
   CreateLabel(MS_TITLE_GLOW,"MARKET STEWARDS",21,33,18,(color)0x006600,true);
   CreateLabel(MS_TITLE,"MARKET STEWARDS",20,32,18,clrLime,true);

   // TOP (Market info)
   CreateLabel(MS_MARKET_LABEL,"Market:",20,70,10,clrGray,false);
   CreateLabel(MS_MARKET_VALUE,"-",130,70,10,clrWhite,false);
   CreateLabel(MS_VOL_LABEL,"Volatility:",20,105,10,clrGray,false);
   CreateLabel(MS_VOL_VALUE,"-",130,105,10,clrWhite,false);
   CreateLabel(MS_MODE_LABEL,"Trade Mode:",20,140,10,clrGray,false);
   CreateLabel(MS_MODE_VALUE,"-",130,140,10,clrWhite,false);

   // MIDDLE (Trade info)
   CreateLabel(MS_SIGNAL_LABEL,"Signal:",20,180,10,clrGray,false);
   CreateLabel(MS_SIGNAL_VALUE,"NONE",130,180,10,clrWhite,false);
   CreateLabel(MS_TRADE_LABEL,"Trade:",20,215,10,clrGray,false);
   CreateLabel(MS_TRADE_VALUE,"NO TRADE",130,215,14,clrWhite,true);
   CreateLabel(MS_PNL_LABEL,"Floating PnL:",20,250,10,clrGray,false);
   CreateLabel(MS_PNL_VALUE,"0.00",130,250,14,clrWhite,true);

   // BOTTOM (Control)
   CreateLabel(MS_RISK_LABEL,"Risk:",20,290,10,clrGray,false);
   CreateLabel(MS_RISK_VALUE,"NORMAL",130,290,10,clrWhite,false);
   CreateLabel(MS_NEWS_LABEL,"News:",20,320,10,clrGray,false);
   CreateLabel(MS_NEWS_VALUE,"ACTIVE",130,320,10,clrWhite,false);

   // Adaptive values
   CreateLabel(MS_PULLBACK_LABEL,"Pullback ATR:",20,360,10,clrGray,false);
   CreateLabel(MS_PULLBACK_VALUE,"-",130,360,10,clrWhite,false);
   CreateLabel(MS_TP_LABEL,"TP1 RR:",20,390,10,clrGray,false);
   CreateLabel(MS_TP_VALUE,"-",130,390,10,clrWhite,false);
   CreateLabel(MS_TRAIL_LABEL,"Trail Mult:",20,420,10,clrGray,false);
   CreateLabel(MS_TRAIL_VALUE,"-",130,420,10,clrWhite,false);
}

void DeleteDashboard()
{
   string n[]={MS_PANEL_SHADOW,MS_PANEL,MS_TITLE_GLOW,MS_TITLE,
               MS_MARKET_LABEL,MS_MARKET_VALUE,MS_VOL_LABEL,MS_VOL_VALUE,MS_MODE_LABEL,MS_MODE_VALUE,
               MS_SIGNAL_LABEL,MS_SIGNAL_VALUE,MS_TRADE_LABEL,MS_TRADE_VALUE,MS_PNL_LABEL,MS_PNL_VALUE,
               MS_RISK_LABEL,MS_RISK_VALUE,MS_NEWS_LABEL,MS_NEWS_VALUE,
               MS_PULLBACK_LABEL,MS_PULLBACK_VALUE,MS_TP_LABEL,MS_TP_VALUE,MS_TRAIL_LABEL,MS_TRAIL_VALUE};
   for(int i=0;i<ArraySize(n);i++) ObjectDelete(0,n[i]);
}

void UpdateDashboard()
{
   string tradeStatus="NO TRADE"; color tradeClr=clrWhite; double floating=0.0;
   if(PositionSelect(_Symbol))
   {
      long t=PositionGetInteger(POSITION_TYPE);
      floating=PositionGetDouble(POSITION_PROFIT);
      tradeStatus=(t==POSITION_TYPE_BUY)?"BUY ACTIVE":"SELL ACTIVE";
      tradeClr=(t==POSITION_TYPE_BUY)?clrLime:clrTomato;
   }

   string sigType=signalLocked?(signalEntryType==1?"PRIMARY":"SECONDARY"):g_lastSignalType;
   string volStr=(g_volatilityState==VOL_HIGH?"HIGH":(g_volatilityState==VOL_LOW?"LOW":"NORMAL"));
   string modeStr=(g_marketMode==MARKET_TREND?"TREND":"RANGE");
   string signalStr=(signalLocked?"LOCKED ("+sigType+")":"NONE");

   SetLabelText(MS_MARKET_VALUE,modeStr, g_marketMode==MARKET_TREND?clrLime:clrGold);
   SetLabelText(MS_VOL_VALUE,volStr, g_volatilityState==VOL_HIGH?clrTomato:(g_volatilityState==VOL_LOW?clrGold:clrWhite));
   SetLabelText(MS_MODE_VALUE,g_tradeMode, g_tradeMode=="AGGRESSIVE"?clrLime:clrGold);
   SetLabelText(MS_SIGNAL_VALUE,signalStr,signalLocked?clrLime:clrWhite);
   SetLabelText(MS_TRADE_VALUE,tradeStatus,tradeClr);
   SetLabelText(MS_PNL_VALUE,DoubleToString(floating,2),floating>=0?clrLime:clrTomato);
   SetLabelText(MS_RISK_VALUE,(g_riskStopped?"STOPPED":"NORMAL"),g_riskStopped?clrTomato:clrLime);
   SetLabelText(MS_NEWS_VALUE,(IsNewsTime()?"BLOCKED":"ACTIVE"),IsNewsTime()?clrTomato:clrLime);
   SetLabelText(MS_PULLBACK_VALUE,DoubleToString(g_adaptivePullbackATR,2),clrWhite);
   SetLabelText(MS_TP_VALUE,DoubleToString(g_adaptiveTP1RR,2),clrWhite);
   SetLabelText(MS_TRAIL_VALUE,DoubleToString(g_adaptiveTrailMult,2),clrWhite);
}

//================ HELPERS =====================
void CreatePanel(const string n,const int x,const int y,const int w,const int h,const color bg,const color border,const int alpha)
{
   if(ObjectFind(0,n)>=0) return;
   ObjectCreate(0,n,OBJ_RECTANGLE_LABEL,0,0,0);
   ObjectSetInteger(0,n,OBJPROP_CORNER,CORNER_LEFT_UPPER);
   ObjectSetInteger(0,n,OBJPROP_XDISTANCE,x); ObjectSetInteger(0,n,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,n,OBJPROP_XSIZE,w); ObjectSetInteger(0,n,OBJPROP_YSIZE,h);
   ObjectSetInteger(0,n,OBJPROP_BGCOLOR,ColorToARGB(bg,(uchar)alpha));
   ObjectSetInteger(0,n,OBJPROP_COLOR,border); ObjectSetInteger(0,n,OBJPROP_BORDER_TYPE,BORDER_FLAT);
   ObjectSetInteger(0,n,OBJPROP_SELECTABLE,false); ObjectSetInteger(0,n,OBJPROP_HIDDEN,true);
}
void CreateLabel(const string n,const string t,const int x,const int y,const int s,const color c,const bool b)
{
   if(ObjectFind(0,n)<0) ObjectCreate(0,n,OBJ_LABEL,0,0,0);
   ObjectSetInteger(0,n,OBJPROP_CORNER,CORNER_LEFT_UPPER);
   ObjectSetInteger(0,n,OBJPROP_XDISTANCE,x); ObjectSetInteger(0,n,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,n,OBJPROP_FONTSIZE,s); ObjectSetInteger(0,n,OBJPROP_COLOR,c);
   ObjectSetString(0,n,OBJPROP_FONT,b?"Arial Bold":"Arial"); ObjectSetString(0,n,OBJPROP_TEXT,t);
   ObjectSetInteger(0,n,OBJPROP_SELECTABLE,false); ObjectSetInteger(0,n,OBJPROP_HIDDEN,true);
}
void SetLabelText(const string n,const string t,const color c){ObjectSetString(0,n,OBJPROP_TEXT,t); ObjectSetInteger(0,n,OBJPROP_COLOR,c);} 

bool GetCoreValues(double &e21,double &e50,double &atr){if(!GetBufferValue(hEMA21_M5,0,1,e21))return false; if(!GetBufferValue(hEMA50_M5,0,1,e50))return false; if(!GetBufferValue(hATR_M5,0,1,atr))return false; return atr>0.0;}

bool GetATRMean(const int bars,double &mean)
{
   mean=0.0; if(bars<=0) return false;
   for(int i=1;i<=bars;i++){double a=0.0; if(!GetBufferValue(hATR_M5,0,i,a)) return false; mean+=a;}
   mean/=bars; return mean>0.0;
}

bool IsNearEma21(const double ema21,const double atr,const double factor){return MathAbs(iClose(_Symbol,STRATEGY_TF,1)-ema21)<=atr*factor;}

bool DetectLiquiditySweepBuy(){double p=iLow(_Symbol,STRATEGY_TF,2),c=iLow(_Symbol,STRATEGY_TF,1),cl=iClose(_Symbol,STRATEGY_TF,1); return (c<p && cl>p);} 
bool DetectLiquiditySweepSell(){double p=iHigh(_Symbol,STRATEGY_TF,2),c=iHigh(_Symbol,STRATEGY_TF,1),cl=iClose(_Symbol,STRATEGY_TF,1); return (c>p && cl<p);} 

bool DetectRejectionBuy(){double o=iOpen(_Symbol,STRATEGY_TF,1),c=iClose(_Symbol,STRATEGY_TF,1),l=iLow(_Symbol,STRATEGY_TF,1); double b=MathAbs(c-o); if(b<=0.0) return false; return (c>o && (MathMin(o,c)-l)>b);} 
bool DetectRejectionSell(){double o=iOpen(_Symbol,STRATEGY_TF,1),c=iClose(_Symbol,STRATEGY_TF,1),h=iHigh(_Symbol,STRATEGY_TF,1); double b=MathAbs(c-o); if(b<=0.0) return false; return (o>c && (h-MathMax(o,c))>b);} 
bool DetectStrongRejectionBuy(){double o=iOpen(_Symbol,STRATEGY_TF,1),c=iClose(_Symbol,STRATEGY_TF,1),l=iLow(_Symbol,STRATEGY_TF,1); double b=MathAbs(c-o); if(b<=0.0)return false; return (c>o && (MathMin(o,c)-l)>(b*1.5));}
bool DetectStrongRejectionSell(){double o=iOpen(_Symbol,STRATEGY_TF,1),c=iClose(_Symbol,STRATEGY_TF,1),h=iHigh(_Symbol,STRATEGY_TF,1); double b=MathAbs(c-o); if(b<=0.0)return false; return (o>c && (h-MathMax(o,c))>(b*1.5));}

double GetStrongBodyMultiplier()
{
   if(g_volatilityState == VOL_HIGH) return 0.5;
   if(g_volatilityState == VOL_LOW)  return 0.7;
   return StrongBodyATRMultiplier;
}

bool IsBullishCandle(const int s){return iClose(_Symbol,STRATEGY_TF,s)>iOpen(_Symbol,STRATEGY_TF,s);} 
bool IsBearishCandle(const int s){return iClose(_Symbol,STRATEGY_TF,s)<iOpen(_Symbol,STRATEGY_TF,s);} 
bool IsStrongBullishCandle(const int s,const double atr){double o=iOpen(_Symbol,STRATEGY_TF,s),c=iClose(_Symbol,STRATEGY_TF,s); return (c>o && (c-o)>=atr*GetStrongBodyMultiplier());} 
bool IsStrongBearishCandle(const int s,const double atr){double o=iOpen(_Symbol,STRATEGY_TF,s),c=iClose(_Symbol,STRATEGY_TF,s); return (o>c && (o-c)>=atr*GetStrongBodyMultiplier());} 

bool IsAlignedWithM15Bias(const bool isBuy){double e50=0.0,e200=0.0; if(!GetBufferValue(hEMA50_M15,0,1,e50)) return true; if(!GetBufferValue(hEMA200_M15,0,1,e200)) return true; return isBuy?(e50>=e200):(e50<=e200);} 
bool IsSpreadAcceptable(){double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK),bid=SymbolInfoDouble(_Symbol,SYMBOL_BID); return ((ask-bid)/_Point)<=MaxSpreadPoints;} 

bool IsNewBar(){datetime t=iTime(_Symbol,STRATEGY_TF,0); if(t<=0) return false; if(lastProcessedBarTime==0){lastProcessedBarTime=t; return false;} if(t!=lastProcessedBarTime){lastProcessedBarTime=t; return true;} return false;}

bool GetBufferValue(const int h,const int b,const int s,double &out){if(h==INVALID_HANDLE)return false; double v[]; if(CopyBuffer(h,b,s,1,v)<=0)return false; out=v[0]; return true;}

bool ValidateStops(const bool isBuy,const double entry,double &sl,double &tp)
{
   int stopLevel=(int)SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minDist=stopLevel*_Point;
   if(isBuy){if((entry-sl)<minDist) sl=entry-minDist; if(tp>0.0 && (tp-entry)<minDist) tp=entry+minDist; if(!(sl<entry)) return false;}
   else {if((sl-entry)<minDist) sl=entry+minDist; if(tp>0.0 && (entry-tp)<minDist) tp=entry-minDist; if(!(sl>entry)) return false;}
   sl=NormalizeDouble(sl,_Digits); tp=(tp>0.0)?NormalizeDouble(tp,_Digits):0.0; return true;
}

bool ShouldMoveSL(const long posType,const double cur,const double nw){if(posType==POSITION_TYPE_BUY)return (cur==0.0||nw>cur); if(posType==POSITION_TYPE_SELL)return (cur==0.0||nw<cur); return false;}

double NormalizeVolume(double v,const double minVol,const double step){if(step<=0.0)return v; double n=minVol+MathFloor((v-minVol)/step+0.5)*step; if(n<minVol)n=minVol; double maxVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX); if(n>maxVol)n=maxVol; return n;}

double GetSwingLow(const int lb){double s=DBL_MAX; for(int i=2;i<2+lb;i++){double l=iLow(_Symbol,STRATEGY_TF,i); if(l<s)s=l;} return s;}
double GetSwingHigh(const int lb){double s=-DBL_MAX; for(int i=2;i<2+lb;i++){double h=iHigh(_Symbol,STRATEGY_TF,i); if(h>s)s=h;} return s;}

void LockSignal(const int d,const int t){signalLocked=true; signalDirection=d; signalEntryType=t; signalBarIndex=iBars(_Symbol,STRATEGY_TF); signalEntryPrice=iClose(_Symbol,STRATEGY_TF,1);} 
void ResetSignalLock(){signalLocked=false; signalDirection=0; signalEntryType=0; signalBarIndex=0; signalEntryPrice=0.0;} 

bool AreHandlesValid(){return (hEMA21_M5!=INVALID_HANDLE&&hEMA50_M5!=INVALID_HANDLE&&hEMA200_M5!=INVALID_HANDLE&&hEMA50_M15!=INVALID_HANDLE&&hEMA200_M15!=INVALID_HANDLE&&hATR_M5!=INVALID_HANDLE);} 
void ReleaseHandle(int &h){if(h!=INVALID_HANDLE){IndicatorRelease(h);h=INVALID_HANDLE;}}
//+------------------------------------------------------------------+

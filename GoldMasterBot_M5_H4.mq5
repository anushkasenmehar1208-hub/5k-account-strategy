//+------------------------------------------------------------------+
//| GoldMasterBot_M5_H4.mq5                                          |
//| C# cTrader GoldMasterBot => MQL5, STRATEGY-PRESERVING PORT        |
//| Reference SHA256 (C#):                                           |
//| 837765dbe63501759940fd7e492543ed633da88b415d20cda75d00bad84ed391 |
//| CAUTION: UNCOMPILED / UNVALIDATED; DEMO & STRATEGY TESTER ONLY.   |
//| Preserves the original H4's lack of broker-side SL/TP, and       |
//| preserves the fact that M5 drawdown guards do NOT halt H4.        |
//+------------------------------------------------------------------+
#property copyright "Source strategy: GoldMasterBot cTrader; MQL5 conversion for owner"
#property version   "1.00"
#property strict
#property description "Strategy-preserving GoldMasterBot M5 + H4 port. DEMO ONLY until validated."

#include <Trade/Trade.mqh>

input group "M5 parameters (same defaults as cTrader)"
input double RiskPercent          = 0.1;   // M5 Risk Per Trade (%)
input bool   EnableBuy            = true;  // M5 Enable Buy
input bool   EnableSell           = true;  // M5 Enable Sell
input int    FastPeriod           = 9;     // M5 Fast EMA
input int    SlowPeriod           = 21;    // M5 Slow EMA
input int    TrendPeriod1         = 50;    // M5 Trend EMA 1
input int    TrendPeriod2         = 200;   // M5 Trend EMA 2
input int    AdxPeriod            = 14;    // M5 ADX Period
input double MinAdx               = 25.0;  // M5 Minimum ADX
input int    AtrPeriod            = 14;    // M5 ATR Period (EMA smoothing)
input double MinAtrPrice          = 1.0;   // M5 Minimum ATR (price)
input double AtrMultiplier        = 1.5;   // M5 ATR SL multiplier
input double RewardRisk          = 2.0;   // M5 Reward/Risk
input double MaxSpreadPrice       = 0.60;  // M5 Max Spread (price)
input bool   EnableSellRsiFilter  = true;  // M5 SELL RSI Filter
input int    SellRsiPeriod        = 14;    // M5 SELL RSI Period
input double SellMaxRsi           = 45.0;  // M5 SELL Maximum RSI
input double DailyLossLimit       = 1.0;   // M5 Daily Loss Limit (%)
input double MaxDrawdown          = 5.0;   // M5 Max Drawdown (%)

input group "H4 parameters (same defaults as cTrader)"
input int    H4FastPeriod         = 9;     // H4 Fast EMA
input int    H4SlowPeriod         = 21;    // H4 Slow EMA
input double H4Lots              = 0.01;  // H4 Volume (Lots)

input group "Platform clock translation (NOT new entry filters)"
input int TesterBrokerUTCOffsetHours = 0; // Strategy Tester only: broker server offset from UTC
input bool AllowRealMoney = false; // Deployment gate ONLY: blocks real-money accounts by default

const double MaxTradeLoss   = 89.0;        // cTrader original constant
const double MaxTradeProfit = 1000.0;      // cTrader original constant
const string M5Label       = "GoldTraderV11";
const string H4Label       = "EMA_CROSS";
const ulong  M5Magic       = 56050011;
const ulong  H4Magic       = 56040011;
const int    ATRWarmupBars = 2000;        // Calculation precision, not a strategy period

CTrade trade;
int hFastM5=INVALID_HANDLE, hSlowM5=INVALID_HANDLE;
int hTrend1=INVALID_HANDLE, hTrend2=INVALID_HANDLE;
int hAdx=INVALID_HANDLE, hRsi=INVALID_HANDLE;
int hFastH4=INVALID_HANDLE, hSlowH4=INVALID_HANDLE;

datetime lastM5Open=0, lastH4Open=0;
datetime currentDay=0;
double initialEquity=0.0, dayStartEquity=0.0;
bool stoppedByDrawdown=false, dailyLimitReached=false;
int sellSignals=0, sellRejectedByRsi=0, sellOrdersAttempted=0;

// The C# source uses UTC Server.Time; MT5 broker server time may not be UTC.
// During MT5 Strategy Tester, TimeGMT() follows simulated server time, so
// TesterBrokerUTCOffsetHours must be set to the historical broker offset.
datetime UTCNow()
{
   if(MQLInfoInteger(MQL_TESTER)!=0)
      return (datetime)(TimeCurrent() - TesterBrokerUTCOffsetHours*3600);
   return TimeGMT();
}

datetime UTCMidnight(const datetime now)
{
   MqlDateTime part;
   TimeToStruct(now,part);
   part.hour=0; part.min=0; part.sec=0;
   return StructToTime(part);
}

int SundayOfMonth(const int year,const int month,const int n)
{
   // n>0 means nth Sunday (1st, 2nd...); n=-1 means last Sunday.
   MqlDateTime t={};
   t.year=year; t.mon=month; t.day=1;
   datetime first=StructToTime(t);
   MqlDateTime f; TimeToStruct(first,f);
   int firstSunday=1+(7-f.day_of_week)%7;
   if(n>0) return firstSunday+7*(n-1);

   if(month==12) { t.year=year+1; t.mon=1; }
   else { t.year=year; t.mon=month+1; }
   datetime endOfMonth=StructToTime(t)-86400;
   MqlDateTime e; TimeToStruct(endOfMonth,e);
   return e.day-e.day_of_week;
}

datetime GMTDateAtHour(const int year,const int month,const int day,const int hour)
{
   MqlDateTime t={};
   t.year=year; t.mon=month; t.day=day; t.hour=hour;
   return StructToTime(t);
}

bool LondonDST(const datetime utc)
{
   MqlDateTime t; TimeToStruct(utc,t);
   // BST: last Sunday March 01:00 UTC through last Sunday October 01:00 UTC.
   datetime start=GMTDateAtHour(t.year,3,SundayOfMonth(t.year,3,-1),1);
   datetime finish=GMTDateAtHour(t.year,10,SundayOfMonth(t.year,10,-1),1);
   return (utc>=start && utc<finish);
}

bool NewYorkDST(const datetime utc)
{
   MqlDateTime t; TimeToStruct(utc,t);
   // US Eastern DST: 2 a.m. EST = 07:00 UTC, 2 a.m. EDT = 06:00 UTC.
   datetime start=GMTDateAtHour(t.year,3,SundayOfMonth(t.year,3,2),7);
   datetime finish=GMTDateAtHour(t.year,11,SundayOfMonth(t.year,11,1),6);
   return (utc>=start && utc<finish);
}

bool InWeekdaySession(const datetime localTime)
{
   MqlDateTime d; TimeToStruct(localTime,d);
   return d.day_of_week!=0 && d.day_of_week!=6 && d.hour>=8 && d.hour<17;
}

bool IsTradingSession()
{
   const datetime utc=UTCNow();
   const datetime london=utc+(LondonDST(utc)?3600:0);
   const datetime newYork=utc+(NewYorkDST(utc)?-4*3600:-5*3600);
   return InWeekdaySession(london)||InWeekdaySession(newYork);
}

bool ReadValue(const int handle,const int shift,double &result)
{
   double v[];
   if(CopyBuffer(handle,0,shift,1,v)!=1) return false;
   result=v[0];
   return MathIsValidNumber(result) && result!=EMPTY_VALUE;
}

bool IsOurPosition(const ulong ticket,const ulong magic)
{
   if(!PositionSelectByTicket(ticket)) return false;
   return PositionGetString(POSITION_SYMBOL)==_Symbol &&
          (ulong)PositionGetInteger(POSITION_MAGIC)==magic;
}

int PositionCount(const ulong magic,const int direction=-1)
{
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !IsOurPosition(ticket,magic)) continue;
      if(direction>=0 && (int)PositionGetInteger(POSITION_TYPE)!=direction) continue;
      n++;
   }
   return n;
}

void ClosePositions(const ulong magic,const int direction=-1)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !IsOurPosition(ticket,magic)) continue;
      if(direction>=0 && (int)PositionGetInteger(POSITION_TYPE)!=direction) continue;
      if(!trade.PositionClose(ticket) || trade.ResultRetcode()!=TRADE_RETCODE_DONE)
         PrintFormat("Close FAILED: ticket=%I64u retcode=%u %s",ticket,
                     trade.ResultRetcode(),trade.ResultRetcodeDescription());
   }
}

// NetProfit in cTrader includes paid commissions and swap.
// MT5 floating POSITION_PROFIT omits deal commissions, so retrieve them from
// all deals of this position. The eventual exit commission isn't predictable.
double PositionNetProfit(const ulong ticket)
{
   if(!PositionSelectByTicket(ticket)) return 0.0;
   double result=PositionGetDouble(POSITION_PROFIT)+PositionGetDouble(POSITION_SWAP);
   const ulong id=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
   if(!HistorySelectByPosition(id))
   {
      PrintFormat("WARNING: cannot read commission history for position %I64u",ticket);
      return result;
   }
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) continue;
      result+=HistoryDealGetDouble(deal,DEAL_COMMISSION);
      result+=HistoryDealGetDouble(deal,DEAL_FEE);
   }
   return result;
}

void CheckTradeProfitLoss(const ulong ticket,const string strategy)
{
   if(!PositionSelectByTicket(ticket)) return;
   const double netProfit=PositionNetProfit(ticket);
   if(netProfit<=-MaxTradeLoss)
   {
      PrintFormat("%s STOP LOSS triggered | Position ID: %I64u | Net P/L: %.2f",
                  strategy,ticket,netProfit);
      if(!trade.PositionClose(ticket) || trade.ResultRetcode()!=TRADE_RETCODE_DONE)
         PrintFormat("%s SL close FAILED | Position ID: %I64u | %s",
                     strategy,ticket,trade.ResultRetcodeDescription());
   }
   else if(netProfit>=MaxTradeProfit)
   {
      PrintFormat("%s TAKE PROFIT triggered | Position ID: %I64u | Net P/L: %.2f",
                  strategy,ticket,netProfit);
      if(!trade.PositionClose(ticket) || trade.ResultRetcode()!=TRADE_RETCODE_DONE)
         PrintFormat("%s TP close FAILED | Position ID: %I64u | %s",
                     strategy,ticket,trade.ResultRetcodeDescription());
   }
}

void CheckRiskLimits()
{
   const datetime today=UTCMidnight(UTCNow());
   if(today!=currentDay)
   {
      currentDay=today;
      dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
      dailyLimitReached=false;
   }
   if(stoppedByDrawdown || initialEquity<=0.0) return;

   const double drawdownPercent=(initialEquity-AccountInfoDouble(ACCOUNT_EQUITY))
                                /initialEquity*100.0;
   if(drawdownPercent>=MaxDrawdown)
   {
      stoppedByDrawdown=true;
      Print("M5 maximum drawdown reached.");
      ClosePositions(M5Magic); // Original stops M5 ONLY. H4 continues.
      return;
   }
   if(dayStartEquity<=0.0) return;
   const double dailyLossPercent=(dayStartEquity-AccountInfoDouble(ACCOUNT_EQUITY))
                                 /dayStartEquity*100.0;
   if(dailyLossPercent>=DailyLossLimit && !dailyLimitReached)
   {
      dailyLimitReached=true;
      Print("M5 daily loss limit reached.");
      ClosePositions(M5Magic); // Original stops M5 ONLY. H4 continues.
   }
}

// cTrader ATR is ExponentialMovingAverage(TrueRange), not iATR (which uses
// Wilder smoothing). Calculate the EMA of TR on closed M5 bars. Historical
// lookback of 2000 bars is to converge the EMA, not a strategy parameter.
bool ClosedM5ExponentialATR(double &atrOut)
{
   MqlRates rates[];
   const int count=CopyRates(_Symbol,PERIOD_M5,1,ATRWarmupBars,rates);
   if(count<AtrPeriod+10) return false;
   const double alpha=2.0/(AtrPeriod+1.0);
   double smoothed=0.0;
   for(int i=1;i<count;i++)
   {
      const double tr=MathMax(rates[i].high-rates[i].low,
                        MathMax(MathAbs(rates[i].high-rates[i-1].close),
                                MathAbs(rates[i].low-rates[i-1].close)));
      if(i==1) smoothed=tr;
      else smoothed=alpha*tr+(1.0-alpha)*smoothed;
   }
   atrOut=smoothed;
   return MathIsValidNumber(atrOut);
}

// VolumeForFixedRisk equivalent using MT5's account-currency OrderCalcProfit.
// The original uses RoundingMode.Down; we round DOWN to SYMBOL_VOLUME_STEP.
bool M5RiskVolume(const ENUM_ORDER_TYPE direction,const double entry,
                  const double stop,const double riskAmount,double &volume)
{
   const double minVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   const double maxVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   const double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(minVol<=0.0 || maxVol<minVol || step<=0.0 || riskAmount<=0.0)
      return false;

   double minProfit=0.0;
   if(!OrderCalcProfit(direction,_Symbol,minVol,entry,stop,minProfit) || minProfit>=0.0)
   {
      Print("M5 trade skipped: cannot estimate loss using OrderCalcProfit.");
      return false;
   }
   const double rawVol=riskAmount*minVol/(-minProfit);
   if(!MathIsValidNumber(rawVol) || rawVol<minVol || rawVol>maxVol)
   {
      PrintFormat("M5 trade skipped: invalid volume %.8f",rawVol);
      return false;
   }
   volume=NormalizeDouble(minVol+MathFloor((rawVol-minVol)/step+1e-9)*step,8);
   if(volume<minVol || volume>maxVol) return false;

   double estimatedPnL=0.0;
   if(!OrderCalcProfit(direction,_Symbol,volume,entry,stop,estimatedPnL)) return false;
   if(-estimatedPnL>riskAmount*1.01)
   {
      Print("M5 trade skipped: risk exceeds limit.");
      return false;
   }
   return true;
}

// Align absolute SL/TP prices to allowed broker tick size (execution adapter).
double NormalizeTradePrice(const double price)
{
   const double step=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   const double tick=(step>0.0?step:_Point);
   return NormalizeDouble(MathRound(price/tick)*tick,(int)SymbolInfoInteger(_Symbol,SYMBOL_DIGITS));
}

void OpenM5Trade(const ENUM_ORDER_TYPE direction,const double stopLossPrice,
                 const double takeProfitPrice)
{
   const double riskAmount=AccountInfoDouble(ACCOUNT_EQUITY)*RiskPercent/100.0;
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol,tick)) return;
   const double entry=(direction==ORDER_TYPE_BUY?tick.ask:tick.bid);
   const double sl=NormalizeTradePrice(entry+(direction==ORDER_TYPE_BUY?-1.0:1.0)*stopLossPrice);
   const double tp=NormalizeTradePrice(entry+(direction==ORDER_TYPE_BUY?1.0:-1.0)*takeProfitPrice);

   double volume=0.0;
   if(!M5RiskVolume(direction,entry,sl,riskAmount,volume)) return;

   trade.SetExpertMagicNumber(M5Magic);
   const bool ok=(direction==ORDER_TYPE_BUY)
                 ?trade.Buy(volume,_Symbol,entry,sl,tp,M5Label)
                 :trade.Sell(volume,_Symbol,entry,sl,tp,M5Label);
   if(!ok || (trade.ResultRetcode()!=TRADE_RETCODE_DONE &&
              trade.ResultRetcode()!=TRADE_RETCODE_DONE_PARTIAL))
   {
      PrintFormat("M5 order failed: %u %s",trade.ResultRetcode(),
                  trade.ResultRetcodeDescription());
      return;
   }
   PrintFormat("M5 %s opened | SL distance %.5f | TP distance %.5f | Lots %.8f",
               (direction==ORDER_TYPE_BUY?"BUY":"SELL"),stopLossPrice,takeProfitPrice,volume);
}

void OnM5BarOpened()
{
   CheckRiskLimits();
   if(stoppedByDrawdown || dailyLimitReached) return;
   if(!EnableBuy && !EnableSell) return;
   if(Bars(_Symbol,PERIOD_M5)<MathMax(TrendPeriod2,250)+3) return;
   if(!IsTradingSession()) return;
   if(PositionCount(M5Magic)>0) return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol,tick) || tick.ask-tick.bid>MaxSpreadPrice) return;

   double fastPrevious,slowPrevious,fastCurrent,slowCurrent;
   double trend1,trend2,close,adx,atrPrice;
   if(!ReadValue(hFastM5,2,fastPrevious) || !ReadValue(hSlowM5,2,slowPrevious) ||
      !ReadValue(hFastM5,1,fastCurrent)  || !ReadValue(hSlowM5,1,slowCurrent) ||
      !ReadValue(hTrend1,1,trend1)      || !ReadValue(hTrend2,1,trend2) ||
      !ReadValue(hAdx,1,adx) || !ClosedM5ExponentialATR(atrPrice)) return;

   close=iClose(_Symbol,PERIOD_M5,1);
   if(close==0.0 || adx<MinAdx || atrPrice<MinAtrPrice) return;

   const bool bullishCross=(fastPrevious<=slowPrevious && fastCurrent>slowCurrent);
   const bool bearishCross=(fastPrevious>=slowPrevious && fastCurrent<slowCurrent);
   const bool bullishTrend=(close>trend1 && trend1>trend2);
   const bool bearishTrend=(close<trend1 && trend1<trend2);

   const double stopLossPrice=atrPrice*AtrMultiplier;
   const double takeProfitPrice=stopLossPrice*RewardRisk;
   if(stopLossPrice<=0.0 || takeProfitPrice<=0.0) return;

   if(EnableBuy && bullishCross && bullishTrend)
   {
      OpenM5Trade(ORDER_TYPE_BUY,stopLossPrice,takeProfitPrice);
   }
   else if(EnableSell && bearishCross && bearishTrend)
   {
      sellSignals++;
      double rsiValue=0.0;
      if(!ReadValue(hRsi,1,rsiValue) && EnableSellRsiFilter)
      {
         sellRejectedByRsi++;
         return;
      }
      if(EnableSellRsiFilter && rsiValue>SellMaxRsi)
      {
         sellRejectedByRsi++;
         return;
      }
      sellOrdersAttempted++;
      OpenM5Trade(ORDER_TYPE_SELL,stopLossPrice,takeProfitPrice);
   }
}

double GetH4Volume()
{
   const double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(step<=0.0) return 0.0;
   // cTrader: QuantityToVolumeInUnits(H4Lots), NormalizeVolumeInUnits(Down).
   return NormalizeDouble(MathFloor(H4Lots/step+1e-9)*step,8);
}

void OpenH4Trade(const ENUM_ORDER_TYPE direction)
{
   const double lots=GetH4Volume();
   trade.SetExpertMagicNumber(H4Magic);
   // Intentionally NO broker-side SL/TP: matches the original H4 strategy.
   const bool ok=(direction==ORDER_TYPE_BUY)
                 ?trade.Buy(lots,_Symbol,0.0,0.0,0.0,H4Label)
                 :trade.Sell(lots,_Symbol,0.0,0.0,0.0,H4Label);
   if(!ok || (trade.ResultRetcode()!=TRADE_RETCODE_DONE &&
              trade.ResultRetcode()!=TRADE_RETCODE_DONE_PARTIAL))
      PrintFormat("H4 %s failed: %u %s",(direction==ORDER_TYPE_BUY?"BUY":"SELL"),
                  trade.ResultRetcode(),trade.ResultRetcodeDescription());
}

void OnH4BarOpened()
{
   if(Bars(_Symbol,PERIOD_H4)<H4SlowPeriod+3) return;
   double fastPrevious,slowPrevious,fastCurrent,slowCurrent;
   if(!ReadValue(hFastH4,2,fastPrevious) || !ReadValue(hSlowH4,2,slowPrevious) ||
      !ReadValue(hFastH4,1,fastCurrent)  || !ReadValue(hSlowH4,1,slowCurrent)) return;

   const bool buySignal=(fastPrevious<=slowPrevious && fastCurrent>slowCurrent);
   const bool sellSignal=(fastPrevious>=slowPrevious && fastCurrent<slowCurrent);

   if(buySignal)
   {
      ClosePositions(H4Magic,POSITION_TYPE_SELL);
      if(PositionCount(H4Magic,POSITION_TYPE_SELL)==0 &&
         PositionCount(H4Magic,POSITION_TYPE_BUY)==0)
         OpenH4Trade(ORDER_TYPE_BUY);
   }
   if(sellSignal)
   {
      ClosePositions(H4Magic,POSITION_TYPE_BUY);
      if(PositionCount(H4Magic,POSITION_TYPE_BUY)==0 &&
         PositionCount(H4Magic,POSITION_TYPE_SELL)==0)
         OpenH4Trade(ORDER_TYPE_SELL);
   }
}

int OnInit()
{
   if(!AllowRealMoney &&
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE)==ACCOUNT_TRADE_MODE_REAL)
   {
      Print("Real-money account BLOCKED: uncompiled / unvalidated strategy port.");
      return INIT_FAILED;
   }
   if(_Symbol!="XAUUSD")
   {
      Print("GoldMasterBot requires exact XAUUSD symbol; no suffix mapping.");
      return INIT_FAILED;
   }
   // Hedging required: the source allows independent M5 and H4 positions.
   if((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE)!=ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      Print("A hedging MT5 account is required for M5 and H4 to coexist.");
      return INIT_FAILED;
   }
   if(FastPeriod>=SlowPeriod || TrendPeriod1>=TrendPeriod2 || AtrMultiplier<=0.0 ||
      RewardRisk<=0.0 || H4FastPeriod<1 || H4SlowPeriod<1 || H4Lots<=0.0 ||
      FastPeriod<2 || SlowPeriod<3 || TrendPeriod1<5 || TrendPeriod2<10 ||
      AdxPeriod<2 || AtrPeriod<2 || SellRsiPeriod<2 || SellMaxRsi<0.0 ||
      SellMaxRsi>100.0 || RiskPercent<0.01)
   {
      Print("Invalid parameters.");
      return INIT_PARAMETERS_INCORRECT;
   }

   hFastM5=iMA(_Symbol,PERIOD_M5,FastPeriod,0,MODE_EMA,PRICE_CLOSE);
   hSlowM5=iMA(_Symbol,PERIOD_M5,SlowPeriod,0,MODE_EMA,PRICE_CLOSE);
   hTrend1=iMA(_Symbol,PERIOD_M5,TrendPeriod1,0,MODE_EMA,PRICE_CLOSE);
   hTrend2=iMA(_Symbol,PERIOD_M5,TrendPeriod2,0,MODE_EMA,PRICE_CLOSE);
   hAdx=iADXWilder(_Symbol,PERIOD_M5,AdxPeriod);
   hRsi=iRSI(_Symbol,PERIOD_M5,SellRsiPeriod,PRICE_CLOSE);
   hFastH4=iMA(_Symbol,PERIOD_H4,H4FastPeriod,0,MODE_EMA,PRICE_CLOSE);
   hSlowH4=iMA(_Symbol,PERIOD_H4,H4SlowPeriod,0,MODE_EMA,PRICE_CLOSE);
   if(hFastM5==INVALID_HANDLE || hSlowM5==INVALID_HANDLE ||
      hTrend1==INVALID_HANDLE || hTrend2==INVALID_HANDLE ||
      hAdx==INVALID_HANDLE || hRsi==INVALID_HANDLE ||
      hFastH4==INVALID_HANDLE || hSlowH4==INVALID_HANDLE)
   {
      Print("Cannot create one or more MQL5 indicator handles.");
      return INIT_FAILED;
   }
   trade.SetTypeFillingBySymbol(_Symbol);
   trade.SetAsyncMode(false);
   initialEquity=AccountInfoDouble(ACCOUNT_EQUITY);
   dayStartEquity=initialEquity;
   currentDay=UTCMidnight(UTCNow());
   // Do not retroactively trade the bar that was already open at EA start.
   lastM5Open=iTime(_Symbol,PERIOD_M5,0);
   lastH4Open=iTime(_Symbol,PERIOD_H4,0);

   Print("GoldMasterBot started: XAUUSD M5 + H4. DEMO/TEST ONLY.");
   Print("M5 London + New York sessions only (DST-aware).");
   PrintFormat("M5 SELL RSI filter enabled: %s",(EnableSellRsiFilter?"true":"false"));
   PrintFormat("Per-trade limits: SL=$%.2f TP=$%.2f",MaxTradeLoss,MaxTradeProfit);
   Print("Unchanged original behavior: H4 no broker SL, H4 continues after M5 risk cutoff.");
   return INIT_SUCCEEDED;
}

void OnTick()
{
   CheckRiskLimits();

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) continue;
      if(IsOurPosition(ticket,M5Magic)) CheckTradeProfitLoss(ticket,"M5");
   }
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) continue;
      if(IsOurPosition(ticket,H4Magic)) CheckTradeProfitLoss(ticket,"H4");
   }

   const datetime nowM5=iTime(_Symbol,PERIOD_M5,0);
   if(lastM5Open==0) lastM5Open=nowM5;
   else if(nowM5>0 && nowM5!=lastM5Open)
   {
      lastM5Open=nowM5;
      OnM5BarOpened();
   }
   const datetime nowH4=iTime(_Symbol,PERIOD_H4,0);
   if(lastH4Open==0) lastH4Open=nowH4;
   else if(nowH4>0 && nowH4!=lastH4Open)
   {
      lastH4Open=nowH4;
      OnH4BarOpened();
   }
}

void OnDeinit(const int reason)
{
   Print("===== GoldTrader V1.1 Diagnostics =====");
   PrintFormat("SELL signals: %d",sellSignals);
   PrintFormat("SELL rejected by RSI: %d",sellRejectedByRsi);
   PrintFormat("SELL orders attempted: %d",sellOrdersAttempted);
   PrintFormat("Maximum individual trade loss: $%.2f",MaxTradeLoss);
   PrintFormat("Maximum individual trade profit: $%.2f",MaxTradeProfit);
   Print("=======================================");
   if(hFastM5!=INVALID_HANDLE) IndicatorRelease(hFastM5);
   if(hSlowM5!=INVALID_HANDLE) IndicatorRelease(hSlowM5);
   if(hTrend1!=INVALID_HANDLE) IndicatorRelease(hTrend1);
   if(hTrend2!=INVALID_HANDLE) IndicatorRelease(hTrend2);
   if(hAdx!=INVALID_HANDLE) IndicatorRelease(hAdx);
   if(hRsi!=INVALID_HANDLE) IndicatorRelease(hRsi);
   if(hFastH4!=INVALID_HANDLE) IndicatorRelease(hFastH4);
   if(hSlowH4!=INVALID_HANDLE) IndicatorRelease(hSlowH4);
}

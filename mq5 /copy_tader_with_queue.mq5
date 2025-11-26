// copy_tader_with_queue.mq5
// CopyTrader EA — Queue + Worker-pool + Mutex (GlobalVariable-based)
// Notes:
//  - Internal pending queue for incoming signals
//  - Worker pool (MaxWorkers) processed across timer ticks
//  - Uses a GlobalVariable as a simple mutex to protect the trade send section
//  - This approach throttles execution; MQL5 doesn't provide OS-level threads for EAs.

#property copyright "CopyTrader"
#property version   "1.3"
#property strict

#include <JAson.mqh>
#include <Trade\Trade.mqh>
#include <Files\File.mqh>


input string BackendURL                = "http://127.0.0.1:8080";
input string ApiKey                    = "";
input string HmacSecret                = "";
input string FollowerAccountId         = "";
input int    PollIntervalSeconds       = 0.1;
input int    MaxRetriesPerSignal       = 3;
input int    AckTimeoutSeconds         = 10;
input double MaxRiskPercentPerTrade    = 2.0;
input string IdempotencyFileName       = "CopyTraderExecutedIds.txt";
input bool   EnableMarginCheck         = true;
input bool   DryRun                    = false;

input int    MaxWorkers                = 3;    // maximum worker slots (throttle concurrency)
input int    WorkerTickIntervalMs      = 200;  // not used for sleep here, left configurable

CTrade trade;

struct Signal_t
{
  string id;
  string client_order_id;
  string symbol;
  string side;
  double lots;
  string order_type;
  double price;
  double stop_loss;
  double take_profit;
  long when;
  int attempts;
};

Signal_t pendingQueue[];
// ---------------- Worker system structures ----------------

struct Worker_t
{
  bool used;
  Signal_t sig;
  int state;
  datetime started_at;
  bool success;
};


Worker_t workers[]; // forward declare below

string executedIds[];

int consecutivePollErrors = 0;
string MutexName = "CopyTrader_Mutex";

void LogMsg(const string msg) { Print("[CopyTraderEA] ", msg); }


// ---------- File utilities ----------
bool FileExistsLocal(const string name)
{
  int h = FileOpen(name, FILE_READ|FILE_ANSI);
  if(h == INVALID_HANDLE) return(false);
  FileClose(h);
  return(true);
}

void LoadExecutedIds()
{
  ArrayResize(executedIds,0);
  if(!FileExistsLocal(IdempotencyFileName)) { LogMsg("Idemp file not found"); return; }
  int handle = FileOpen(IdempotencyFileName, FILE_READ|FILE_ANSI);
  if(handle == INVALID_HANDLE) { LogMsg("Unable to open idemp file"); return; }
  while(!FileIsEnding(handle))
  {
    string line = FileReadString(handle);
    line = StringTrimLeft(line);
    line = StringTrimRight(line);
    if(StringLen(line) > 0)
    {
      int sz = ArraySize(executedIds);
      ArrayResize(executedIds, sz+1);
      executedIds[sz] = line;
    }
  }
  FileClose(handle);
}

void PersistExecutedId(const string id)
{
  int h = FileOpen(IdempotencyFileName, FILE_WRITE|FILE_READ|FILE_ANSI);
  if(h == INVALID_HANDLE) { LogMsg("Failed to open idemp for append"); return; }
  FileWriteString(h, id + "\n");
  FileClose(h);
  int sz = ArraySize(executedIds);
  ArrayResize(executedIds, sz+1);
  executedIds[sz] = id;
}

// ---------- Queue ----------
void EnqueueSignal(const Signal_t &s)
{
  int sz = ArraySize(pendingQueue);
  ArrayResize(pendingQueue, sz+1);
  pendingQueue[sz] = s;
  LogMsg("Enqueued: " + s.client_order_id + " symbol=" + s.symbol);
}

bool DequeueSignal(Signal_t &out)
{
  int n = ArraySize(pendingQueue);
  if(n == 0) return false;
  out = pendingQueue[0];
  for(int i=1;i<n;i++) pendingQueue[i-1] = pendingQueue[i];
  ArrayResize(pendingQueue, n-1);
  return true;
}

int QueueLength() { return ArraySize(pendingQueue); }

// ---------- Mutex ----------
bool MutexTryLock()
{
  if(!GlobalVariableCheck(MutexName)) GlobalVariableSet(MutexName, 0);
  double v = GlobalVariableGet(MutexName);
  if((int)v == 0) { GlobalVariableSet(MutexName, 1); return true; }
  return false;
}
void MutexUnlock() { if(GlobalVariableCheck(MutexName)) GlobalVariableSet(MutexName, 0); }

// ---------- Workers ----------
void InitWorkers()
{
  int cur = ArraySize(workers);
  if(cur < MaxWorkers) ArrayResize(workers, MaxWorkers);
  for(int i=0;i<ArraySize(workers);++i) workers[i].used = false;
}

int ActiveWorkersCount()
{
  int c=0;
  for(int i=0;i<ArraySize(workers);++i) if(workers[i].used) c++;
  return c;
}

bool StartWorkerWithSignal(const Signal_t &s)
{
  for(int i=0;i<ArraySize(workers);++i)
  {
    if(!workers[i].used)
    {
      workers[i].used = true;
      workers[i].sig = s;
      workers[i].state = 0;
      workers[i].started_at = TimeCurrent();
      workers[i].success = false;
      LogMsg("Started worker slot=" + IntegerToString(i) + " id=" + s.client_order_id);
      return true;
    }
  }
  return false;
}

// ---------- Execute internal ----------
bool ExecuteSignalInternal(const Signal_t &s)
{
  if(!SymbolSelect(s.symbol, true)) { LogMsg("Symbol not available: " + s.symbol); return false; }
  double minLot = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_MIN);
  double maxLot = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_MAX);
  double lotStep = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_STEP);
  if(minLot <= 0) minLot = 0.01;
  if(lotStep <= 0) lotStep = 0.01;
  double lots = MathMax(minLot, s.lots);
  double steps = MathRound(lots / lotStep); lots = steps * lotStep;
  if(lots > maxLot) { LogMsg("Lots > max"); return false; }

  if(EnableMarginCheck)
  {
    ENUM_ORDER_TYPE ordType = ORDER_TYPE_BUY;
    if(StringFind(s.side, "sell") >= 0) ordType = ORDER_TYPE_SELL;
    double margin = 0.0;
    bool ok = OrderCalcMargin(ordType, s.symbol, lots, s.price, margin);
    double free = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
    LogMsg(StringFormat("margin=%.2f free=%.2f", margin, free));
    if(ok && margin > free) return false;
  }

  if(DryRun) { LogMsg(StringFormat("DRY RUN: %s %.2f %s", s.side, lots, s.symbol)); return true; }

  bool sent = false;
  trade.SetDeviationInPoints(10);
  if(StringFind(s.side, "sell") >= 0) sent = trade.Sell(lots, s.symbol);
  else sent = trade.Buy(lots, s.symbol);

  if(sent) { LogMsg("Order sent ticket=" + IntegerToString((int)trade.ResultOrder())); return true; }
  LogMsg("Order failed ret=" + IntegerToString(trade.ResultRetcode()));
  return false;
}

// ---------- Worker tick ----------
void ProcessWorkersTick()
{
  for(int i=0;i<ArraySize(workers);++i)
  {
    if(!workers[i].used) continue;
    if(workers[i].state == 0)
    {
      if(MutexTryLock())
      {
        LogMsg("Worker executing slot=" + IntegerToString(i));
        bool ok = ExecuteSignalInternal(workers[i].sig);
        workers[i].success = ok;
        MutexUnlock();
        workers[i].state = 1;
      }
    }
    else if(workers[i].state == 1)
    {
      // send ack
      if(workers[i].success) PersistExecutedId(workers[i].sig.client_order_id);
      SendAckToBackend(workers[i].sig.client_order_id, workers[i].sig.id, 0, workers[i].success ? "filled" : "error", "worker done");
      workers[i].state = 2;
    }
    else if(workers[i].state == 2)
    {
      LogMsg("Worker finished slot=" + IntegerToString(i));
      workers[i].used = false;
    }
  }
}

// ---------- Backend polling and enqueue ----------
int HttpGetSimple(const string url, const string headers, string &body, string &respHeaders)
{
    uchar result[];
    uchar post[]; ArrayResize(post, 0);
    int timeout = 10000;

    int status = WebRequest("GET", url, headers, timeout, post, result, respHeaders);
    if(status == -1)
    {
        body = "";
        return -1;
    }

    // Correct: convert uchar[] -> string
    if(ArraySize(result) > 0)
    {
        uchar tmp[];
        ArrayResize(tmp, ArraySize(result) + 1);

        for(int i=0; i < ArraySize(result); i++)
            tmp[i] = result[i];

        tmp[ArraySize(result)] = 0;

        body = CharArrayToString(tmp);
    }
    else
    {
        body = "";
    }

    return status;
}


void EnqueueSignalsFromJson_WithLibrary(const string body_raw)
{
  // 1) normalize (helps with BOM/XSSI)
  string body = NormalizeJsonString(body_raw);

  // 2) parse using JAson (Deserialize is the method implemented in JAson.mqh)
  CJAVal root;
  if(!root.Deserialize(body))
  {
    LogMsg("JSON parse failed: invalid JSON (after Normalize). Body preview: " + StringSubstr(body, 0, MathMin(StringLen(body), 300)));
    return;
  }

  // 3) ensure "signals" exists
  if(!root.HasKey("signals"))
  {
    LogMsg("JSON has no 'signals' key");
    return;
  }

  // 4) get the signals value (operator[] returns a pointer, so dereference to get a CJAVal)
  CJAVal* pSignalsPtr = root["signals"];       // operator[](string) returns CJAVal*
  if(pSignalsPtr == NULL)
  {
    LogMsg("signals key exists but could not get pointer");
    return;
  }
  CJAVal signals = *pSignalsPtr;               // copy value for easy safe calls

  // 5) check it's an array
  if(signals.type != jtARRAY)
  {
    LogMsg("signals is not an array (type=" + IntegerToString((int)signals.type) + ")");
    return;
  }

  int count = signals.Size();
  LogMsg("Found " + IntegerToString(count) + " signals");

  // 6) iterate each array element
  for(int i = 0; i < count; ++i)
  {
  CJAVal* pElemPtr = signals[i];
  if(pElemPtr == NULL) continue;
  CJAVal node = *pElemPtr;   // copy node for safe method calls

  if(node.type != jtOBJ) continue;

  Signal_t s;
  s.id = ""; s.client_order_id = ""; s.symbol = ""; s.side = "buy";
  s.lots = 0.0; s.order_type = "market"; s.price = 0.0; s.stop_loss = 0.0; s.take_profit = 0.0; s.when = 0;

  CJAVal* f;

  f = node.FindKey("id");
  if(f != NULL) s.id = (*f).ToStr();

  f = node.FindKey("client_order_id");
  if(f != NULL) s.client_order_id = (*f).ToStr();

  f = node.FindKey("symbol");
  if(f != NULL) s.symbol = (*f).ToStr();

  f = node.FindKey("side");
  if(f != NULL) s.side = ToLowerString((*f).ToStr());

  f = node.FindKey("lots");
  if(f != NULL) s.lots = (*f).ToDbl();

  f = node.FindKey("order_type");
  if(f != NULL) s.order_type = ToLowerString((*f).ToStr());

  f = node.FindKey("price");
  if(f != NULL) s.price = (*f).ToDbl();

  f = node.FindKey("stop_loss");
  if(f != NULL) s.stop_loss = (*f).ToDbl();

  f = node.FindKey("take_profit");
  if(f != NULL) s.take_profit = (*f).ToDbl();

  f = node.FindKey("when");
  if(f != NULL) s.when = (long)(*f).ToInt();

  // fallback and dedupe checks
  if(StringLen(s.client_order_id) == 0) s.client_order_id = s.id;
  if(StringLen(s.client_order_id) == 0) { LogMsg("Skipping signal with no client_order_id or id"); continue; }
  if(HasExecutedId(s.client_order_id)) { LogMsg("Already executed: " + s.client_order_id); continue; }

  EnqueueSignal(s);
 }
}

void PollBackend()
{
  string accountId = FollowerAccountId;
  if(StringLen(accountId)==0) accountId = IntegerToString((int)AccountInfoInteger(ACCOUNT_LOGIN));
  string url = BackendURL + "/api/v1/signals?account_id=" + accountId;
  string headers = "Content-Type: application/json\r\n"; if(StringLen(ApiKey)>0) headers += "X-API-KEY: " + ApiKey + "\r\n";
  string body, resp;
  
  int st = HttpGetSimple(url, headers, body, resp);
  if(st <= 0) { LogMsg("HttpGet failed " + IntegerToString(st)); return; }
  EnqueueSignalsFromJson_WithLibrary(body);
  LogMsg("QueueLen=" + IntegerToString(QueueLength()) + " Active=" + IntegerToString(ActiveWorkersCount()));
}

//--- Utils --------
// ----------------- helpers -----------------
string NormalizeJsonString(const string in)
{
  string s = in;
  // strip UTF-8 BOM (0xFEFF)
  if(StringLen(s) > 0 && StringGetCharacter(s,0) == 0xFEFF) s = StringSubstr(s,1);
  // strip XSSI prefix if present
  if(StringLen(s) >= 4 && StringSubstr(s,0,4) == ")]}',") s = StringSubstr(s,4);
  // trim leading control chars / whitespace
  while(StringLen(s) > 0 && StringGetCharacter(s,0) <= 32) s = StringSubstr(s,1);
  return s;
}

// convert uchar[] from WebRequest to zero-terminated string reliably
string UcharArrayToString(const uchar &arr[])
{
  int n = ArraySize(arr);
  if(n == 0) return "";
  uchar tmp[]; ArrayResize(tmp, n + 1);
  for(int i=0;i<n;i++) tmp[i] = arr[i];
  tmp[n] = 0;
  return(CharArrayToString(tmp));
}
/*
string NormalizeJsonString(const string in)
{
  string s = in;
  // strip UTF-8 BOM (U+FEFF)
  if(StringLen(s) > 0 && StringGetCharacter(s,0) == 0xFEFF)
    s = StringSubstr(s, 1);

  // trim leading control characters (tabs, newlines, spaces)
  while(StringLen(s) > 0 && StringGetCharacter(s,0) <= 32)
    s = StringSubstr(s, 1);

  return s;
}*/


// ---------- Ack POST ----------
int HttpPostSimple(const string url, const string headers, const uchar &data[], string &body)
{
  uchar result[]; int timeout = 10000; string respHeaders;
  int res = WebRequest("POST", url, headers, timeout, data, result, respHeaders);
  if(res == -1) return -1;
  body = ""; for(int i=0;i<ArraySize(result);++i) body += (char)result[i];
  return res;
}

void SendAckToBackend(const string clientOrderId, const string signalId, const long mt5Ticket, const string status, const string details)
{
  string url = BackendURL + "/api/v1/ack"; string headers = "Content-Type: application/json\r\n"; if(StringLen(ApiKey)>0) headers += "X-API-KEY: " + ApiKey + "\r\n";
  string body = StringFormat("{\"client_order_id\":\"%s\",\"signal_id\":\"%s\",\"mt5_ticket\":%d,\"status\":\"%s\",\"details\":\"%s\"}", clientOrderId, signalId, mt5Ticket, status, details);
  uchar data[]; int blen = StringLen(body); ArrayResize(data, blen);
  for(int i=0;i<blen;i++) data[i] = (uchar)StringGetCharacter(body, i);
  string resp; int st = HttpPostSimple(url, headers, data, resp);
  if(st <= 0) LogMsg("Ack POST failed " + IntegerToString(st));
}

// ---------- JSON helpers (same as earlier) ----------
int JsonFindKey(const string json, const string key, int startPos=0) { string pattern = '"' + key + '"'; return StringFind(json, pattern, startPos); }
bool JsonExtractString(const string json, int keyPos, string &value) { int colon = StringFind(json, ":", keyPos); if(colon<0) return false; int q1=StringFind(json,"\"",colon); if(q1<0) q1=StringFind(json,"\"",colon); if(q1<0) return false; int q2=StringFind(json,"\"",q1+1); if(q2<0) q2=StringFind(json,"\"",q1+1); if(q2<0) return false; value=StringSubstr(json,q1+1,q2-q1-1); return true; }
bool JsonExtractNumber(const string json, int keyPos, double &value) { int colon = StringFind(json, ":", keyPos); if(colon<0) return false; int start = colon+1; while(start<StringLen(json) && StringGetCharacter(json,start)<=32) start++; int i=start; bool f=false; while(i<StringLen(json)) { uchar ch=(uchar)StringGetCharacter(json,i); if((ch>='0'&&ch<='9')||ch=='-'||ch=='+'||ch=='.'||ch=='e'||ch=='E'){ f=true; i++; continue;} break;} if(!f) return false; string numstr = StringSubstr(json,start,i-start); numstr = StringTrimLeft(numstr);numstr = StringTrimRight(numstr); value = StringToDouble(numstr); return true; }
bool JsonArrayBounds(const string json, const string key, int &objStart, int &objEnd)
{
  objStart = -1;
  objEnd   = -1;

  // find the quoted key first (exact match)
  int kpos = JsonFindKey(json, key);
  if(kpos < 0) return false;

  // find the colon after the key
  int colon = StringFind(json, ":", kpos);
  if(colon < 0) return false;

  // find the '[' that starts the array (after colon)
  int arrStart = StringFind(json, "[", colon);
  if(arrStart < 0) return false;

  int depth = 0;
  int len = StringLen(json);
  for(int i = arrStart; i < len; ++i)
  {
    int ch = StringGetCharacter(json, i); // use int for safety
    if(ch == '[') depth++;
    else if(ch == ']')
    {
      depth--;
      if(depth == 0)
      {
        objStart = arrStart;
        objEnd = i;
        return true;
      }
    }
  }

  // matching closing bracket not found
  objStart = -1;
  objEnd   = -1;
  return false;
}
int JsonNextObject(const string json, int arrayStartIdx, int arrayEndIdx, int fromIdx, int &objStart, int &objEnd) { int i=fromIdx; while(i<=arrayEndIdx){ int brace = StringFind(json,"{",i); if(brace<0||brace>arrayEndIdx) return -1; int depth=0; for(int j=brace;j<=arrayEndIdx;++j){ char c=StringGetCharacter(json,j); if(c=='{') depth++; else if(c=='}'){ depth--; if(depth==0){ objStart=brace; objEnd=j; return objStart; } } } i = brace+1; } return -1; }
bool JsonGetFieldStringInObject(const string json, int objStart, int objEnd, const string key, string &out) { int kpos = JsonFindKey(json,key,objStart); if(kpos<0||kpos>objEnd) return false; return JsonExtractString(json,kpos,out); }
bool JsonGetFieldNumberInObject(const string json, int objStart, int objEnd, const string key, double &out) { int kpos = JsonFindKey(json,key,objStart); if(kpos<0||kpos>objEnd) return false; return JsonExtractNumber(json,kpos,out); }

string ToLowerString(const string s) { string out=""; for(int i=0;i<StringLen(s);++i){ char c=(char)StringGetCharacter(s,i); if(c>='A'&&c<='Z') c=(char)(c+32); out += c; } return out; }
bool HasExecutedId(const string id) { for(int i=0;i<ArraySize(executedIds);++i) if(executedIds[i]==id) return true; return false; }

// ---------- EA lifecycle ----------
int OnInit() { LogMsg("Init queue+workers v1.3"); LoadExecutedIds(); InitWorkers(); EventSetTimer(1); return(INIT_SUCCEEDED); }
void OnDeinit(const int reason) { EventKillTimer(); LogMsg("Deinit"); }
void OnTimer()
{
  static datetime lastPoll = 0;
  if(TimeCurrent() - lastPoll >= PollIntervalSeconds) { lastPoll = TimeCurrent(); PollBackend(); }
  // start workers
  while(ActiveWorkersCount() < MaxWorkers && QueueLength() > 0)
  {
    Signal_t s; if(DequeueSignal(s)) StartWorkerWithSignal(s); else break;
  }
  ProcessWorkersTick();
}

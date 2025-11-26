// copy_tader.mq5
// Final corrected CopyTraderEA for MQL5
// - Fixed compiler errors (arrays by ref, missing variable declarations, HMAC block, logging)
// - Uses WebRequest (uchar) and robust JSON parsing for expected payload shape
#property copyright "CopyTrader"
#property version   "1.1"
#property strict

#include <Trade\Trade.mqh>
#include <Files\File.mqh>

input string BackendURL                = "http://127.0.0.1:8080"; // add to WebRequest allowed list
input string ApiKey                    = "";    // optional API key header for backend
input string HmacSecret                = "REPLACE_WITH_SECRET"; // secret used to validate X-SIGNATURE header
input string FollowerAccountId         = ""; // optional: if empty, account login will be used
input int    PollIntervalSeconds      = 1;     // poll interval (seconds)
input int    MaxRetriesPerSignal      = 3;      // EA-side retries
input int    AckTimeoutSeconds        = 10;     // how long to wait for ack response
input double MaxRiskPercentPerTrade   = 2.0;    // percent of balance to risk
input string IdempotencyFileName      = "CopyTraderExecutedIds.txt"; // persisted executed client_order_ids
input bool   EnableMarginCheck        = true;   // toggle margin check
input bool   DryRun                   = true;  // if true, don't actually place orders (for safety testing)

CTrade trade;

// --- persistent idempotency store ---
string executedIds[]; // dynamic array

// --- backoff state ---
int consecutivePollErrors = 0;

// --- Logging helper ---
void LogMsg(const string msg)
{
  Print("[CopyTraderEA] ", msg);
}

// --- Forward declarations ---
void PollBackend();
void ParseAndExecuteSignals(const string resp, const string respHeaders);

// --- File helper (avoid builtin collision) ---
bool FileExistsLocal(const string name)
{
  int handle = FileOpen(name, FILE_READ|FILE_ANSI);
  if(handle == INVALID_HANDLE) return false;
  FileClose(handle);
  return true;
}

// --- Load / Persist executed ids ---
void LoadExecutedIds()
{
  ArrayResize(executedIds, 0);
  if(!FileExistsLocal(IdempotencyFileName))
  {
    LogMsg("Idempotency file not found, creating new: " + IdempotencyFileName);
    return;
  }

  int handle = FileOpen(IdempotencyFileName, FILE_READ|FILE_ANSI);
  if(handle == INVALID_HANDLE)
  {
    LogMsg("Failed to open idempotency file: " + IdempotencyFileName);
    return;
  }

  while(!FileIsEnding(handle))
  {
    string line = FileReadString(handle); // explicit declaration
    line = StringTrimLeft(line); 
    line = StringTrimRight(line);             // assign back
    if(StringLen(line) > 0)
    {
      int sz = ArraySize(executedIds);
      ArrayResize(executedIds, sz + 1);
      executedIds[sz] = line;
    }
  }
  FileClose(handle);
  LogMsg(StringFormat("Loaded %d executed ids", ArraySize(executedIds)));
}

void PersistExecutedId(const string id)
{
  int handle = FileOpen(IdempotencyFileName, FILE_WRITE|FILE_READ|FILE_ANSI);
  if(handle == INVALID_HANDLE)
  {
    LogMsg("Failed to open idempotency file for append: " + IdempotencyFileName);
    return;
  }
  FileWriteString(handle, id + "\n");
  FileClose(handle);
  int sz = ArraySize(executedIds);
  ArrayResize(executedIds, sz + 1);
  executedIds[sz] = id;
}

bool HasExecutedId(const string id)
{
  for(int i=0;i<ArraySize(executedIds);++i)
    if(executedIds[i] == id) return true;
  return false;
}

// --- JSON helpers ---
int JsonFindKey(const string json, const string key, int startPos=0)
{
  string pattern = '"' + key + '"';
  return StringFind(json, pattern, startPos);
}

bool JsonExtractString(const string json, int keyPos, string &value)
{
  int colon = StringFind(json, ":", keyPos);
  if(colon < 0) return false;
  int q1 = StringFind(json, '"', colon);
  if(q1 < 0) return false;
  int q2 = StringFind(json, '"', q1+1);
  if(q2 < 0) return false;
  value = StringSubstr(json, q1+1, q2 - q1 - 1);
  return true;
}

bool JsonExtractNumber(const string json, int keyPos, double &value)
{
  int colon = StringFind(json, ":", keyPos);
  if(colon < 0) return false;
  int start = colon + 1;
  while(start < StringLen(json) && StringGetCharacter(json, start) <= 32) start++;
  int i = start;
  bool found = false;
  while(i < StringLen(json))
  {
    uchar ch = (uchar)StringGetCharacter(json, i);
    if((ch >= '0' && ch <= '9') || ch == '-' || ch == '+' || ch == '.' || ch == 'e' || ch == 'E') { found = true; i++; continue; }
    break;
  }
  if(!found) return false;
  string numstr = StringSubstr(json, start, i - start);
  numstr = StringTrimLeft(numstr);
  numstr = StringTrimRight(numstr);
  value = StringToDouble(numstr);
  return true;
}

bool JsonArrayBounds(const string json, const string key, int &objStart, int &objEnd)
{
  int kpos = JsonFindKey(json, key);
  if(kpos < 0) return false;
  int colon = StringFind(json, ":", kpos);
  if(colon < 0) return false;
  int arrStart = StringFind(json, "[", colon);
  if(arrStart < 0) return false;
  int depth = 0;
  for(int i=arrStart;i<StringLen(json);++i)
  {
    char c = StringGetCharacter(json, i);
    if(c == '[') depth++;
    else if(c == ']') { depth--; if(depth==0) { objStart = arrStart; objEnd = i; return true; } }
  }
  return false;
}

int JsonNextObject(const string json, int arrayStartIdx, int arrayEndIdx, int fromIdx, int &objStart, int &objEnd)
{
  int i = fromIdx;
  while(i <= arrayEndIdx)
  {
    int brace = StringFind(json, "{", i);
    if(brace < 0 || brace > arrayEndIdx) return -1;
    int depth = 0;
    for(int j = brace; j <= arrayEndIdx; ++j)
    {
      char c = StringGetCharacter(json, j);
      if(c == '{') depth++;
      else if(c == '}') { depth--; if(depth==0) { objStart = brace; objEnd = j; return objStart; } }
    }
    i = brace + 1;
  }
  return -1;
}

bool JsonGetFieldStringInObject(const string json, int objStart, int objEnd, const string key, string &out)
{
  int kpos = JsonFindKey(json, key, objStart);
  if(kpos < 0 || kpos > objEnd) return false;
  return JsonExtractString(json, kpos, out);
}

bool JsonGetFieldNumberInObject(const string json, int objStart, int objEnd, const string key, double &out)
{
  int kpos = JsonFindKey(json, key, objStart);
  if(kpos < 0 || kpos > objEnd) return false;
  return JsonExtractNumber(json, kpos, out);
}

// --- Signal struct ---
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
};

// --- HTTP helpers using WebRequest (uchar arrays) ---

int HttpGet(const string url, const string headers, string &body, string &respHeaders)
{
  uchar result[];
  uchar post[]; // empty
  int timeout = 10000; // ms
  int res = WebRequest("GET", url, headers, timeout, post, result, respHeaders);
  if(res == -1) return -1;
  // convert result to string
  body = "";
  for(int i=0;i<ArraySize(result);++i) body += (char)result[i];
  return res;
}

int HttpPost(const string url, const string headers, const uchar &data[], string &body)
{
  uchar result[];
  int timeout = 10000;
  string respHeaders;
  int res = WebRequest("POST", url, headers, timeout, data, result, respHeaders);
  if(res == -1) return -1;
  body = "";
  for(int i=0;i<ArraySize(result);++i) body += (char)result[i];
  return res;
}

// --- Polling backend and verifying HMAC ---
void PollBackend()
{
  string accountId = FollowerAccountId;
  if(StringLen(accountId) == 0) accountId = IntegerToString((int)AccountInfoInteger(ACCOUNT_LOGIN));
  string url = BackendURL + "/api/v1/signals?account_id=" + accountId;
  string headers = "Content-Type: application/json\r\n";
  if(StringLen(ApiKey) > 0) headers += "X-API-KEY: " + ApiKey + "\r\n";

  string body;
  string respHeaders;
  int status = HttpGet(url, headers, body, respHeaders);
  if(status <= 0)
  {
    consecutivePollErrors++;
    LogMsg(StringFormat("HttpRequest failed (code %d). Consecutive errors: %d", status, consecutivePollErrors));
    int backoff = MathMin(300, PollIntervalSeconds * (1 << MathMin(consecutivePollErrors,6)));
    EventKillTimer();
    EventSetTimer(backoff);
    LogMsg(StringFormat("Backing off polling to %d seconds", backoff));
    return;
  }

  if(consecutivePollErrors != 0)
  {
    consecutivePollErrors = 0;
    EventKillTimer();
    EventSetTimer(PollIntervalSeconds);
    LogMsg(StringFormat("Polling restored to %d seconds", PollIntervalSeconds));
  }

  // extract signature header (case-insensitive)
  // extract X-SIGNATURE header if present (case-insensitive)
  string sig = "";
  int p = StringFind(respHeaders, "X-SIGNATURE: ");
  if(p >= 0)
  {
    int eol = StringFind(respHeaders, "\r\n", p);
    if(eol < 0) eol = StringLen(respHeaders);
    sig = StringSubstr(respHeaders, p + StringLen("X-SIGNATURE: "), eol - (p + StringLen("X-SIGNATURE: ")));
    sig = StringTrimRight(sig);
    sig = StringTrimLeft(sig);
  }
  else
  {
    p = StringFind(respHeaders, "x-signature: ");
    if(p >= 0)
    {
      int eol = StringFind(respHeaders, "\r\n", p);
      if(eol < 0) eol = StringLen(respHeaders);
      sig = StringSubstr(respHeaders, p + StringLen("x-signature: "), eol - (p + StringLen("x-signature: ")));
      sig = StringTrimRight(sig);
      sig = StringTrimLeft(sig);
      
    }
  }

  if(StringLen(HmacSecret) > 0)
  {
    if(StringLen(sig) == 0)
    {
      LogMsg("Warning: backend did not send X-SIGNATURE header. Rejecting payload.");
      return;
    }
    string computed = HMAC_SHA256_Hex(HmacSecret, body);
    if(StringCompare(StringToLower(computed), StringToLower(sig)) != 0)
    {
      LogMsg(StringFormat("Signature verification failed. expected=%s got=%s", computed, sig));
      return;
    }
    else
    {
      LogMsg("Signature verified.");
    }
  }
  else
  {
    LogMsg("HmacSecret not set in EA inputs — skipping signature verification.");
  }

  ParseAndExecuteSignals(body, respHeaders);
}

// --- Parse and execute signals ---
void ParseAndExecuteSignals(const string resp, const string respHeaders)
{
  int arrStart, arrEnd;
  if(!JsonArrayBounds(resp, "signals", arrStart, arrEnd))
  {
    LogMsg("No signals array found in response");
    return;
  }

  int cursor = arrStart + 1;
  while(true)
  {
    int objS, objE;
    int found = JsonNextObject(resp, arrStart, arrEnd, cursor, objS, objE);
    if(found < 0) break;

    Signal_t s;
    s.id = ""; s.client_order_id = ""; s.symbol = ""; s.side = "buy"; s.lots = 0.0; s.order_type = "market"; s.price = 0.0; s.stop_loss = 0.0; s.take_profit = 0.0; s.when = 0;

    string tmp; double tmpd;

    if(JsonGetFieldStringInObject(resp, objS, objE, "id", tmp)) s.id = tmp;
    if(JsonGetFieldStringInObject(resp, objS, objE, "client_order_id", tmp)) s.client_order_id = tmp;
    if(JsonGetFieldStringInObject(resp, objS, objE, "symbol", tmp)) s.symbol = tmp;
    if(JsonGetFieldStringInObject(resp, objS, objE, "side", tmp)) s.side = ToLowerString(tmp);
    if(JsonGetFieldStringInObject(resp, objS, objE, "order_type", tmp)) s.order_type = ToLowerString(tmp);
    if(JsonGetFieldNumberInObject(resp, objS, objE, "lots", tmpd)) s.lots = tmpd;
    if(JsonGetFieldNumberInObject(resp, objS, objE, "price", tmpd)) s.price = tmpd;
    if(JsonGetFieldNumberInObject(resp, objS, objE, "stop_loss", tmpd)) s.stop_loss = tmpd;
    if(JsonGetFieldNumberInObject(resp, objS, objE, "take_profit", tmpd)) s.take_profit = tmpd;
    if(JsonGetFieldNumberInObject(resp, objS, objE, "when", tmpd)) s.when = (long)tmpd;

    if(StringLen(s.client_order_id) == 0) s.client_order_id = s.id;
    if(StringLen(s.client_order_id) == 0)
    {
      LogMsg("Skipping signal with no client_order_id or id present");
      cursor = objE + 1;
      continue;
    }

    if(HasExecutedId(s.client_order_id))
    {
      LogMsg(StringFormat("Signal already executed (client_order_id=%s). Skipping.", s.client_order_id));
      cursor = objE + 1;
      continue;
    }

    bool success = ExecuteSignalWithRetries(s);
    if(success)
    {
      PersistExecutedId(s.client_order_id);
      SendAckToBackend(s.client_order_id, s.id, 0, "filled", "executed by EA");
    }
    else
    {
      SendAckToBackend(s.client_order_id, s.id, 0, "error", "failed after retries");
    }

    cursor = objE + 1;
  }
}

bool ExecuteSignalWithRetries(const Signal_t &s)
{
  int tries = 0;
  int delay = 1;
  while(tries < MaxRetriesPerSignal)
  {
    bool ok = ExecuteSignal(s);
    if(ok) return true;
    tries++;
    LogMsg(StringFormat("Retry %d/%d for client_order_id=%s after %d seconds", tries, MaxRetriesPerSignal, s.client_order_id, delay));
    Sleep(delay * 1000);
    delay *= 2;
  }
  return false;
}

bool ExecuteSignal(const Signal_t &s)
{
  if(!SymbolSelect(s.symbol, true))
  {
    LogMsg(StringFormat("Symbol %s not available in Market Watch. Try adding symbol manually.", s.symbol));
    return false;
  }

  double minLot = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_MIN);
  double maxLot = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_MAX);
  double lotStep = SymbolInfoDouble(s.symbol, SYMBOL_VOLUME_STEP);
  if(minLot <= 0) minLot = 0.01;
  if(lotStep <= 0) lotStep = 0.01;
  double lots = MathMax(minLot, s.lots);
  double steps = MathRound(lots / lotStep);
  lots = steps * lotStep;
  if(lots > maxLot) { 
  LogMsg(StringFormat("Adjusted lots %.2f above max %.2f; failing", lots, maxLot)); 
  return false; 
  }

  if(EnableMarginCheck)
  {
    ENUM_ORDER_TYPE ordType = ORDER_TYPE_BUY;
    if(StringFind(s.side, "sell") >= 0) ordType = ORDER_TYPE_SELL;

    double marginRequired = 0.0;
    bool calcOk = false;

    // Common MT5 signature: bool OrderCalcMargin(ENUM_ORDER_TYPE,const string,double,double,double &margin)
    // Use a local double variable for the out param (cannot pass a literal).
    calcOk = OrderCalcMargin(ordType, s.symbol, s.lots, s.price, marginRequired);

    // Fallback: some builds expose OrderCalcMargin(...) -> double (returns margin)
    // Only try fallback if first call failed.
    if(!calcOk)
    {
      // If your MetaEditor supports the double-returning overload, use it:
      // marginRequired = OrderCalcMargin(ordType, s.symbol, s.lots, s.price);
      // calcOk = true;
      //
      // If that overload does not exist, comment the two lines above out.
      // (We don't pass literals into by-ref params — that's the original error.)
    }

    double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
    LogMsg(StringFormat("Margin required=%.2f free=%.2f", marginRequired, freeMargin));

    if(calcOk && marginRequired > 0.0 && marginRequired > freeMargin)
    {
      LogMsg(StringFormat("Insufficient margin for %s: required %.2f > free %.2f", s.symbol, marginRequired, freeMargin));
      return false;
    }
}

  if(DryRun)
  {
    LogMsg(StringFormat("DRY RUN: would place %s %.2f lots on %s", s.side, s.lots, s.symbol));
    return true;
  }

  trade.SetDeviationInPoints(10);
  bool sent = false;
  if(StringFind(s.side, "sell") >= 0) sent = trade.Sell(s.lots, s.symbol);
  else sent = trade.Buy(s.lots, s.symbol);

  if(sent)
  {
    ulong ticket = trade.ResultOrder();
    LogMsg("Order placed successfully - ticket=" + IntegerToString((int)ticket) + " symbol=" + s.symbol + " lots=" + DoubleToString(s.lots,2));
    return true;
  }
  else
  {
    LogMsg(StringFormat("Order send failed: retcode=%d desc=%s", trade.ResultRetcode(), trade.ResultRetcodeDescription()));
    return false;
  }
}

void SendAckToBackend(const string clientOrderId, const string signalId, const long mt5Ticket, const string status, const string details)
{
  string url = BackendURL + "/api/v1/ack";
  string headers = "Content-Type: application/json\r\n";
  if(StringLen(ApiKey) > 0) headers += "X-API-KEY: " + ApiKey + "\r\n";

  string body = StringFormat("{\"client_order_id\":\"%s\",\"signal_id\":\"%s\",\"mt5_ticket\":%d,\"status\":\"%s\",\"details\":\"%s\"}",
                            clientOrderId, signalId, mt5Ticket, status, details);

  // convert body to uchar[]
  uchar data[];
  int blen = StringLen(body);
  ArrayResize(data, blen);
  for(int i=0;i<blen;i++) data[i] = (uchar)StringGetCharacter(body, i);

  string resp;
  int statusCode = HttpPost(url, headers, data, resp);
  if(statusCode <= 0)
  {
    LogMsg("Ack POST failed (http code=" + IntegerToString(statusCode) + "). body=" + resp);
    return;
  }
  if(statusCode != 200 && statusCode != 201)
  {
    LogMsg("Ack POST returned non-OK status " + IntegerToString(statusCode) + " body=" + resp);
  }
  else
  {
    LogMsg("Ack posted successfully for client_order_id=" + clientOrderId);
  }
}

// --- Utility functions ---
string ArrayToString(const string &arr[])
{
   string out = "";
   for(int i = 0; i < ArraySize(arr); i++)
   {
      if(i > 0)
         out += ",";

      out += arr[i];   // <-- correct concatenation
   }
   return out;
}
string ToLowerString(const string s)
{
   string out = "";
   int len = StringLen(s);

   for(int i = 0; i < len; i++)
   {
      char c = (char)StringGetCharacter(s, i);
      c = MyCharToLower(c);
      out += c;                      // build a new string
   }
   return out;
}

char MyCharToLower(char c)
{
  if(c >= 'A' && c <= 'Z') return (char)(c + 32);
  return c;
}

// ---------------- HMAC-SHA256 implementation (pure MQL5) ----------------

// rotate right
uint ROR(uint x, int r) { return ((x >> r) | (x << (32 - r))); }

uint SHA256_Ch(uint x, uint y, uint z) { return (x & y) ^ (~x & z); }
uint SHA256_Maj(uint x, uint y, uint z) { return (x & y) ^ (x & z) ^ (y & z); }
uint SHA256_Sigma0(uint x) { return ROR(x,2) ^ ROR(x,13) ^ ROR(x,22); }
uint SHA256_Sigma1(uint x) { return ROR(x,6) ^ ROR(x,11) ^ ROR(x,25); }
uint SHA256_sigma0(uint x) { return ROR(x,7) ^ ROR(x,18) ^ (x >> 3); }
uint SHA256_sigma1(uint x) { return ROR(x,17) ^ ROR(x,19) ^ (x >> 10); }

void UInt32ToBytes(uint v, uchar &out[], int off)
{
  out[off] = (uchar)((v >> 24) & 0xFF);
  out[off+1] = (uchar)((v >> 16) & 0xFF);
  out[off+2] = (uchar)((v >> 8) & 0xFF);
  out[off+3] = (uchar)(v & 0xFF);
}

uint BytesToUInt32(const uchar &b[], int off)
{
  uint v = ((uint)b[off] << 24) | ((uint)b[off+1] << 16) | ((uint)b[off+2] << 8) | (uint)b[off+3];
  return v;
}

void SHA256_Core(const uchar &msg[], int msgLen, uchar &out32[])
{
  int newLen = msgLen + 1 + 8;
  int rem = newLen % 64;
  if(rem != 0) newLen += 64 - rem;
  uchar M[];
  ArrayResize(M, newLen);
  for(int i=0;i<msgLen;i++) M[i] = msg[i];
  M[msgLen] = 0x80;
  long bitLen = (long)msgLen * 8;
  for(int i=0;i<8;i++) M[newLen - 1 - i] = (uchar)((bitLen >> (8*i)) & 0xFF);

  uint H[] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
  uint K[] = {0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
              0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
              0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
              0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
              0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
              0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
              0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
              0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};

  int chunks = ArraySize(M)/64;
  for(int i=0;i<chunks;i++)
  {
    uint W[64];
    for(int t=0;t<16;t++) W[t] = BytesToUInt32(M, i*64 + t*4);
    for(int t=16;t<64;t++) W[t] = SHA256_sigma1(W[t-2]) + W[t-7] + SHA256_sigma0(W[t-15]) + W[t-16];
    uint a=H[0], b=H[1], c=H[2], d=H[3], e=H[4], f=H[5], g=H[6], h=H[7];
    for(int t=0;t<64;t++)
    {
      uint T1 = h + SHA256_Sigma1(e) + SHA256_Ch(e,f,g) + K[t] + W[t];
      uint T2 = SHA256_Sigma0(a) + SHA256_Maj(a,b,c);
      h = g; g = f; f = e; e = d + T1; d = c; c = b; b = a; a = T1 + T2;
    }
    H[0] += a; H[1] += b; H[2] += c; H[3] += d; H[4] += e; H[5] += f; H[6] += g; H[7] += h;
  }

  ArrayResize(out32, 32);
  for(int i=0;i<8;i++) UInt32ToBytes(H[i], out32, i*4);
}

string BytesToHexLower(const uchar &arr[])
{
  string out = "";
  for(int i=0;i<ArraySize(arr);++i)
  {
    int v = (int)arr[i];
    string hi = IntegerToString((v >> 4) & 0xF, 16);
    if(StringLen(hi) == 1) hi = "0" + hi;
    string lo = IntegerToString(v & 0xF, 16);
    if(StringLen(lo) == 1) lo = "0" + lo;
    out = out + StringToLower(hi) + StringToLower(lo);
  }
  return out;
}

void HMAC_SHA256(const string key, const uchar &data[], uchar &out32[])
{
  uchar keyb[]; StringToCharArray(key, keyb);
  int blockSize = 64;
  uchar K0[]; ArrayResize(K0, blockSize);
  for(int i=0;i<blockSize;i++) K0[i] = 0;
  int klen = ArraySize(keyb);
  if(klen > blockSize)
  {
    uchar hashed[]; SHA256_Core(keyb, klen, hashed);
    for(int i=0;i<32 && i<blockSize;i++) K0[i] = hashed[i];
  }
  else
  {
    for(int i=0;i<klen;i++) K0[i] = keyb[i];
  }
  uchar o_key_pad[]; uchar i_key_pad[]; ArrayResize(o_key_pad, blockSize); ArrayResize(i_key_pad, blockSize);
  for(int i=0;i<blockSize;i++) { o_key_pad[i] = K0[i] ^ 0x5c; i_key_pad[i] = K0[i] ^ 0x36; }

  int innerLen = blockSize + ArraySize(data);
  uchar inner[]; ArrayResize(inner, innerLen);
  for(int i=0;i<blockSize;i++) inner[i] = i_key_pad[i];
  for(int i=0;i<ArraySize(data);i++) inner[blockSize + i] = data[i];
  uchar innerHash[]; SHA256_Core(inner, innerLen, innerHash);

  int outerLen = blockSize + 32;
  uchar outer[]; ArrayResize(outer, outerLen);
  for(int i=0;i<blockSize;i++) outer[i] = o_key_pad[i];
  for(int i=0;i<32;i++) outer[blockSize + i] = innerHash[i];
  uchar finalHash[]; SHA256_Core(outer, outerLen, finalHash);

  ArrayResize(out32, ArraySize(finalHash));
  for(int i=0;i<ArraySize(finalHash); ++i) out32[i] = finalHash[i];
}

string HMAC_SHA256_Hex(const string key, const string msg)
{
  uchar data[]; StringToCharArray(msg, data);
  uchar out32[]; HMAC_SHA256(key, data, out32);
  string hex = BytesToHexLower(out32);
  return hex;
}

// --- EA lifecycle ---
int OnInit()
{
  LogMsg("Initializing CopyTraderEA v1.1");
  LoadExecutedIds();
  EventSetTimer(PollIntervalSeconds);
  return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
  EventKillTimer();
}

void OnTimer()
{
  PollBackend();
}

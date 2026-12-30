{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpIdeServer;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, SyncObjs, fphttpserver, httpdefs, fpjson, jsonparser,
  Process,
  LazIDEIntf, LazLogger, PackageIntf,
  McpIdeListeners, McpIdeState, McpReviewFlow;

type
  { Re-publishes Address so callers can bind to 127.0.0.1 }
  TMcpHttpServer = class(TFPHttpServer)
  published
    property Address;
  end;

  TMcpServerThread = class(TThread)
  private
    FServer : TMcpHttpServer;
    FToken  : string;
    FPort   : Word;
    FAddress : string;    { the IPv4 address it listens on }
    FStopping : Boolean;  { StopServer was called }
    procedure HandleRequest(Sender: TObject;
                            var ARequest  : TFPHTTPConnectionRequest;
                            var AResponse : TFPHTTPConnectionResponse);
    procedure HandleRequestBody(Sender: TObject;
                            var ARequest  : TFPHTTPConnectionRequest;
                            var AResponse : TFPHTTPConnectionResponse);
    { AClientId: the caller's identity (McpDebugLease).  ANewSession is set
      by initialize to the session id to return in Mcp-Session-Id. }
    function  HandleRPC(const Body, AClientId: string; out ANewSession: string): string;
    function  HandleInitialize(ID: TJSONData; Params: TJSONObject;
                               out ANewSession: string): string;
    procedure HandleCancelled(Params: TJSONObject; const AClientId: string);
    function  HandlePing(ID: TJSONData): string;
    function  HandleToolsList(ID: TJSONData): string;
    function  HandleToolsCall(ID: TJSONData; Params: TJSONObject;
                              const AClientId: string): string;
    { HandleToolsCall without the log; AToolErr and AToolText: what the tool said }
    function  HandleToolsCallCore(ID: TJSONData; Params: TJSONObject;
                                  const AClientId: string; out AToolErr: Boolean;
                                  out AToolText: string): string;
    { The open project's folder, '' when there is none }
    function  ActiveProjectDir(const AClientId: string): string;
    { Run a tool on the IDE main thread; safe to call from any request thread. }
    function  CallOnMain(const AToolName: string; AParams: TJSONObject;
                         const AClientId: string; out AErr: Boolean): string;
    function  CallOnMain(const AToolName: string; AParams: TJSONObject;
                         const AClientId: string; out AErr: Boolean;
                         out AImages: TStringArray): string;
    function  HandleResourcesList(ID: TJSONData): string;
    function  HandleResourcesRead(ID: TJSONData; Params: TJSONObject): string;
    function  HandleResourcesTemplatesList(ID: TJSONData): string;
    function  HandleCompletionComplete(ID: TJSONData; Params: TJSONObject): string;
    function  HandlePromptsList(ID: TJSONData): string;
    function  HandlePromptsGet(ID: TJSONData; Params: TJSONObject): string;
    function  RPCResult(ID: TJSONData; ResultObj: TJSONObject): string;
    function  RPCError(ID: TJSONData; ErrCode: Integer;
                       const Msg: string): string;
    procedure HandleAllowConnect(Sender: TObject; ASocket: LongInt;
                                 var Allow: Boolean);

  protected
    procedure Execute; override;
  public
    constructor Create(const AToken: string; APort: Word; const AAddress: string);
    destructor  Destroy; override;
    procedure StopServer;
    property Token : string read FToken;
    property Port  : Word   read FPort;
    property Address : string read FAddress;
    property Stopping : Boolean read FStopping;
  end;

var
  McpServerThread : TMcpServerThread = nil;

procedure InitializeMcpServer;
procedure FinalizeMcpServer;
procedure RegisterIDECloseHook;
function  IsServerRunning : Boolean;
function  GetServerPort   : Word;
{ The host to put in the URL of the running server: where a client on this machine
  reaches it (a server on 0.0.0.0 answers on the loopback) }
function  GetServerHost   : string;
{ The host for a client on another machine: the listen address, or for 0.0.0.0 this
  machine's address on the network (the loopback when it has none) }
function  GetServerRemoteHost : string;
function  GetServerToken  : string;
function  WriteMcpConfig  : string; // returns temp config file path
{ The config JSON (mcpServers) for a client on another machine, with AToken. }
function  McpClientConfigJSON(const AToken: string): string;
{ A new primary token: the sessions of the old one end, the server restarts with the
  new one, and the files the IDE writes for local clients are rewritten. }
procedure McpRegenerateServerToken;
{ Apply McpSettings.ToolCallLog to mcp-tools.log (ADR-022): on from the next call;
  switching it on writes a start record. }
procedure McpApplyToolLogSetting;
{ The report bundle (ADR-022, Amendment 1): gathers the text, writes a new file in the
  config folder.  Main thread only: it calls the tools that read IDE state. }
function McpWriteReport(out APath, AErr: string): Boolean;

implementation

uses
  {$IFDEF UNIX} BaseUnix, {$ENDIF}
  LazFileUtils, Sockets, ssockets, fphttpclient, StrUtils, Forms,
  IDEExternToolIntf, IDEMsgIntf, McpUtils, McpToolAliases, McpToolContext,
  McpToolHelpers, McpDebugGuard, McpDebugLease, McpExceptionLog,
  McpToolsProject, McpDialogWatch, McpSessionLog, McpRunProgram, McpTokens,
  McpToolLog, McpMessages, McpReport, McpLimitedMode, McpProcess, McpPrompts,
  LCLVersion, DateUtils, McpProgress;

threadvar
  { the token of the request this thread is handling (ADR-021) }
  GAuthTokenId   : string;
  GAuthTokenName : string;
  GAuthBearer    : string;

var
  { one line per finished tool call in the Messages window (ADR-022, Amendment 1) }
  GToolPane : Boolean = False;

type
  { A line for the Messages window, made on an HTTP thread and added on the main one;
    queued, not synchronized, so a busy main thread never holds a call back. }
  TToolPaneLine = class
    Urgency : TMessageLineUrgency;
    Text    : string;
    procedure AddAsync(Data: PtrInt);
  end;

{ QueueAsyncCall fixes the signature; Data is not needed here }
{$PUSH}{$WARN 5024 OFF}
procedure TToolPaneLine.AddAsync(Data: PtrInt);
begin
  try
    McpAddMessage(Urgency, Text);
  finally
    Free;
  end;
end;
{$POP}

procedure QueuePaneLine(const ATool: string; ADurationMs: Int64; ASuccess: Boolean;
  const AError: string);
var
  L : TToolPaneLine;
begin
  L := TToolPaneLine.Create;
  L.Text := McpToolPaneLine(ATool, ADurationMs, ASuccess, AError);
  if ASuccess then L.Urgency := mluProgress else L.Urgency := mluImportant;
  Application.QueueAsyncCall(@L.AddAsync, 0);
end;

function ClientTokenStore: TMcpTokenStore;
begin
  if Assigned(McpSettings) then
    Result := McpSettings.ClientTokens
  else
    Result := nil;
end;

const
  { MCP revisions this server implements, oldest first: the last is the one
    offered to a client asking for any other (MCP lifecycle: version
    negotiation).  2025-06-18 brought the tool titles we send.  2025-11-25 changes
    nothing we use (issue #5): bad arguments were already tool errors (SEP-1303),
    a bad Origin already gets 403, and icons, tasks, elicitation and sampling are
    not offered. }
  McpProtocolVersions : array[0..3] of string =
    ('2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25');



{ ── Low-level socket helpers ────────────────────────────────────────────── }

{ Swap a 16-bit integer between host and network byte order (identical in both
  directions on little-endian x86; avoids using the deprecated ShortHostToNet). }
{ Open and immediately close a TCP connection to 127.0.0.1:APort.
  Used to unblock accept() after StopAccepting(False) sets the flag. }
const
  McpServerVersion = '1.1';

procedure MakeDummyConnect(APort: Word; const AHost: string);
var
  S    : LongInt;
  Addr : TInetSockAddr;
begin
  S := fpSocket(AF_INET, SOCK_STREAM, 0);
  if S < 0 then Exit;
  Addr := Default(TInetSockAddr);
  Addr.sin_family := AF_INET;
  Addr.sin_port   := Swap16(APort); // host → network
  Addr.sin_addr   := StrToNetAddr(AHost);
  fpConnect(S, @Addr, SizeOf(Addr));
  CloseSocket(S);
end;

{$IFDEF MSWINDOWS}
function SetHandleInformation(hObject: PtrUInt; dwMask, dwFlags: DWord): LongBool;
  stdcall; external 'kernel32' name 'SetHandleInformation';
{$ENDIF}

{ Stop child processes (the debuggee, fpc, lazbuild …) from inheriting a socket.
  An inherited copy keeps the TCP connection open after the server closes its
  own handle, so the client never sees FIN, reuses the connection for its next
  request, and waits forever for a reply nobody will send. }
procedure MakeSocketNonInheritable(ASocket: LongInt);
const
  {$IFDEF MSWINDOWS}
  HANDLE_FLAG_INHERIT = 1;
  {$ENDIF}
  {$IFDEF UNIX}
  FD_CLOEXEC_FLAG     = 1;  { FD_CLOEXEC; 1 on Linux and the BSDs, but only the
                              BSD RTL declares it }
  {$ENDIF}
begin
  if ASocket < 0 then Exit;
  {$IFDEF MSWINDOWS}
  SetHandleInformation(PtrUInt(ASocket), HANDLE_FLAG_INHERIT, 0);
  {$ENDIF}
  {$IFDEF UNIX}
  FpFcntl(ASocket, F_SETFD, FD_CLOEXEC_FLAG);
  {$ENDIF}
end;

{ ── Ping check ───────────────────────────────────────────────────────────── }

function PingServer(APort: Word; const AToken: string): Boolean;
var
  Http    : TFPHTTPClient;
  ReqBody : TStringStream;
  RespBuf : TStringStream;
begin
  Result  := False;
  Http    := TFPHTTPClient.Create(nil);
  ReqBody := TStringStream.Create('{"jsonrpc":"2.0","id":0,"method":"ping"}');
  RespBuf := TStringStream.Create('');
  try
    Http.IOTimeout := 2000;
    Http.AddHeader('Authorization', 'Bearer ' + AToken);
    Http.AddHeader('Content-Type',  'application/json');
    Http.RequestBody := ReqBody;
    try
      Http.Post(Format('http://127.0.0.1:%d/mcp', [APort]), RespBuf);
      Result := Http.ResponseStatusCode = 200;
    except
      Result := False;
    end;
  finally
    ReqBody.Free;
    RespBuf.Free;
    Http.Free;
  end;
end;

{ ── TMcpServerThread ─────────────────────────────────────────────────────── }

constructor TMcpServerThread.Create(const AToken: string; APort: Word;
  const AAddress: string);
begin
  inherited Create(True); // start suspended
  FToken := AToken;
  FPort  := APort;
  FAddress := AAddress;
  FServer := TMcpHttpServer.Create(nil);
  FServer.Address   := AAddress;
  FServer.Port      := APort;
  FServer.Threaded  := True;   { each connection gets its own thread — required for blocking tools }  FServer.OnRequest := @HandleRequest;
  FServer.OnAllowConnect := @HandleAllowConnect;
  FServer.QueueSize := 5;
end;

destructor TMcpServerThread.Destroy;
begin
  FServer.Free;
  inherited Destroy;
end;

procedure TMcpServerThread.Execute;
begin
  try
    FServer.Active := True; // blocks until StopAccepting is called
  except
    on E: Exception do
      DebugLn('[MCP Server] Server thread error: ' + E.Message);
  end;
  DebugLn('[MCP Server] Server thread exiting.');
end;

procedure TMcpServerThread.StopServer;
begin
  FStopping := True;
  if FServer.Active then
    FServer.Active := False; // calls StopAccepting(False)
  MakeDummyConnect(FPort, McpClientHost(FAddress));   // unblocks the blocking accept()
end;

{ ── HTTP request handler ─────────────────────────────────────────────────── }

{ Value of cookie AName in a "a=1; b=2" Cookie header (fphttpserver does not
  fill CookieFields). }
function CookieValue(const AHeader, AName: string): string;
var
  Part : string;
  Parts : TStringArray;
  S     : string;
begin
  Result := '';
  Parts  := AHeader.Split([';']);
  for Part in Parts do
  begin
    S := Trim(Part);
    if SameText(Copy(S, 1, Length(AName) + 1), AName + '=') then
      Exit(Copy(S, Length(AName) + 2, MaxInt));
  end;
end;

{ Runs on the server thread right after accept().  The listening socket is
  not reachable before the first connection, so it is fixed up here too. }
procedure TMcpServerThread.HandleAllowConnect(Sender: TObject;
  ASocket: LongInt; var Allow: Boolean);
begin
  if Sender is TSocketServer then
    MakeSocketNonInheritable(TSocketServer(Sender).Socket);
  MakeSocketNonInheritable(ASocket);
  Allow := True;
end;

{ The "method" of a JSON-RPC request body, '' if there is none }
function JsonRpcMethod(const Body: string): string;
var
  Data : TJSONData;
begin
  Result := '';
  try
    Data := GetJSON(Body);
  except
    Exit;
  end;
  try
    if Data is TJSONObject then
      Result := TJSONObject(Data).Get('method', '');
  finally
    Data.Free;
  end;
end;

{ the HTTP server's request event: the signature is fixed, Sender is not needed }
{$PUSH}{$WARN 5024 OFF}
{ Every connection has its own thread, and FPC does not free a managed thread
  variable when its thread ends: the last request's token strings stayed behind
  as a leak report (heaptrc) at the IDE's exit.  Clear them when the request is
  done. }
procedure TMcpServerThread.HandleRequest(Sender: TObject;
  var ARequest  : TFPHTTPConnectionRequest;
  var AResponse : TFPHTTPConnectionResponse);
begin
  try
    HandleRequestBody(Sender, ARequest, AResponse);
  finally
    GAuthTokenId   := '';
    GAuthTokenName := '';
    GAuthBearer    := '';
  end;
end;

procedure TMcpServerThread.HandleRequestBody(Sender: TObject;
  var ARequest  : TFPHTTPConnectionRequest;
  var AResponse : TFPHTTPConnectionResponse);
var
  ResponseBody : string;
  ClientId     : string;
  NewSession   : string;
begin
  { fphttpserver (FPC 3.2.2) serves exactly one request per connection and then
    closes the socket.  Say so, otherwise HTTP/1.1 clients keep the connection
    alive and send their next request into a socket nobody reads any more. }
  AResponse.SetCustomHeader('Connection', 'close');

  // POST /mcp, plus DELETE /mcp to end a session
  if (ARequest.Method <> 'POST') and (ARequest.Method <> 'DELETE') then
  begin
    AResponse.Code := 405;
    AResponse.SetCustomHeader('Allow', 'POST, DELETE');
    Exit;
  end;
  if ARequest.PathInfo <> '/mcp' then
  begin
    AResponse.Code := 404;
    Exit;
  end;
  // DNS-rebinding guard: reject browser-origin requests
  if ARequest.GetCustomHeader('Origin') <> '' then
  begin
    AResponse.Code := 403;
    Exit;
  end;
  // Bearer-token auth: the primary token, or one of the named ones (ADR-021)
  if not McpAuthorize(ARequest.Authorization, FToken, ClientTokenStore,
           GAuthTokenId, GAuthTokenName) then
  begin
    AResponse.Code := 401;
    AResponse.SetCustomHeader('WWW-Authenticate', 'Bearer realm="lazarus-mcp"');
    Exit;
  end;
  GAuthBearer := Copy(ARequest.Authorization, 8, MaxInt);

  { Who is calling (ADR-012): the Mcp-Session-Id we handed out, else our
    cookie.  Without either the caller is 'anonymous'; offer it a cookie so
    cookie-aware clients (curl -b/-c) get an identity of their own. }
  ClientId := ARequest.GetCustomHeader('Mcp-Session-Id');
  { A session id we never handed out, or handed out before the IDE last
    restarted (ide_rebuild): 404, as the spec says, so the client starts a new
    session with initialize and fetches tools/list again; a rebuild may have
    changed the tools.  The cookie identity of simple clients stays as it is. }
  if (ClientId <> '') and
     (not McpSessionKnown(ClientId) or
      { a session belongs to the token it was started with (ADR-021) }
      (McpSessionTokenId(ClientId) <> GAuthTokenId)) and
     ((ARequest.Method = 'DELETE') or
      (JsonRpcMethod(ARequest.Content) <> 'initialize')) then
  begin
    McpLogSession(Format('404 %s with unknown session %s (method %s, agent "%s", ' +
      'MCP-Protocol-Version "%s")',
      [ARequest.Method, McpShortId(ClientId), JsonRpcMethod(ARequest.Content),
       ARequest.UserAgent, ARequest.GetCustomHeader('MCP-Protocol-Version')]));
    AResponse.Code        := 404;
    AResponse.ContentType := 'application/json';
    AResponse.Content     :=
      '{"jsonrpc":"2.0","id":null,"error":{"code":-32001,' +
      '"message":"Session not found; send initialize to start a new one"}}';
    Exit;
  end;
  if ClientId = '' then
    ClientId := CookieValue(ARequest.Cookie, 'mcp_session');

  if ARequest.Method = 'DELETE' then
  begin
    McpLogSession('DELETE session ' + McpShortId(ClientId));
    McpForgetSession(ClientId);
    AResponse.Code := 200;
    Exit;
  end;

  if ClientId = '' then
  begin
    ClientId := ANONYMOUS_CLIENT;
    AResponse.SetCustomHeader('Set-Cookie', 'mcp_session=' + McpNewSessionId +
      '; Path=/mcp; HttpOnly; SameSite=Strict');
  end;

  McpStreamPrepare(AResponse, Pos('text/event-stream', LowerCase(ARequest.Accept)) > 0);
  try
    ResponseBody := HandleRPC(ARequest.Content, ClientId, NewSession);
    { a call that ran long was answered as a stream, the result as its last event (ADR-036) }
    if McpStreamDone then Exit;
    if NewSession <> '' then
    begin
      AResponse.SetCustomHeader('Mcp-Session-Id', NewSession);
      AResponse.SetCustomHeader('Set-Cookie', 'mcp_session=' + NewSession +
        '; Path=/mcp; HttpOnly; SameSite=Strict');
    end;
  except
    on E: Exception do
    begin
      AResponse.Code        := 200;
      AResponse.ContentType := 'application/json';
      AResponse.Content     :=
        '{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":' +
        '"Internal error: ' + StringReplace(E.Message, '"', '\"', [rfReplaceAll]) + '"}}';
      Exit;
    end;
  end;

  if ResponseBody = '' then
    // MCP notification (no id field) — respond 202, no body
    AResponse.Code := 202
  else
  begin
    AResponse.Code        := 200;
    AResponse.ContentType := 'application/json';
    AResponse.Content     := ResponseBody;
  end;
end;
{$POP}

{ ── JSON-RPC dispatch ─────────────────────────────────────────────────────── }

function TMcpServerThread.HandleRPC(const Body, AClientId: string;
  out ANewSession: string): string;
var
  Data   : TJSONData;
  Req    : TJSONObject;
  Method : string;
  ID     : TJSONData;
  Params : TJSONObject;
  Meta   : TJSONObject;
  PToken : TJSONData;
begin
  Result := '';
  ANewSession := '';
  try
    Data := GetJSON(Body);
  except
    on E: Exception do
      Exit('{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}');
  end;

  try
    if not (Data is TJSONObject) then
      Exit('{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Not an object"}}');
    Req    := TJSONObject(Data);
    ID     := Req.Find('id');
    Params := TJSONObject(Req.Find('params'));

    Method := Req.Get('method', '');

    { the client gave up on a call (ADR-036); answered with 202 like every notification }
    if (Method = 'notifications/cancelled') and Assigned(Params) then
    begin
      HandleCancelled(Params, AClientId);
      Exit('');
    end;

    // Notification: no id field; respond 202 (caller uses empty body)
    if not Assigned(ID) then
    begin
      Result := ''; // 202 Accepted
      Exit;
    end;

    case Method of
      'initialize':
        Result := HandleInitialize(ID, Params, ANewSession);
      'ping':
        Result := HandlePing(ID);
      'tools/list':
        Result := HandleToolsList(ID);
      'tools/call':
      begin
        InterLockedIncrement(GMcpToolCallsActive);  { lets IDE modals be auto-answered }
        try
          if Assigned(Params) then
          begin
            Meta := TJSONObject(Params.Find('_meta', jtObject));
            if Assigned(Meta) then PToken := Meta.Find('progressToken') else PToken := nil;
            McpCallBegin(AClientId, ID.AsJSON, Params.Get('name', ''), PToken);
          end;
          try
            Result := HandleToolsCall(ID, Params, AClientId);
            { a long call answers as a stream: the result is its last event }
            if McpCallStreamResult(Result) then Result := '';
          finally
            McpCallEnd;
          end;
        finally
          InterLockedDecrement(GMcpToolCallsActive);
        end;
      end;
      'resources/list':
        Result := HandleResourcesList(ID);
      'resources/read':
        Result := HandleResourcesRead(ID, Params);
      'resources/templates/list':
        Result := HandleResourcesTemplatesList(ID);
      'completion/complete':
        Result := HandleCompletionComplete(ID, Params);
      'prompts/list':
        Result := HandlePromptsList(ID);
      'prompts/get':
        Result := HandlePromptsGet(ID, Params);
    else
      Result := RPCError(ID, -32601, 'Method not found');
    end;
  finally
    Data.Free;
  end;
end;

{ ── JSON-RPC helpers ─────────────────────────────────────────────────────── }

function TMcpServerThread.RPCResult(ID: TJSONData;
  ResultObj: TJSONObject): string;
var
  Resp : TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.Add('jsonrpc', '2.0');
    Resp.Add('id',     ID.Clone);
    Resp.Add('result', ResultObj); // takes ownership
    Result := Resp.AsJSON;          // compact: a third smaller than FormatJSON (ADR-029)
  finally
    Resp.Free;
  end;
end;

function TMcpServerThread.RPCError(ID: TJSONData; ErrCode: Integer;
  const Msg: string): string;
var
  Resp : TJSONObject;
  Err  : TJSONObject;
begin
  Resp := TJSONObject.Create;
  Err  := TJSONObject.Create;
  try
    Err.Add('code',    ErrCode);
    Err.Add('message', Msg);
    Resp.Add('jsonrpc', '2.0');
    if Assigned(ID) then
      Resp.Add('id', ID.Clone)
    else
      Resp.Add('id', TJSONNull.Create);
    Resp.Add('error', Err); // takes ownership of Err
    Result := Resp.AsJSON;
  finally
    Resp.Free;
  end;
end;

{ ── MCP method handlers ──────────────────────────────────────────────────── }

type
  { One main-thread call.  Every request thread uses its own instance, so
    concurrent requests never share input or output fields. }
  TMcpMainCall = class
    ToolName : string;
    Ctx      : TMcpToolCall;
    LogMsg   : string;
    Server   : TMcpServerThread;
    Done     : TEvent;      { set when Run finished; only for queued calls }
    Finished : Boolean;     { guarded by GCallLock }
    Abandoned: Boolean;     { the waiting thread gave up: Run frees the call }
    Cx       : TMcpMainCancel;   { the client's cancel, relayed to the main thread (ADR-036) }
    destructor Destroy; override;
    procedure RunQueued;    { main thread: Run, then hand over or free }
    procedure FinishRun;    { the call has its answer: wake the waiting thread, or free the call }
    procedure RunAsync(Data: PtrInt);       { RunQueued as an async call }
    procedure LogAndFreeAsync(Data: PtrInt);
    procedure LogAndFree;   { main thread, queued: Log, then free this call }
    procedure Run;   { main thread }
    procedure Log;   { main thread }
  end;

var
  GCallLock : TCriticalSection;
  GMainDepth   : Integer = 0;   { tool calls running on the main thread, nested ones included }
  GMainRunning : string  = '';  { the innermost one }

destructor TMcpMainCall.Destroy;
begin
  Done.Free;
  inherited Destroy;
end;

procedure TMcpMainCall.LogAndFree;
begin
  try
    Log;
  finally
    Free;
  end;
end;

{ QueueAsyncCall fixes the signature of these two; Data is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpMainCall.LogAndFreeAsync(Data: PtrInt);
begin
  LogAndFree;
end;

procedure TMcpMainCall.RunAsync(Data: PtrInt);
begin
  RunQueued;
end;
{$POP}

{ What may run while the main thread is inside another call: what only reads, what answers a dialog
  (the dialog is why the IDE is waiting), what stops a debug session, and the test hooks. }
function NestedAllowed(const AToolName: string): Boolean;
begin
  Result := McpToolIsReadOnly(AToolName) or
            (AToolName = 'ide_answer_dialog') or (AToolName = 'debug_stop') or
            (Copy(AToolName, 1, 7) = '__test_');
end;

procedure TMcpMainCall.RunQueued;
var
  Outer   : string;
  OuterCx : PMcpMainCancel;
begin
  { Main thread only.  An IDE call that pumps messages (a build, a run, a dialog)
    runs the next queued call inside itself; that shows here as a depth above 0. }
  Outer := GMainRunning;
  if GMainDepth > 0 then
  begin
    McpLogSession(Format('nested: %s started inside %s (depth %d)',
                         [ToolName, Outer, GMainDepth + 1]));
    { A tool that changes things does not run in the middle of another: the IDE is inside a build,
      a run or a dialog, and an edit, a save or a second build there lands on half-finished state. }
    if not NestedAllowed(ToolName) then
    begin
      Ctx.Error  := True;
      Ctx.Result := Format('%s was not run: the IDE is busy inside %s (it handles other calls ' +
        'while it builds, runs or waits for a dialog), and a tool that changes things must not ' +
        'run in the middle of it. Call it again when %s has finished. Read-only tools, ' +
        'ide_answer_dialog and debug_stop are served meanwhile.', [ToolName, Outer, Outer]);
      McpLogSession('refused: ' + ToolName + ' inside ' + Outer);
      FinishRun;
      Exit;
    end;
  end;
  Inc(GMainDepth);
  GMainRunning := ToolName;
  OuterCx := GMcpMainCancel;
  GMcpMainCancel := @Cx;
  try
    try
      McpEnsureDialogWatch;
      Run;
    finally
      Dec(GMainDepth);
      GMainRunning := Outer;
      GMcpMainCancel := OuterCx;
    end;
  except
    { whatever goes wrong, the thread waiting for this call must get its answer:
      an exception leaving here would end in the IDE's event loop and leave it
      waiting for ever, with the debug lease held (seen on Linux, 2026-10-18) }
    on E: Exception do
    begin
      McpLogSession('main: ' + ToolName + ' raised ' + E.ClassName + ': ' + E.Message);
      Ctx.Error  := True;
      Ctx.Result := E.Message;
    end;
  end;
  FinishRun;
end;

procedure TMcpMainCall.FinishRun;
var
  Release : Boolean;
begin
  GCallLock.Enter;
  try
    Finished := True;
    Release  := Abandoned;
    if not Abandoned then Done.SetEvent;
  finally
    GCallLock.Leave;
  end;
  if Release then Free;   { nobody waits for this result any more }
end;

{ The project mcp-tools.log names (ADR-022); the IDE's state may only be read here. }
procedure NoteProjectForLog;
begin
  if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) then
    McpToolLogSetProject(ExtractFileName(LazarusIDE.ActiveProject.ProjectInfoFile))
  else
    McpToolLogSetProject('');
end;

procedure TMcpMainCall.Run;
var
  Handled : Boolean;
begin
  NoteProjectForLog;
  McpNoteToolCall(ToolName);
  { No project: the IDE shows its modal Project Wizard, and so only the
    wizard's own actions (new, open, open recent) are served. }
  if McpToolNeedsProject(ToolName) and Assigned(LazarusIDE) and
     (LazarusIDE.ActiveProject = nil) then
  begin
    Ctx.Error  := True;
    Ctx.Result := ToolName + ' is not available: no project is open, and the IDE ' +
                  'shows its Project Wizard. Like the wizard, only project_open and ' +
                  'project_create work now; use one of them first.';
    Exit;
  end;
  { files an agent wrote with its own tools: reloaded now, so this call sees them
    and the IDE does not ask the user later (ADR-011) }
  McpReloadChangedFiles;
  { a package whose .lpk changed on disk (branch switch, rebase): the IDE's copy is stale
    until its window gets the focus, and a rebuild would write from the stale copy }
  McpReloadChangedPackages;
  try
    McpDispatch(ToolName, Ctx, Handled);
    if not Handled then
    begin
      Ctx.Error  := True;
      Ctx.Result := 'Unknown tool: ' + ToolName;
    end;
    { a file the agent wrote while the IDE held unsaved edits in it (ADR-025) }
    if GMcpReviewNotice <> '' then
    begin
      Ctx.Result := Ctx.Result + LineEnding + LineEnding + 'Note: ' + GMcpReviewNotice;
      GMcpReviewNotice := '';
    end;
  except
    on E: Exception do
    begin
      Ctx.Error  := True;
      Ctx.Result := E.Message;
      { A bare "Access violation" says nothing about where: keep the stack in
        the session log, and give the caller its top frames (the code that
        faulted is IDE code or ours, never something the caller can fix) }
      if E is EAccessViolation then
      begin
        McpLogSession(ToolName + ' raised ' + E.ClassName + ': ' + E.Message +
                      LineEnding + McpExceptionTrace);
        Ctx.Result := E.Message + ' in ' + ToolName + '; stack: ' +
                      StringReplace(Trim(McpExceptionTrace), LineEnding, ' <- ',
                                    [rfReplaceAll]);
      end;
    end;
  end;
  NoteProjectForLog;   { after project_open or project_close, the new one }
  { Calls from a client can follow each other without the IDE going idle in
    between, but the IDE finishes some work on idle: for a component added
    to a form (PropHookPersistentAdded) it keeps the designer and completes
    the unit in TMainIDE.HandleApplicationIdle.  Closing that form first left
    a dangling designer there, and an access violation on every idle after.
    So the IDE gets its idle now, as after a user's action.
    Not once the call stopped the server: a restart the IDE wants then runs
    in that idle, and its close hook waits for this request's thread, which
    waits for this call (package_uninstall deadlocked so, 2026-10-15). }
  if Assigned(Server) and Server.Stopping then Exit;
  try
    Application.Idle(False);
  except
    { logged for ide_get_exceptions, without the dialog that would block
      this call; the call's own result stands }
    on E: Exception do McpLogException(E);
  end;
end;

procedure TMcpMainCall.Log;
begin
  if Assigned(IDEMessagesWindow) then
    McpAddMessage(mluProgress, LogMsg);
end;

const
  { tools that start a build, a run or a project switch }
  DialogSensitiveTools : array[0..4] of string =
    ('project_build', 'project_run', 'project_create', 'project_open', 'package_compile_ide');
  DialogGraceMs = 2000;   { a dialog open this long while a call waits is a block }

function TMcpServerThread.CallOnMain(const AToolName: string;
  AParams: TJSONObject; const AClientId: string; out AErr: Boolean): string;
var
  Images : TStringArray;
begin
  Result := CallOnMain(AToolName, AParams, AClientId, AErr, Images);
end;

function DialogMessage(ADialogs: TJSONArray; const ATool: string;
  AStarted: Boolean): string;
begin
  Result := 'The IDE is waiting for an answer in a dialog: ' + McpDescribeDialogs(ADialogs) +
    '. Ask the user to close or answer it; nothing can be done from here';
  if AStarted then
    Result := Result + ' (' + ATool + ' is pending and may complete when it is closed)'
  else
    Result := 'Not started: ' + Result + ' (' + ATool + ' was not run)';
  Result := Result + '.';
end;

function TMcpServerThread.CallOnMain(const AToolName: string;
  AParams: TJSONObject; const AClientId: string; out AErr: Boolean;
  out AImages: TStringArray): string;
var
  Call : TMcpMainCall;
  Dialogs : TJSONArray;
  DialogMs: Integer;
  WaitedMs: Integer;
  Abandon : Boolean;
begin
  Abandon := False;
  Call := TMcpMainCall.Create;
  try
    Call.ToolName            := AToolName;
    Call.Ctx.Params          := AParams;
    Call.Ctx.Result          := '';
    Call.Ctx.Error           := False;
    Call.Ctx.ClientId        := AClientId;
    Call.Ctx.StopServer      := @Self.StopServer;
    Call.Server              := Self;
    AErr := False;
    AImages := nil;
    { a call that starts long work waits behind a dialog nobody can answer }
    if AnsiIndexStr(AToolName, DialogSensitiveTools) >= 0 then
    begin
      Dialogs := McpOpenDialogs;
      try
        if Dialogs.Count > 0 then
        begin
          AErr := True;
          Result := DialogMessage(Dialogs, AToolName, False);
          Exit;
        end;
      finally
        Dialogs.Free;
      end;
    end;
    Call.Done := TEvent.Create(nil, True, False, '');
    { Not TThread.Queue: that entry carries the id of this thread, and the destructor
      of any TThread object with the same id removes it unrun (RemoveQueuedEvents
      matches on ThreadID).  Thread ids are reused, so on Linux a finished run's or
      feeder's thread object freed after this thread had taken its id made a call
      wait for ever, with the debug lease held (found with gdb, 2026-10-19). }
    Application.QueueAsyncCall(@Call.RunAsync, 0);
    DialogMs := 0;
    WaitedMs := 0;
    while Call.Done.WaitFor(250) <> wrSignaled do
    begin
      Inc(WaitedMs, 250);
      { a cancel reaches a tool that runs on the main thread through this copy }
      if McpCancelPending then InterlockedExchange(Call.Cx.Cancel, 1);
      { a call the main thread does not finish is a hang worth knowing about }
      if (WaitedMs mod 20000) = 0 then
      begin
        GCallLock.Enter;
        try
          McpLogSession(Format('%s from %s has waited %d s for the main thread ' +
            '(finished: %s, abandoned: %s)',
            [AToolName, McpShortId(AClientId), WaitedMs div 1000,
             BoolToStr(Call.Finished, True), BoolToStr(Call.Abandoned, True)]));
        finally
          GCallLock.Leave;
        end;
      end;
      { the main thread is stuck in a modal dialog? }
      Dialogs := McpOpenDialogs;
      try
        if Dialogs.Count > 0 then Inc(DialogMs, 250) else DialogMs := 0;
        if DialogMs < DialogGraceMs then Continue;
        GCallLock.Enter;
        try
          if not Call.Finished then
          begin
            Call.Abandoned := True;
            Abandon := True;
          end;
        finally
          GCallLock.Leave;
        end;
        if Abandon then
        begin
          AErr   := True;
          Result := DialogMessage(Dialogs, AToolName, True);
          Call   := nil;   { Run frees it when the dialog is closed }
          Exit;
        end;
      finally
        Dialogs.Free;
      end;
    end;
    if Call.Cx.Honored <> 0 then McpMarkHonored;   { a main-thread tool stopped for a cancel }
    Result  := Call.Ctx.Result;
    AErr    := Call.Ctx.Error;
    AImages := Call.Ctx.Images;
  finally
    Call.Free;
  end;
end;

type
  { LazarusIDE.AbortBuild, on the main thread: a build pumps messages, so this runs inside it
    (measured, see the "nested:" line of the session log) }
  TAbortBuildCall = class
    procedure RunAsync(Data: PtrInt);
  end;

{ QueueAsyncCall fixes the signature; Data is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TAbortBuildCall.RunAsync(Data: PtrInt);
begin
  try
    if Assigned(LazarusIDE) then LazarusIDE.AbortBuild;
  except
    on E: Exception do McpLogSession('cancel: AbortBuild raised ' + E.ClassName + ': ' + E.Message);
  end;
  Free;
end;
{$POP}

{ What a cancel needs beyond the flag (ADR-036): the IDE's own build has to be told to stop.
  Child processes, waits and searches look at the flag themselves. }
function CancelAction(const ATool: string): Boolean;
begin
  Result := (ATool = 'project_build') or (ATool = 'package_compile');
  if Result then
    Application.QueueAsyncCall(@TAbortBuildCall.Create.RunAsync, 0);
end;

procedure TMcpServerThread.HandleCancelled(Params: TJSONObject; const AClientId: string);
var
  ReqId  : TJSONData;
  Tool   : string;
  Secs   : Integer;
begin
  ReqId := Params.Find('requestId');
  if not Assigned(ReqId) then Exit;
  GMcpCancelAction := @CancelAction;
  case McpCancelCall(AClientId, ReqId.AsJSON, Params.Get('reason', ''), Tool, Secs) of
    cnCancelled:
      McpLogSession(Format('cancel: %s after %d s (%s)',
        [Tool, Secs, Params.Get('reason', 'no reason given')]));
    cnForeign:
      McpLogSession(Format('cancel ignored: %s belongs to another session', [Tool]));
  else
    ;   { unknown or finished: the spec says to ignore it }
  end;
end;

{ Who is calling, for mcp-tools.log }
function LogCaller(const AClientId: string): TMcpLogCaller;
begin
  Result.Client  := Trim(McpSessionClientName(AClientId));
  Result.Token   := McpSessionTokenName(AClientId);
  if Result.Token = '' then Result.Token := GAuthTokenName;
  if AClientId = ANONYMOUS_CLIENT then
    Result.Session := ANONYMOUS_CLIENT
  else
    Result.Session := McpShortId(AClientId);
end;

function TMcpServerThread.HandleInitialize(ID: TJSONData;
  Params: TJSONObject; out ANewSession: string): string;
var
  Res      : TJSONObject;
  Caps     : TJSONObject;
  ToolsCap : TJSONObject;
  SrvInfo  : TJSONObject;
  ClientInfo : TJSONObject;
  ProtoVer   : string;
  Asked      : string;
  AskedNote  : string;
  ClientName : string;
  Call       : TMcpMainCall;
begin
  { The client's revision if we implement it, else our latest: echoing any
    revision claimed features of ones we don't implement }
  ProtoVer := '';
  if Assigned(Params) then
    ProtoVer := Params.Get('protocolVersion', '');
  Asked := ProtoVer;
  if AnsiIndexStr(ProtoVer, McpProtocolVersions) < 0 then
    ProtoVer := McpProtocolVersions[High(McpProtocolVersions)];
  { What it asked for, when that is not what we settled on: a client that asks
    for a newer revision than ours and then behaves by another one's rules
    (sessions, say) can only be told from a plain bug by this }
  AskedNote := McpAskedNote(Asked, ProtoVer);

  { A new MCP session: its id identifies this client from now on (ADR-012) }
  ANewSession := McpNewSessionId;
  ClientName  := '';
  if Assigned(Params) then
  begin
    ClientInfo := TJSONObject(Params.Find('clientInfo'));
    if Assigned(ClientInfo) then
    begin
      ClientName := ClientInfo.Get('name', '?') + ' ' + ClientInfo.Get('version', '');
      Call := TMcpMainCall.Create;
      try
        Call.LogMsg := Format('Client "%s" connected (protocol %s%s, session %s%s).',
          [Trim(ClientName), ProtoVer, AskedNote, Copy(ANewSession, 1, 8),
           IfThen(GAuthTokenName <> '', ', token "' + GAuthTokenName + '"', '')]);
        { queued, not synchronized: initialize must not wait for a busy main
          thread (right after a restart, or in a modal), or a client that
          re-initializes after the 404 times out and gives up }
        Application.QueueAsyncCall(@Call.LogAndFreeAsync, 0);
        Call := nil;
      finally
        Call.Free;
      end;
    end;
  end;
  McpRegisterSession(ANewSession, Trim(ClientName), GAuthTokenId, GAuthTokenName);
  McpLogSession(Format('initialize: client "%s", protocol %s%s, new session %s, token %s',
    [Trim(ClientName), ProtoVer, AskedNote, McpShortId(ANewSession),
     IfThen(GAuthTokenName <> '', '"' + GAuthTokenName + '"', GAuthTokenId)]));
  McpToolLogSession(LogCaller(ANewSession), ProtoVer, Asked);

  ToolsCap := TJSONObject.Create;  // empty tools capability object
  Caps := TJSONObject.Create;
  Caps.Add('tools',     ToolsCap);
  Caps.Add('resources',   TJSONObject.Create);
  Caps.Add('completions', TJSONObject.Create);
  Caps.Add('prompts',     TJSONObject.Create);

  SrvInfo := TJSONObject.Create;
  SrvInfo.Add('name',    'lazarus-ide');
  SrvInfo.Add('version', McpServerVersion);

  Res := TJSONObject.Create;
  Res.Add('protocolVersion', ProtoVer);
  Res.Add('capabilities',   Caps);
  Res.Add('serverInfo',     SrvInfo);
  { the system prompt, for every client: clients add it to the model's
    context (Claude Code to its system prompt); the launcher passes none }
  Res.Add('instructions',   GetSystemPromptText);

  Result := RPCResult(ID, Res); // RPCResult owns Res
end;

function TMcpServerThread.HandlePing(ID: TJSONData): string;
var
  Res : TJSONObject;
begin
  Res := TJSONObject.Create; // empty object {}
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandleToolsList(ID: TJSONData): string;
var
  Tools : TJSONArray;
  Res   : TJSONObject;
begin
  Tools := TJSONArray.Create;
  McpRegisterSchemas(Tools);
  Res := TJSONObject.Create;
  Res.Add('tools', Tools);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandleResourcesList(ID: TJSONData): string;
var
  Resources : TJSONArray;
  Res       : TJSONObject;
begin
  Resources := TJSONArray.Create;
  McpListResources(Resources);
  Res := TJSONObject.Create;
  Res.Add('resources', Resources);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandleResourcesRead(ID: TJSONData;
  Params: TJSONObject): string;
var
  Uri      : string;
  FilePath : string;
  SL       : TStringList;
  Content  : string;
  Contents : TJSONArray;
  Item     : TJSONObject;
  Res      : TJSONObject;
begin
  if not Assigned(Params) then
    Exit(RPCError(ID, -32602, 'Missing params'));
  Uri := Params.Get('uri', '');
  if Uri = '' then
    Exit(RPCError(ID, -32602, 'uri required'));
  if Copy(Uri, 1, 7) = 'file://' then
  begin
    FilePath := Copy(Uri, 8, MaxInt);
    if (FilePath <> '') and (FilePath[1] = '/') then
      FilePath := Copy(FilePath, 2, MaxInt);
    if not FileExists(FilePath) then
      Exit(RPCError(ID, -32002, 'File not found: ' + FilePath));
    SL := TStringList.Create;
    try
      SL.LoadFromFile(FilePath);
      Content := SL.Text;
    finally
      SL.Free;
    end;
  end
  else
  begin
    if not McpReadResource(Uri, Content) then
      Exit(RPCError(ID, -32002, 'Resource not found: ' + Uri));
  end;
  Item := TJSONObject.Create;
  Item.Add('uri',      Uri);
  Item.Add('mimeType', 'text/plain');
  Item.Add('text',     Content);
  Contents := TJSONArray.Create;
  Contents.Add(Item);
  Res := TJSONObject.Create;
  Res.Add('contents', Contents);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandleResourcesTemplatesList(ID: TJSONData): string;
var
  Tmpl      : TJSONObject;
  Templates : TJSONArray;
  Res       : TJSONObject;
begin
  Tmpl := TJSONObject.Create;
  Tmpl.Add('uriTemplate', 'file://{+path}');
  Tmpl.Add('name',        'File');
  Tmpl.Add('description', 'Read any file by absolute path. ' +
    'Windows example: file://C:/path/to/unit.pas');
  Tmpl.Add('mimeType',    'text/plain');
  Templates := TJSONArray.Create;
  Templates.Add(Tmpl);
  Res := TJSONObject.Create;
  Res.Add('resourceTemplates', Templates);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandleCompletionComplete(ID: TJSONData;
  Params: TJSONObject): string;
var
  Ref      : TJSONObject;
  Argument : TJSONObject;
  RefType  : string;
  ArgName  : string;
  ArgValue : string;
  Values   : TJSONArray;
  Comp     : TJSONObject;
  Res      : TJSONObject;
  FilesData: TJSONData;
  FileArr  : TJSONArray;
  FileItem : TJSONData;
  I        : Integer;
  FilePath : string;
  LowerVal : string;
  Text     : string;
  Err      : Boolean;
begin
  if not Assigned(Params) then
    Exit(RPCError(ID, -32602, 'Missing params'));
  Ref      := TJSONObject(Params.Find('ref'));
  Argument := TJSONObject(Params.Find('argument'));
  if not Assigned(Ref) or not Assigned(Argument) then
    Exit(RPCError(ID, -32602, 'ref and argument required'));
  ArgName  := Argument.Get('name', '');
  ArgValue := Argument.Get('value', '');
  RefType  := Ref.Get('type', '');

  Values := TJSONArray.Create;

  if (RefType = 'ref/tool') and
     ((ArgName = 'file') or (ArgName = 'lpk_path') or
      (ArgName = 'lpi_path') or (ArgName = 'path')) then
  begin
    Text := CallOnMain('project_list_files', nil, '', Err);
    if not Err and (Text <> '') then
    begin
      FilesData := GetJSON(Text);
      try
        FileArr := nil;
        if FilesData is TJSONObject then
          FileArr := TJSONArray(TJSONObject(FilesData).Find('files'));
        if Assigned(FileArr) then
        begin
          LowerVal := LowerCase(ArgValue);
          for I := 0 to FileArr.Count - 1 do
          begin
            FileItem := FileArr.Items[I];
            if FileItem is TJSONObject then
              FilePath := TJSONObject(FileItem).Get('file', '')
            else
              FilePath := FileItem.AsString;
            if FilePath = '' then Continue;
            if (ArgValue = '') or (Pos(LowerVal, LowerCase(FilePath)) > 0) then
              Values.Add(FilePath);
            if Values.Count >= 25 then Break;
          end;
        end;
      finally
        FilesData.Free;
      end;
    end;
  end;

  Comp := TJSONObject.Create;
  Comp.Add('values',  Values);
  Comp.Add('hasMore', Values.Count >= 25);
  Res := TJSONObject.Create;
  Res.Add('completion', Comp);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandlePromptsList(ID: TJSONData): string;
var
  Prompts : TJSONArray;
  P       : TJSONObject;
  Res     : TJSONObject;
begin
  Prompts := TJSONArray.Create;
  McpPromptsList(Prompts);   { the table is in McpPrompts }

  Res := TJSONObject.Create;
  Res.Add('prompts', Prompts);
  Result := RPCResult(ID, Res);
end;

function TMcpServerThread.HandlePromptsGet(ID: TJSONData;
  Params: TJSONObject): string;
var
  Name     : string;
  Messages : TJSONArray;
  Msg      : TJSONObject;
  Content  : TJSONObject;
  Text     : string;
  FileData : TJSONData;
  FilePath : string;
  Res      : TJSONObject;
  Out      : string;
  Err      : Boolean;
begin
  if not Assigned(Params) then
    Exit(RPCError(ID, -32602, 'Missing params'));
  Name := Params.Get('name', '');

  { the prompts that need no IDE state are built by McpPrompts }
  if McpPromptText(Name, TJSONObject(Params.Find('arguments', jtObject)), Text, Out) then
  begin
    if Out <> '' then Exit(RPCError(ID, -32602, Out));
  end
  else
  case Name of
    'explain_compiler_errors':
    begin
      Out := CallOnMain('project_get_compiler_errors', nil, '', Err);
      if Err or (Out = '') then
        Text := 'No compiler output is available. Please build the project first ' +
                '(Build → Build Project), then invoke this prompt again.'
      else
        Text := 'The Lazarus IDE compiler produced the following output:' + LineEnding + LineEnding +
                Out + LineEnding + LineEnding +
                'Please explain each error or warning, identify the root cause, ' +
                'and suggest a specific code fix for each one.';
    end;
    'review_active_file':
    begin
      Out := CallOnMain('editor_get_active', nil, '', Err);
      FilePath := '';
      if not Err and (Out <> '') then
      begin
        FileData := GetJSON(Out);
        try
          if FileData is TJSONObject then
            FilePath := TJSONObject(FileData).Get('file', '');
        finally
          FileData.Free;
        end;
      end;
      if FilePath = '' then
        Text := 'No file is currently active in the editor. Please open a file first.'
      else
        Text := 'Please review the file "' + FilePath + '" for code quality, potential bugs, ' +
                'adherence to Pascal/FPC best practices, and improvement opportunities. ' +
                'Read its content via: file://' + FilePath;
    end;
  else
    Exit(RPCError(ID, -32602, 'Unknown prompt: ' + Name));
  end;

  Content := TJSONObject.Create;
  Content.Add('type', 'text');
  Content.Add('text', Text);
  Msg := TJSONObject.Create;
  Msg.Add('role',    'user');
  Msg.Add('content', Content);
  Messages := TJSONArray.Create;
  Messages.Add(Msg);

  Res := TJSONObject.Create;
  Res.Add('messages', Messages);
  Result := RPCResult(ID, Res);
end;

{ mcp-tools.log (ADR-022) around the whole call: the arguments are fingerprinted
  before HandleToolsCallCore rewrites them in place, "begin" is written on arrival
  and "end" from a finally, so a tool that raises still gets one. }
function TMcpServerThread.HandleToolsCall(ID: TJSONData; Params: TJSONObject;
  const AClientId: string): string;
var
  ToolName : string;
  Seq      : LongInt;
  Print    : TMcpArgsPrint;
  Caller   : TMcpLogCaller;
  Started  : QWord;
  ToolErr  : Boolean;
  ToolText : string;
  Returned : Boolean;
  ToFile   : Boolean;
  ToPane   : Boolean;
begin
  Seq      := 0;
  ToolName := '';
  ToolErr  := True;
  ToolText := '';
  Returned := False;
  ToFile   := Assigned(Params) and McpToolLogEnabled;
  ToPane   := Assigned(Params) and GToolPane;
  if ToFile or ToPane then
    ToolName := Params.Get('name', '');
  if ToFile and (ToolName <> '') then
  begin
    Caller := LogCaller(AClientId);
    Print  := McpArgsPrint(TJSONObject(Params.Find('arguments', jtObject)));
    Seq    := McpToolLogBegin(ToolName, Caller);
  end;
  Started := GetTickCount64;
  try
    Result := HandleToolsCallCore(ID, Params, AClientId, ToolErr, ToolText);
    Returned := True;
  finally
    if (Seq <> 0) or (ToPane and (ToolName <> '')) then
    begin
      if not Returned then
      begin
        ToolErr  := True;
        ToolText := 'the call raised an exception';
      end;
      if Seq <> 0 then
        McpToolLogEnd(Seq, ToolName, Caller, GetTickCount64 - Started, not ToolErr,
                      ToolText, Print);
      if ToPane and (ToolName <> '') then
        QueuePaneLine(ToolName, GetTickCount64 - Started, not ToolErr, ToolText);
    end;
  end;
end;

type
  { McpWriteAllowed reads the IDE's state (the project, the loaded packages, the active editor),
    which only the main thread may do }
  TMcpWriteCheckCall = class
    Tool    : string;
    Args    : TJSONObject;
    Why     : string;
    Allowed : Boolean;
    procedure Run;
  end;

procedure TMcpWriteCheckCall.Run;
begin
  try
    Allowed := McpWriteAllowed(Tool, Args, Why);
  except
    on E: Exception do
    begin
      { a check that cannot be made refuses }
      Allowed := False;
      Why := 'Refused: could not check where ' + Tool + ' writes (' + E.ClassName + ': ' + E.Message + ')';
    end;
  end;
end;

{ ADR-034: every guarded tool is checked here, before any route runs it. }
function MainWriteAllowed(const ATool: string; AArgs: TJSONObject; out AWhy: string): Boolean;
var
  C : TMcpWriteCheckCall;
begin
  C := TMcpWriteCheckCall.Create;
  try
    C.Tool := ATool;
    C.Args := AArgs;
    C.Allowed := False;
    TThread.Synchronize(nil, @C.Run);
    AWhy   := C.Why;
    Result := C.Allowed;
  finally
    C.Free;
  end;
end;

function TMcpServerThread.ActiveProjectDir(const AClientId: string): string;
var
  Text    : string;
  Err     : Boolean;
  DirData : TJSONData;
begin
  Result := '';
  Text := CallOnMain('project_get_directory', nil, AClientId, Err);
  if Err or (Text = '') then Exit;
  DirData := GetJSON(Text);
  try
    if DirData is TJSONObject then
      Result := TJSONObject(DirData).Get('directory', '');
  finally
    DirData.Free;
  end;
end;

function TMcpServerThread.HandleToolsCallCore(ID: TJSONData;
  Params: TJSONObject; const AClientId: string; out AToolErr: Boolean;
  out AToolText: string): string;
var
  GateMsg     : string;
  AliasNotice : string;
  AliasErr    : string;
  ToolName    : string;
  Args        : TJSONObject;
  Content     : TJSONArray;
  TextNode    : TJSONObject;
  Structured  : TJSONData;
  Res         : TJSONObject;
  Err         : Boolean;
  Text        : string;
  ResolvedLpi : string;
  RunSuite    : string;
  MaxOut      : Integer;
  RunEnv      : TJSONObject;
  DirData     : TJSONData;
  PkgArgs     : TJSONObject;
  ProjDir     : string;
  BCtx        : TMcpToolCall;
  BHandled    : Boolean;
  Images      : TStringArray;
  I           : Integer;
  Cancelled   : string;
begin
  AToolErr  := False;
  AToolText := '';
  if not Assigned(Params) then
    Exit(RPCError(ID, -32602, 'Missing params'));

  { Old tool and parameter names become the current ones, in place, before anything looks at
    them (ADR-031); the client is told once per session and old name }
  McpAliasSetStrict(Assigned(McpSettings) and McpSettings.AliasStrict);
  McpTranslateCall(Params, AClientId, AliasNotice, AliasErr);
  ToolName := Params.Get('name', '');
  Args     := TJSONObject(Params.Find('arguments'));
  { D:/x/f.pas and D:\x\f.pas must name the same file for every tool }
  McpNormalizePathArgs(Args);

  Err  := False;
  Text := '';
  Images := nil;

  if AliasErr <> '' then
  begin
    Text := AliasErr;
    Err  := True;
  end
  else if not McpValidateArgs(ToolName, Args, GateMsg) then
  begin
    Text := GateMsg;
    Err  := True;
  end
  { where a tool may write (ADR-034), for every route: the main-thread tools, the blocking ones
    (git_fetch, ...) and ide_run_tests do not all pass McpDispatch }
  else if McpToolIsWriteGuarded(ToolName) and not MainWriteAllowed(ToolName, Args, GateMsg) then
  begin
    Text := GateMsg;
    Err  := True;
  end
  { debug session lease and debugger lock (ADR-012) }
  else if not McpGateEnter(ToolName, AClientId, Args, GateMsg) then
  begin
    Text := GateMsg;
    Err  := True;
  end
  else
  try
  case ToolName of
    'package_compile':
    begin
      if not Assigned(Args) or ((Args.Get('lpk_path', '') = '') and
                                (Args.Get('package_name', '') = '')) then
      begin
        Text := 'package_name or lpk_path required';
        Err  := True;
      end else
      begin
        { the IDE compiles a package that is loaded; lazbuild the rest }
        Text := CallOnMain('package_compile_ide', Args, AClientId, Err);
        if not Err and (Pos('"use_lazbuild"', Text) > 0) then
        begin
          if Args.Get('lpk_path', '') = '' then
          begin
            Text := 'method lazbuild needs lpk_path';
            Err  := True;
          end else
            Text := McpLazbuildJSON(Args.Strings['lpk_path'], Err, Args.Get('clean', False));
        end;
      end;
    end;
    'project_build':
      if Assigned(Args) and (Args.Get('project_file', '') <> '') then
        { another project, built with lazbuild on this thread: the open project stays as it is }
        Text := McpBuildProjectFile(Args.Get('project_file', ''), ActiveProjectDir(AClientId), Err)
      else
        Text := CallOnMain(ToolName, Args, AClientId, Err, Images);
    'project_run':
    begin
      { the IDE builds and starts the program on the main thread; the wait for its
        end happens here (ADR-016) }
      Text := CallOnMain(ToolName, Args, AClientId, Err);
      if not Err then
        if Assigned(Args) then
          Text := McpRunFinish(Text, Args.Get('timeout_s', 10), Args.Get('max_output_lines', 0))
        else
          Text := McpRunFinish(Text, 10);
    end;
    'ide_run_tests':
    begin
      { Default: the plugin's own test project (tests/ next to src/), whatever
        project is open; else tests/ in the active project.  A relative
        test_project is relative to the active project's directory. }
      ResolvedLpi := IfThen(Assigned(Args), Args.Get('test_project', ''), '');
      ProjDir := '';
      Text := CallOnMain('project_get_directory', nil, AClientId, Err);
      if not Err and (Text <> '') then
      begin
        DirData := GetJSON(Text);
        try
          if DirData is TJSONObject then
            ProjDir := TJSONObject(DirData).Get('directory', '');
        finally
          DirData.Free;
        end;
      end;
      Err := False;
      if (ResolvedLpi <> '') and not FilenameIsAbsolute(ResolvedLpi) and (ProjDir <> '') then
        ResolvedLpi := CreateAbsolutePath(ResolvedLpi, ProjDir);
      if ResolvedLpi = '' then
      begin
        PkgArgs := TJSONObject.Create(['package_name', 'LazMcpAssistant']);
        try
          Text := CallOnMain('package_get_info', PkgArgs, AClientId, Err);
        finally
          PkgArgs.Free;
        end;
        if not Err and (Text <> '') then
        begin
          DirData := GetJSON(Text);
          try
            if DirData is TJSONObject then
              ResolvedLpi := TJSONObject(DirData).Get('package_file', '');
          finally
            DirData.Free;
          end;
          if ResolvedLpi <> '' then
            ResolvedLpi := ExtractFilePath(ExcludeTrailingPathDelimiter(
                             ExtractFilePath(ResolvedLpi))) +
                           'tests' + PathDelim + 'mcpserver_tests.lpi';
        end;
        Err := False;
        if ((ResolvedLpi = '') or not FileExists(ResolvedLpi)) and (ProjDir <> '') then
          ResolvedLpi := IncludeTrailingPathDelimiter(ProjDir) +
                         'tests' + PathDelim + 'mcpserver_tests.lpi';
        if ResolvedLpi = '' then
        begin
          Text := 'No test_project given, and no default found (the plugin''s ' +
                  'tests/mcpserver_tests.lpi, or tests/ in the active project)';
          Err  := True;
        end;
      end;
      if not Err then
      begin
        RunSuite := IfThen(Assigned(Args), Args.Get('suite', ''), '');
        MaxOut   := 0;
        if Assigned(Args) then MaxOut := Args.Get('max_output_lines', 0);
        RunEnv   := nil;
        if Assigned(Args) and (Args.Find('env') is TJSONObject) then
          RunEnv := TJSONObject(Args.Find('env'));
        Text := McpTestArgsError(RunSuite, RunEnv);
        Err  := Text <> '';
        if not Err then
          Text := McpRunTests(ResolvedLpi,
            IfThen(Assigned(Args), Args.Get('junit_out', ''), ''), RunSuite, RunEnv, Err,
            MaxOut);
      end;
    end;
  else
    begin
      BCtx.Params := Args; BCtx.Result := ''; BCtx.Error := False; BCtx.Images := nil;
      BCtx.ClientId := AClientId; BCtx.StopServer := @Self.StopServer;
      BCtx.Bearer := GAuthBearer;
      McpBlockingDispatch(ToolName, BCtx, BHandled);
      if BHandled then
      begin
        Text := BCtx.Result;
        Err  := BCtx.Error;
        Images := BCtx.Images;
      end
      else
        // Default: IDE API — must run on main thread.
        Text := CallOnMain(ToolName, Args, AClientId, Err, Images);
    end;
  end;
  finally
    McpGateLeave(ToolName, AClientId);
  end;

  { a tool that stopped because the client cancelled it says so (ADR-036) }
  Cancelled := McpCallCancelNote;
  if Cancelled <> '' then
  begin
    Text := Cancelled + IfThen(Text <> '', ': ' + Text, '');
    Err  := True;
  end;

  AToolErr  := Err;
  AToolText := Text;

  TextNode := TJSONObject.Create;
  TextNode.Add('type', 'text');
  TextNode.Add('text', Text);
  Content := TJSONArray.Create;
  Content.Add(TextNode);
  { a second item, never part of the text: tool results are JSON that clients parse }
  if AliasNotice <> '' then
    Content.Add(TJSONObject.Create(['type', 'text', 'text', AliasNotice]));
  for I := 0 to High(Images) do
    Content.Add(TJSONObject.Create(['type', 'image', 'data', Images[I],
                                    'mimeType', 'image/png']));

  Res := TJSONObject.Create;
  Res.Add('content', Content);
  { a tool with an outputSchema: the same object again as structuredContent (the text stays) }
  if not Err and McpToolHasOutputSchema(ToolName) then
  begin
    Structured := nil;
    try
      Structured := GetJSON(Text);
    except
      FreeAndNil(Structured);
    end;
    if Structured is TJSONObject then
      Res.Add('structuredContent', Structured)
    else
      Structured.Free;
  end;
  Res.Add('isError', Err);
  Result := RPCResult(ID, Res);
end;


{ ── Module lifecycle ─────────────────────────────────────────────────────── }

function IsServerRunning: Boolean;
begin
  Result := Assigned(McpServerThread) and not McpServerThread.Finished;
end;

function GetServerPort: Word;
begin
  if Assigned(McpServerThread) then
    Result := McpServerThread.Port
  else
    Result := 0;
end;

function GetServerHost: string;
begin
  if Assigned(McpServerThread) then
    Result := McpClientHost(McpServerThread.Address)
  else
    Result := McpLoopback;
end;

function GetServerRemoteHost: string;
begin
  Result := GetServerHost;
  if Assigned(McpServerThread) and (McpServerThread.Address = '0.0.0.0') then
  begin
    Result := McpPrimaryAddress;
    if Result = '' then Result := GetServerHost;
  end;
end;

function GetServerToken: string;
begin
  if Assigned(McpServerThread) then
    Result := McpServerThread.Token
  else
    Result := '';
end;

var
  GMcpGitHash : string = '';  { cached on first call }

function GetMcpVersion: string;
var
  IDEPkg : TIDEPackage;
begin
  Result := '?';
  IDEPkg := PackageEditingInterface.FindPackageWithName('LazMcpAssistant');
  if Assigned(IDEPkg) then
    Result := IDEPkg.Version.AsString;
end;

function GetMcpGitHash: string;
var
  IDEPkg : TIDEPackage;
  SrcDir : string;
  GitExe : string;
  Got    : string;
  Code   : Integer;
  SL     : TStringList;
begin
  if GMcpGitHash <> '' then Exit(GMcpGitHash);
  Result := 'unknown';
  IDEPkg := PackageEditingInterface.FindPackageWithName('LazMcpAssistant');
  if not Assigned(IDEPkg) then begin GMcpGitHash := Result; Exit; end;
  SrcDir := ExtractFileDir(IDEPkg.Filename);
  GitExe := McpGitExecutable;
  if GitExe = '' then begin GMcpGitHash := Result; Exit; end;
  SL := TStringList.Create;
  try
    if McpRunCapture(GitExe, ['rev-parse', '--short', 'HEAD'], SrcDir, Got, Code) = reExited then
    begin
      SL.Text := Got;
      { only a commit hash: outside a repository (an exported copy, a release zip) git's error
        text is not one, and "exit code 0" alone is not enough with stderr merged in }
      if (Code = 0) and (SL.Count > 0) and (Trim(SL[0]) <> '') and
         (Length(Trim(SL[0])) <= 40) and (Pos(' ', Trim(SL[0])) = 0) then
        Result := Trim(SL[0]);
    end;
  finally
    SL.Free;
  end;
  GMcpGitHash := Result;
end;

procedure WriteActiveConfig(const AHost: string; APort: Word; const AVersion, AHash: string);
var
  Obj  : TJSONObject;
  SL   : TStringList;
  Path : string;
begin
  if not Assigned(LazarusIDE) then Exit;
  Path := AppendPathDelim(LazarusIDE.GetPrimaryConfigPath) + 'mcp-active.json';
  Obj := TJSONObject.Create;
  SL  := TStringList.Create;
  try
    Obj.Add('url',     Format('http://%s:%d/mcp', [AHost, APort]));
    Obj.Add('version', AVersion);
    Obj.Add('git_hash', AHash);
    SL.Text := Obj.FormatJSON;
    try
      SL.SaveToFile(Path);
    except
      on E: Exception do
        DebugLn('[MCP Server] Could not write mcp-active.json: ' + E.Message);
    end;
  finally
    SL.Free;
    Obj.Free;
  end;
end;

procedure McpApplyToolLogSetting;
var
  Was : Boolean;
begin
  if not Assigned(McpSettings) then Exit;
  Was := McpToolLogEnabled;
  if Assigned(LazarusIDE) then
    McpToolLogSetDir(LazarusIDE.GetPrimaryConfigPath);
  McpToolLogSetFile(McpSettings.ToolLogFile);
  GToolPane := McpSettings.ToolLogPane;
  McpToolLogSetEnabled(McpSettings.ToolCallLog);
  if McpToolLogEnabled and not Was then
    McpToolLogStart(GetMcpVersion + ' [' + GetMcpGitHash + ']',
      'Lazarus ' + lcl_version, 'FPC ' + {$I %FPCVERSION%},
      {$I %FPCTARGETOS%} + '-' + {$I %FPCTARGETCPU%});
end;

{ What one of the read-only tools says, as formatted JSON; they run as the main thread
  would run them for a client. }
function ReportToolText(const AName: string): string;
var
  Ctx     : TMcpToolCall;
  Handled : Boolean;
  J       : TJSONData;
begin
  Ctx := Default(TMcpToolCall);
  Ctx.Params := TJSONObject.Create;
  try
    try
      McpDispatch(AName, Ctx, Handled);
    except
      on E: Exception do
        Exit('failed: ' + E.ClassName + ': ' + E.Message);
    end;
    if not Handled then Exit('not available');
    Result := Ctx.Result;
    if not Ctx.Error then
      try
        J := GetJSON(Result);
        try
          Result := J.FormatJSON;
        finally
          J.Free;
        end;
      except
        { not JSON: as it is }
      end;
  finally
    Ctx.Params.Free;
  end;
end;

function ReportUtcOffset: string;
var
  Minutes : Integer;
  Sign    : string;
begin
  Minutes := Round((Now - LocalTimeToUniversal(Now)) * 1440);
  if Minutes < 0 then Sign := '-' else Sign := '+';
  Minutes := Abs(Minutes);
  Result := Sign + Format('%.2d:%.2d', [Minutes div 60, Minutes mod 60]);
end;

function ReportLogPart(const AName, APath: string; AOn: Boolean): TMcpReportPart;
var
  Note, Text : string;
begin
  Text := McpReadTail(APath, MCP_REPORT_LOG_LINES, Note);
  if Note = 'not present' then
  begin
    if AOn then Note := 'on, nothing written yet'
    else Note := 'not present';
  end;
  if Note <> '' then Text := '(' + Note + ')';
  Result := McpReportPart(AName + ' (last ' + IntToStr(MCP_REPORT_LOG_LINES) + ' lines)',
    Text, True, True);
end;

function McpWriteReport(out APath, AErr: string): Boolean;
var
  Parts  : TMcpReportParts;
  Cfg    : string;
  Info, Sett, Toks : string;
  TokItems : TMcpClientTokens;
  TokItem  : TMcpClientToken;
  I      : Integer;
  Proj   : Boolean;
  Text   : string;
  Used   : TStringList;

  procedure Add(const APart: TMcpReportPart);
  begin
    SetLength(Parts, Length(Parts) + 1);
    Parts[High(Parts)] := APart;
  end;

  function YesNo(AValue: Boolean): string;
  begin
    if AValue then Result := 'yes' else Result := 'no';
  end;

begin
  APath := '';
  AErr  := '';
  Result := False;
  if not Assigned(LazarusIDE) or not Assigned(McpSettings) then
  begin
    AErr := 'The IDE is not ready.';
    Exit;
  end;
  Cfg  := LazarusIDE.GetPrimaryConfigPath;
  Proj := Assigned(LazarusIDE.ActiveProject);
  SetLength(Parts, 0);

  Info := '- plugin: ' + GetMcpVersion + ' [' + GetMcpGitHash + ']' + LineEnding +
          '- tool-call log format: ' + IntToStr(MCP_TOOL_LOG_FORMAT) + LineEnding +
          '- Lazarus: ' + lcl_version + LineEnding +
          '- FPC: ' + {$I %FPCVERSION%} + LineEnding +
          '- OS: ' + {$I %FPCTARGETOS%} + '-' + {$I %FPCTARGETCPU%} + LineEnding +
          '- UTC offset: ' + ReportUtcOffset + LineEnding +
          '- protocol revisions: ';
  for I := Low(McpProtocolVersions) to High(McpProtocolVersions) do
  begin
    if I > Low(McpProtocolVersions) then Info := Info + ', ';
    Info := Info + McpProtocolVersions[I];
  end;
  Info := Info + LineEnding + '- config folder: ' + Cfg;
  Add(McpReportPart('Versions', Info, False, False));

  Toks := '';
  TokItems := McpSettings.ClientTokens.Items;
  for TokItem in TokItems do
  begin
    if Toks <> '' then Toks := Toks + ', ';
    Toks := Toks + TokItem.Name;
  end;
  if Toks = '' then Toks := '(none)';
  Sett := '- listen address: ' + McpSettings.ListenAddress + LineEnding +
          '- port: ' + IntToStr(McpSettings.ServerPort) +
          IfThen(GetServerPort = McpSettings.ServerPort, '',
                 ' (saved; this run listens on ' + IntToStr(GetServerPort) + ')') + LineEnding +
          '- assistants may install packages: ' + YesNo(McpSettings.AllowPackageInstall) + LineEnding +
          '- old tool and parameter names refused (strict): ' + YesNo(McpSettings.AliasStrict) + LineEnding +
          '- limited mode (file access of the tools): ' +
          IfThen(McpLimitedOn, 'on, allowed folders ' + McpLimitFoldersText, 'off') + LineEnding +
          '- tool-call log: ' + YesNo(McpSettings.ToolCallLog) + LineEnding +
          '- tool-call log file: ' + IfThen(McpSettings.ToolLogFile = '',
                                      '(default, in the config folder)', McpSettings.ToolLogFile) + LineEnding +
          '- tool calls in the Messages window: ' + YesNo(McpSettings.ToolLogPane) + LineEnding +
          '- git: ' + IfThen(McpSettings.GitPath = '', '(on PATH)', McpSettings.GitPath) + LineEnding +
          '- client tokens, by name: ' + Toks + LineEnding +
          '- tokens themselves: never in a report';
  Add(McpReportPart('Plugin settings', Sett, False, False));

  if Proj then
  begin
    Add(McpReportPart('Project settings (project_get_settings)',
      ReportToolText('project_get_settings'), True, False));
    Add(McpReportPart('Packages the project uses (project_list_packages)',
      ReportToolText('project_list_packages'), True, False));
    Add(McpReportPart('Packages known to the IDE (package_list)',
      ReportToolText('package_list'), True, False));
  end
  else
    Add(McpReportPart('Project and packages', 'No project is open.', False, False));

  { which old names clients still use, to decide what 2.0 may refuse (ADR-031) }
  Used := TStringList.Create;
  try
    McpAliasUsage(Used);
    if Used.Count = 0 then
      Add(McpReportPart('Old tool and parameter names used since the IDE started',
        'None.', False, False))
    else
      Add(McpReportPart('Old tool and parameter names used since the IDE started',
        StringReplace(Trim(Used.Text), '=', ': ', [rfReplaceAll]), True, False));
  finally
    Used.Free;
  end;
  Add(ReportLogPart('mcp-tools.log', McpToolLogPath, McpToolLogEnabled));
  Add(ReportLogPart('mcp-sessions.log', McpSessionLogPath, True));
  Add(ReportLogPart('mcp-exceptions.log', IncludeTrailingPathDelimiter(Cfg) + 'mcp-exceptions.log', True));

  Text := McpComposeReport(Parts,
    'Written ' + FormatDateTime('yyyy-mm-dd"T"hh:nn:ss"Z"', LocalTimeToUniversal(Now)),
    MCP_REPORT_MAX_BYTES);
  Text := McpRedactHome(Text, GetUserDir);
  Result := McpWriteReportFile(Cfg, Text, LocalTimeToUniversal(Now), APath, AErr);
end;

procedure InitializeMcpServer;
var
  Port    : Word;
  Wanted  : Word;     { the port stored in the settings: the URL clients use }
  Token   : string;
  Tries   : Integer;
  Ver     : string;
  GitHash : string;
  Addr    : string;
begin
  McpReportWriter := @McpWriteReport;
  if IsServerRunning then Exit;

  { the address from the settings; anything that is not an IPv4 address means the
    safe default }
  Addr := Trim(McpSettings.ListenAddress);
  if not McpValidListenAddress(Addr) then
    Addr := McpLoopback;

  // Reuse persisted token so Claude Code sessions survive IDE restarts
  Token := McpSettings.ServerToken;
  if Token = '' then
  begin
    Token := McpNewPrimaryToken;
    McpSettings.ServerToken := Token;
    McpSettings.SaveSettings;
  end;

  // Try to reuse the persisted port so the MCP URL stays identical
  Wanted := McpSettings.ServerPort;
  Port := Wanted;
  if (Port = 0) or not IsPortFree(Port, Addr) then
    Port := FindFreePort(Addr);
  if (Port = 0) and (Addr <> McpLoopback) then
  begin
    { not an address of this machine, or in use: fall back to the safe default }
    McpAddMessage(mluImportant,
      'MCP Assistant: cannot listen on ' + Addr + ', using ' + McpLoopback + ' instead');
    Addr := McpLoopback;
    Port := Wanted;
    if (Port = 0) or not IsPortFree(Port, Addr) then
      Port := FindFreePort(Addr);
  end;
  if Port = 0 then
  begin
    DebugLn('[MCP Server] Could not allocate a free port.');
    Exit;
  end;

  if Assigned(LazarusIDE) then
    McpSetSessionLogDir(LazarusIDE.GetPrimaryConfigPath);
  McpApplyToolLogSetting;
  McpLogSession(Format('server starting on %s:%d (server version %s)', [Addr, Port, McpServerVersion]));
  McpServerThread := TMcpServerThread.Create(Token, Port, Addr);
  McpServerThread.Start;

  { Give the server thread up to 1 s to bind and start accepting.
    A simple liveness check replaces the fragile single-shot ping. }
  Tries := 0;
  while McpServerThread.Finished and (Tries < 10) do
  begin
    Sleep(100);
    Inc(Tries);
  end;
  if McpServerThread.Finished then
  begin
    DebugLn('[MCP Server] Server thread died immediately; tearing down.');
    FreeAndNil(McpServerThread);
    Exit;
  end;

  { Persist the port so the next start reuses the same URL, but only the port
    that was asked for: a random fallback (another IDE instance holds the stored
    port) is for this run only, else the first instance restarts on a URL its
    clients do not have. }
  if McpPortToPersist(Wanted, Port) <> McpSettings.ServerPort then
  begin
    McpSettings.ServerPort := McpPortToPersist(Wanted, Port);
    McpSettings.SaveSettings;
  end;
  if (Wanted <> 0) and (Port <> Wanted) then
    McpAddMessage(mluImportant,
      Format('MCP Assistant: port %d is busy (another IDE instance?), listening on %d ' +
             'for this session; the saved port stays %d', [Wanted, Port, Wanted]));

  DebugLn(Format('[MCP Server] Listening on %s:%d.', [Addr, Port]));

  { Report to IDE messages window and write stable discovery file }
  Ver     := GetMcpVersion;
  GitHash := GetMcpGitHash;
  McpAddMessage(mluImportant,
    Format('MCP Assistant %s [%s] listening on http://%s:%d/mcp',
           [Ver, GitHash, Addr, Port]));
  if not McpIsLoopback(Addr) then
    McpAddMessage(mluImportant,
      'MCP Assistant: the server is reachable from other machines (' + Addr +
      '). Everyone who has the token can drive this IDE; the connection is not ' +
      'encrypted. Set the address back to 127.0.0.1 in Tools > Options > MCP Assistant.');
  WriteActiveConfig(McpClientHost(Addr), Port, Ver, GitHash);

  if McpSettings.LastConfigPath <> '' then
    WriteMcpConfig;
end;

procedure FinalizeMcpServer;
begin
  if not Assigned(McpServerThread) then Exit;
  McpServerThread.StopServer;
  while not McpServerThread.Finished do
    CheckSynchronize(10);
  FreeAndNil(McpServerThread);
  DebugLn('[MCP Server] Finalized.');
end;

function WriteMcpConfig: string;
var
  Config  : TJSONObject;
  Servers : TJSONObject;
  Srv     : TJSONObject;
  Headers : TJSONObject;
  SL      : TStringList;
  Path    : string;
begin
  Result := '';
  if not IsServerRunning then Exit;

  // Use the same path Claude Code was launched with so it can re-read the URL
  // after a rebuild without drifting to a new filename.
  if McpSettings.LastConfigPath <> '' then
    Path := McpSettings.LastConfigPath
  else
    Path := IncludeTrailingPathDelimiter(GetTempDir) + 'lazarus-mcp.json';

  Headers := TJSONObject.Create;
  Headers.Add('Authorization', 'Bearer ' + GetServerToken);

  Srv := TJSONObject.Create;
  Srv.Add('type',    'http');
  Srv.Add('url',     Format('http://%s:%d/mcp', [GetServerHost, GetServerPort]));
  Srv.Add('headers', Headers);

  Servers := TJSONObject.Create;
  Servers.Add('lazarus-ide', Srv);

  Config := TJSONObject.Create;
  Config.Add('mcpServers', Servers);

  SL := TStringList.Create;
  try
    SL.Text := Config.FormatJSON;
    try
      SL.SaveToFile(Path);
      Result := Path;
      McpSettings.LastConfigPath := Path;
      McpSettings.SaveSettings;
      DebugLn('[MCP Server] Config written: ' + Path);
    except
      on E: Exception do
        DebugLn('[MCP Server] Could not write config: ' + E.Message);
    end;
  finally
    SL.Free;
    Config.Free;
  end;
end;

function McpClientConfigJSON(const AToken: string): string;
var
  Config, Servers, Srv, Headers : TJSONObject;
begin
  Headers := TJSONObject.Create;
  Headers.Add('Authorization', 'Bearer ' + AToken);
  Srv := TJSONObject.Create;
  Srv.Add('type',    'http');
  Srv.Add('url',     Format('http://%s:%d/mcp', [GetServerRemoteHost, GetServerPort]));
  Srv.Add('headers', Headers);
  Servers := TJSONObject.Create;
  Servers.Add('lazarus-ide', Srv);
  Config := TJSONObject.Create;
  try
    Config.Add('mcpServers', Servers);
    Result := Config.FormatJSON;
  finally
    Config.Free;
  end;
end;

procedure McpRegenerateServerToken;
begin
  if not Assigned(McpSettings) then Exit;
  McpSettings.ServerToken := McpNewPrimaryToken;
  McpSettings.SaveSettings;
  McpLogSession('primary token regenerated');
  { whoever holds the old token is out: its sessions go, the server restarts }
  McpForgetTokenSessions(MCP_PRIMARY_ID);
  if IsServerRunning then
  begin
    FinalizeMcpServer;
    InitializeMcpServer;
  end;
end;

{ ── IDE close hook ───────────────────────────────────────────────────────── }

type
  TMcpIDEHook = class
    procedure OnIDEClose(Sender: TObject);
  end;

{ the IDE's close event: the signature is fixed, Sender is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpIDEHook.OnIDEClose(Sender: TObject);
begin
  McpShutdownDebugGuard;
  FinalizeMcpServer;
  { the tokens' last-used times are only in memory until now }
  if Assigned(McpSettings) then McpSettings.SaveSettings;
end;
{$POP}

var
  IDEHook: TMcpIDEHook = nil;

procedure RegisterIDECloseHook;
begin
  if not Assigned(IDEHook) then
    IDEHook := TMcpIDEHook.Create;
  if Assigned(LazarusIDE) then
    LazarusIDE.AddHandlerOnIDEClose(@IDEHook.OnIDEClose);
end;

procedure RestartServerNow;
begin
  FinalizeMcpServer;
  InitializeMcpServer;
end;

initialization
  GCallLock := TCriticalSection.Create;
  GMcpRestartServer := @RestartServerNow;
  // Tool results are read by a model, which pays for every character: AsJSON then writes
  // no blanks around the colons and commas. Class-wide; put back when the plugin unloads.
  TJSONData.CompressedJSON := True;
finalization
  TJSONData.CompressedJSON := False;
  FinalizeMcpServer; // safety net — normally called by the IDE-close hook
  FreeAndNil(IDEHook);
  McpRemoveDialogWatch;
  GCallLock.Free;
end.

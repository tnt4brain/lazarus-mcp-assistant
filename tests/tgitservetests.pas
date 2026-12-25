{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit TGitServeTests;

{ TTestGitServe — the git server of ADR-035 (McpGitServe): HMAC and TOTP against the RFC
  vectors, and a real `git fetch` against a server on the loopback address in a throwaway
  folder.  The server unit uses no IDE, so these need neither the IDE nor its consent dialog.
  Needs git. }

{$mode objfpc}{$H+}

interface

uses
  fpcunit, testregistry, McpUtils, McpGitServe;

type
  TTestGitServe = class(TTestCase)
  private
    FBase : string;
    FRepo : string;
    FGit  : string;
    function GitRun(const ADir: string; const AArgs: array of string; out AOut: string): Boolean;
    function FetchWith(const ACode: string; AServerUrl: string): Boolean;
    function Fetch(const AServerUrl, ACode: string): Boolean;
    function MakeBox: string;
    function Push(const ABox: string; ASrv: TGitServe; const ASpec: string; out AOut: string): Boolean;
    function Rev(const ADir, ARef: string): string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestHmacSha1Rfc2202;
    procedure TestTotpRfc6238;
    procedure TestServeKeyIsNotTheToken;
    procedure TestLocalAddressForLoopback;
    procedure TestBadPeerIsRefused;
    procedure TestFetchWithRightCode;
    procedure TestFetchWithWrongCodeFails;
    procedure TestFiveWrongCodesLockOut;
    procedure TestStopClosesTheListener;
    procedure TestPickPortAndFixedPort;
    procedure TestFetchLimitClosesTheListener;
    procedure TestCredentialHelperAnswersTheServer;
    procedure TestInstantFpcHelperAnswersTheServer;
    procedure TestHintNamesAStaleBox;
    procedure TestKeyFingerprint;
    procedure TestConnectionsAreCounted;
    procedure TestLastObjectIdSkipsWarnings;
    { ADR-035 amendment 2: the return path }
    procedure TestIncomingRefNames;
    procedure TestReceiveCommandsAreChecked;
    procedure TestPushIntoIncoming;
    procedure TestPushToABranchIsRefused;
    procedure TestPushWithoutReceiveIsRefused;
    procedure TestPushRunsNoHook;
    procedure TestAdvertisementHidesTheBranches;
    procedure TestPushLimitClosesTheListener;
    procedure TestPushOverTheCapIsRefused;
    procedure TestReceiveProbeIsOnlyAFlush;
    procedure TestPushLargerThanThePostBuffer;
  end;

implementation

uses
  {$IFDEF WINDOWS} Windows, {$ENDIF}
  {$IFDEF UNIX} BaseUnix, {$ENDIF}
  Classes, SysUtils, FileUtil, Process, base64;

function Hex(const S: string): string;
begin
  Result := McpStrToHex(S);
end;

procedure TTestGitServe.SetUp;
var
  Out_ : string;
begin
  FGit  := FindDefaultExecutablePath('git');
  FBase := IncludeTrailingPathDelimiter(GetTempDir) + 'mcpserve_' + IntToStr(GetTickCount64);
  FRepo := FBase + PathDelim + 'src';
  ForceDirectories(FRepo);
  if FGit = '' then Exit;
  GitRun(FRepo, ['init', '-q'], Out_);
  GitRun(FRepo, ['config', 'user.email', 't@example.com'], Out_);
  GitRun(FRepo, ['config', 'user.name', 'T'], Out_);
  with TStringList.Create do
  try
    Add('hello');
    SaveToFile(FRepo + PathDelim + 'a.txt');
  finally
    Free;
  end;
  GitRun(FRepo, ['add', 'a.txt'], Out_);
  GitRun(FRepo, ['commit', '-q', '-m', 'one'], Out_);
end;

procedure TTestGitServe.TearDown;
begin
  if DirectoryExists(FBase) then
    McpDeleteTree(FBase);
end;

function TTestGitServe.GitRun(const ADir: string; const AArgs: array of string;
  out AOut: string): Boolean;
var
  Status : Integer;
begin
  Result := RunCommandInDir(ADir, FGit, AArgs, AOut, Status) = 0;
  Result := Result and (Status = 0);
end;

{ git fetch of the server's HEAD into a fresh repository; True when it worked. }
function TTestGitServe.Fetch(const AServerUrl, ACode: string): Boolean;
var
  Dst, Out_ : string;
begin
  Dst := FBase + PathDelim + 'dst' + IntToStr(GetTickCount64);
  ForceDirectories(Dst);
  GitRun(Dst, ['init', '-q'], Out_);
  { 'credential.helper=' first: no helper of the system (Git Credential Manager opens a window
    when the server answers 401) may be asked }
  Result := GitRun(Dst, ['-c', 'credential.helper=', '-c', 'http.extraHeader=Authorization: Basic ' +
    EncodeStringBase64('mcp:' + ACode), 'fetch', '-q', AServerUrl, '+HEAD:refs/mcp/snapshot'],
    Out_);
end;

function TTestGitServe.FetchWith(const ACode: string; AServerUrl: string): Boolean;
begin
  Result := Fetch(AServerUrl, ACode);
end;

procedure TTestGitServe.TestHmacSha1Rfc2202;
begin
  { RFC 2202, case 1 }
  CheckEquals('b617318655057264e28bc0b6fb378c8ef146be00',
    Hex(McpHmacSha1(StringOfChar(#$0B, 20), 'Hi There')), 'case 1');
  { case 2 }
  CheckEquals('effcdf6ae5eb2fa2d27416d5f184df9c259a7c79',
    Hex(McpHmacSha1('Jefe', 'what do ya want for nothing?')), 'case 2');
  { a key longer than the block (case 6) }
  CheckEquals('aa4ae5e15272d00e95705637ce8a3b55ed402112',
    Hex(McpHmacSha1(StringOfChar(#$AA, 80),
      'Test Using Larger Than Block-Size Key - Hash Key First')), 'case 6');
end;

procedure TTestGitServe.TestTotpRfc6238;
const
  KEY = '12345678901234567890';
begin
  CheckEquals('94287082', McpTotp(KEY, 59, 8), 't=59');
  CheckEquals('07081804', McpTotp(KEY, 1111111109, 8), 't=1111111109');
  CheckEquals('14050471', McpTotp(KEY, 1111111111, 8), 't=1111111111');
  CheckEquals('89005924', McpTotp(KEY, 1234567890, 8), 't=1234567890');
  CheckEquals('69279037', McpTotp(KEY, 2000000000, 8), 't=2000000000');
  CheckEquals('287082', McpTotp(KEY, 59), 'six digits are the last six');
end;

procedure TTestGitServe.TestServeKeyIsNotTheToken;
begin
  CheckEquals(20, Length(McpServeKey('token-a')), 'a SHA-1 sized key');
  CheckTrue(McpServeKey('token-a') <> 'token-a', 'not the token');
  CheckTrue(McpServeKey('token-a') <> McpServeKey('token-b'), 'one key per token');
  CheckTrue(McpTotp(McpServeKey('token-a'), 1000) <> McpTotp(McpServeKey('token-b'), 1000),
    'one code per token');
end;

procedure TTestGitServe.TestLocalAddressForLoopback;
var
  Local, Why : string;
begin
  CheckTrue(McpLocalAddressFor('127.0.0.1', Local, Why), Why);
  CheckEquals('127.0.0.1', Local);
end;

procedure TTestGitServe.TestBadPeerIsRefused;
var
  Local, Why : string;
begin
  CheckFalse(McpLocalAddressFor('not-an-address', Local, Why), 'a name');
  CheckTrue(Why <> '', 'says why');
  CheckFalse(McpLocalAddressFor('1.2.3', Local, Why), 'three parts');
  CheckFalse(McpLocalAddressFor('1.2.3.400', Local, Why), 'out of range');
end;

procedure TTestGitServe.TestFetchWithRightCode;
var
  Srv  : TGitServe;
  Why, Code : string;
  Left : Integer;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    CheckTrue(Srv.Port > 0, 'the OS chose a port');
    Code := Srv.Code(Left);
    CheckTrue(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', Code),
      'a fetch with the current code works');
    CheckTrue(Srv.Served > 0, 'it served a request');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestFetchWithWrongCodeFails;
var
  Srv : TGitServe;
  Why : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    CheckFalse(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', '000000'),
      'a wrong code');
    CheckFalse(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git',
      McpTotp(McpServeKey('other'), 0)), 'a code of another token');
    CheckTrue(Srv.Wrong >= 1, 'wrong codes are counted');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestHintNamesAStaleBox;
begin
  CheckEquals('', McpServeHint(1, 0, 3, 100), 'served: nothing to say');
  CheckEquals('', McpServeHint(0, 0, 0, 5), 'too early to tell');
  CheckTrue(Pos('old port', McpServeHint(0, 0, 0, 30)) > 0, 'nobody connected');
  CheckTrue(Pos('code was refused', McpServeHint(0, 2, 4, 1)) > 0, 'codes refused: old key');
  CheckEquals('', McpServeHint(0, 0, 2, 100), 'connected, waiting for the fetch');
end;

{ git prints a warning before the id when a tracked file has the wrong line endings; the
  helpers capture stdout and stderr together, and the snapshot failed with "Not a valid object
  name warning: ..." (found 2026-12-23 with a .lpi edited with LF on Windows). }
procedure TTestGitServe.TestLastObjectIdSkipsWarnings;
const
  Sha1  = 'df2da8fd646e0f77e60231bf3234e189bd09515f';
  Sha256 = 'df2da8fd646e0f77e60231bf3234e189bd09515f0123456789abcdef01234567';
begin
  CheckEquals(Sha1, McpLastObjectId(Sha1), 'a plain id');
  CheckEquals(Sha1, McpLastObjectId(Sha1 + #10), 'with a newline');
  CheckEquals(Sha1, McpLastObjectId(
    'warning: in the working copy of ''a.lpi'', LF will be replaced by CRLF the next time Git touches it'
    + #10 + Sha1), 'the warning comes first');
  CheckEquals(Sha1, McpLastObjectId('warning: x' + #13#10 + Sha1 + #13#10), 'CRLF lines');
  CheckEquals(Sha256, McpLastObjectId(Sha256), 'a SHA-256 id');
  CheckEquals('', McpLastObjectId(''), 'nothing');
  CheckEquals('', McpLastObjectId('fatal: not a git repository'), 'only text');
  CheckEquals('', McpLastObjectId('df2da8fd646e0f77e60231bf3234e189bd09515'), 'one digit short');
  CheckEquals('', McpLastObjectId('zf2da8fd646e0f77e60231bf3234e189bd09515f'), 'not hex');
end;

procedure TTestGitServe.TestKeyFingerprint;
begin
  CheckEquals(8, Length(McpKeyFingerprint('key')));
  CheckEquals(McpKeyFingerprint('key'), McpKeyFingerprint('key'), 'stable');
  CheckNotEquals(McpKeyFingerprint('key'), McpKeyFingerprint('Key'), 'differs');
  CheckEquals(-1, Pos(McpStrToHex('key'), McpKeyFingerprint('key')) - 1, 'does not show the key');
end;

procedure TTestGitServe.TestConnectionsAreCounted;
var
  Srv : TGitServe;
  Why : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    CheckEquals(0, Srv.Connects, 'none yet');
    Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', '000000');
    CheckTrue(Srv.Connects >= 1, 'a refused fetch still counts as a connection');
    CheckTrue(Srv.Wrong >= 1, 'and the wrong code is seen');
    CheckTrue(Pos('code was refused', McpServeHint(Srv.Served, Srv.Wrong, Srv.Connects, 1)) > 0,
      'the hint says the key is old');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestFiveWrongCodesLockOut;
var
  Srv  : TGitServe;
  Why, Code : string;
  Left, I : Integer;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    for I := 1 to 6 do
      Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', '111111');
    Code := Srv.Code(Left);
    CheckFalse(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', Code),
      'even the right code is refused during the lockout');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestStopClosesTheListener;
var
  Srv  : TGitServe;
  Why, Code : string;
  Left : Integer;
  Port : Word;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    Port := Srv.Port;
    Code := Srv.Code(Left);
    Srv.Stop;
    CheckFalse(Srv.Running, 'not running');
    CheckFalse(Fetch('http://127.0.0.1:' + IntToStr(Port) + '/repo.git', Code),
      'nothing answers after stop');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPickPortAndFixedPort;
var
  Srv  : TGitServe;
  Why  : string;
  Port : Word;
begin
  if FGit = '' then Ignore('no git');
  Port := McpPickPort('127.0.0.1');
  CheckTrue(Port > 0, 'a free port');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why, Port), Why);
    CheckEquals(Port, Srv.Port, 'the kept port');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestFetchLimitClosesTheListener;
var
  Srv  : TGitServe;
  Why, Code : string;
  Left, I : Integer;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.FetchLimit := 1;
    CheckTrue(Srv.Start(1, Why), Why);
    Code := Srv.Code(Left);
    CheckTrue(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', Code), 'the fetch');
    for I := 1 to 100 do
      if Srv.Running then Sleep(20);
    CheckFalse(Srv.Running, 'closed itself after the fetch');
    Code := Srv.Code(Left);
    CheckFalse(Fetch('http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git', Code),
      'a second fetch finds nobody');
  finally
    Srv.Free;
  end;
end;

{ The helper script of git_serve link, run by git itself: it must make the code the server wants. }
procedure TTestGitServe.TestCredentialHelperAnswersTheServer;
var
  Srv    : TGitServe;
  Why, Script, Key, Dst, Out_ : string;
  I      : Integer;
begin
  if FGit = '' then Ignore('no git');
  Script := StringReplace(ExpandFileName(ExtractFilePath(ParamStr(0)) +
    '..' + PathDelim + 'scripts' + PathDelim + 'git-credential-mcp'), '\', '/', [rfReplaceAll]);
  if not FileExists(Script) then Ignore('no ' + Script);
  Key := '';
  for I := 1 to 20 do Key := Key + Chr(I * 7);
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', Key);
  try
    CheckTrue(Srv.Start(1, Why), Why);
    Dst := FBase + PathDelim + 'viahelper';
    ForceDirectories(Dst);
    GitRun(Dst, ['init', '-q'], Out_);
    if not GitRun(Dst, ['-c', 'credential.helper=', '-c', 'credential.helper=!sh ' + Script + ' ' + Hex(Key),
         'fetch', '-q', 'http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git',
         '+HEAD:refs/mcp/snapshot'], Out_) then
      Ignore('the helper could not run here (needs sh and openssl): ' + Out_);
    CheckTrue(Srv.Served > 0, 'git got its credentials from the helper');
  finally
    Srv.Free;
  end;
end;

{ The same, with the instantfpc script (scripts/git-credential-mcp.pas).  instantfpc and fpc must
  be on PATH, or MCP_FPC_DIR names the folder that holds them. }
procedure TTestGitServe.TestInstantFpcHelperAnswersTheServer;
var
  Srv    : TGitServe;
  Why, Script, Key, Dst, Out_, Dir : string;
  I      : Integer;
begin
  if FGit = '' then Ignore('no git');
  Dir := GetEnvironmentVariable('MCP_FPC_DIR');
  {$IFDEF WINDOWS}
  if Dir <> '' then
    Windows.SetEnvironmentVariable('PATH', PChar(Dir + PathSeparator + GetEnvironmentVariable('PATH')));
  {$ENDIF}
  if (FindDefaultExecutablePath('instantfpc') = '') or (FindDefaultExecutablePath('fpc') = '') then
    Ignore('instantfpc and fpc are not on PATH (set MCP_FPC_DIR)');
  Script := StringReplace(ExpandFileName(ExtractFilePath(ParamStr(0)) +
    '..' + PathDelim + 'scripts' + PathDelim + 'git-credential-mcp.pas'), '\', '/', [rfReplaceAll]);
  if not FileExists(Script) then Ignore('no ' + Script);
  Key := '';
  for I := 1 to 20 do Key := Key + Chr(I * 11);
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', Key);
  try
    CheckTrue(Srv.Start(1, Why), Why);
    Dst := FBase + PathDelim + 'viapas';
    ForceDirectories(Dst);
    GitRun(Dst, ['init', '-q'], Out_);
    CheckTrue(GitRun(Dst, ['-c', 'credential.helper=', '-c', 'credential.helper=!instantfpc ' + Script + ' ' + Hex(Key),
      'fetch', '-q', 'http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git',
      '+HEAD:refs/mcp/snapshot'], Out_), 'the fetch through the script: ' + Out_);
    CheckTrue(Srv.Served > 0, 'git got its credentials from the script');
  finally
    Srv.Free;
  end;
end;

{ ── ADR-035 amendment 2: the return path ─────────────────────────────────── }

function Pkt(const S: string): string;
begin
  Result := LowerCase(IntToHex(Length(S) + 4, 4)) + S;
end;

function Cmd(const ARef: string): string;
begin
  Result := StringOfChar('0', 40) + ' ' + StringOfChar('a', 40) + ' ' + ARef;
end;

procedure WriteLf(const AFile, AText: string);
var
  F : TFileStream;
begin
  F := TFileStream.Create(AFile, fmCreate);
  try
    F.WriteBuffer(AText[1], Length(AText));
  finally
    F.Free;
  end;
end;

{ The other machine: a clone of the served repository with one commit of its own. }
function TTestGitServe.MakeBox: string;
var
  Out_ : string;
begin
  Result := FBase + PathDelim + 'box';
  GitRun(FBase, ['clone', '-q', FRepo, 'box'], Out_);
  GitRun(Result, ['config', 'user.email', 'b@example.com'], Out_);
  GitRun(Result, ['config', 'user.name', 'B'], Out_);
  with TStringList.Create do
  try
    Add('fixed on the box');
    SaveToFile(Result + PathDelim + 'b.txt');
  finally
    Free;
  end;
  GitRun(Result, ['add', 'b.txt'], Out_);
  GitRun(Result, ['commit', '-q', '-m', 'fix from the box'], Out_);
end;

function TTestGitServe.Push(const ABox: string; ASrv: TGitServe; const ASpec: string;
  out AOut: string): Boolean;
var
  Code : string;
  Left : Integer;
begin
  Code := ASrv.Code(Left);
  Result := GitRun(ABox, ['-c', 'credential.helper=', '-c', 'http.extraHeader=Authorization: Basic ' +
    EncodeStringBase64('mcp:' + Code), 'push', '-q', 'http://127.0.0.1:' + IntToStr(ASrv.Port) +
    '/repo.git', ASpec], AOut);
end;

function TTestGitServe.Rev(const ADir, ARef: string): string;
var
  Out_ : string;
begin
  if GitRun(ADir, ['rev-parse', '--verify', '-q', ARef], Out_) then Result := Trim(Out_)
  else Result := '';
end;

procedure TTestGitServe.TestIncomingRefNames;
begin
  CheckTrue(McpIncomingRefOk('refs/mcp/incoming/fix1'), 'a plain name');
  CheckTrue(McpIncomingRefOk('refs/mcp/incoming/box-2.fix_a'), 'dots, dashes, underscores');
  CheckTrue(McpIncomingRefOk('refs/mcp/incoming/' + StringOfChar('a', 64)), '64 characters');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/' + StringOfChar('a', 65)), '65 characters');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/'), 'no name');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming'), 'the namespace itself');
  CheckFalse(McpIncomingRefOk('refs/heads/main'), 'a branch');
  CheckFalse(McpIncomingRefOk('refs/tags/v1'), 'a tag');
  CheckFalse(McpIncomingRefOk('refs/mcp/snapshot'), 'the snapshot');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a/b'), 'two components');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a..b'), 'two dots');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/.hidden'), 'a leading dot');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/-x'), 'a leading dash');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a.'), 'a trailing dot');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a.lock'), 'a lock file');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a b'), 'a space');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/a@{1}'), 'a reflog form');
  CheckFalse(McpIncomingRefOk('refs/mcp/incoming/../heads/x'), 'a way out');
end;

procedure TTestGitServe.TestReceiveCommandsAreChecked;
const
  Caps = 'report-status side-band-64k agent=git/2.45.1';
var
  Why : string;
  Refs : TStringList;

  function Ok(const ABody: string): Boolean;
  begin
    Result := McpCheckReceiveCommands(ABody, Why, nil);
  end;

begin
  CheckTrue(Ok(Pkt(Cmd('refs/mcp/incoming/fix1') + #0 + Caps) + '0000PACK'), 'one good command: ' + Why);
  CheckTrue(Ok(Pkt(Cmd('refs/mcp/incoming/fix1') + #0 + Caps + #10) + '0000'), 'with a newline: ' + Why);
  CheckTrue(Ok(Pkt(Cmd('refs/mcp/incoming/fix1') + #0) + '0000'), 'no capabilities: ' + Why);
  Refs := TStringList.Create;
  try
    CheckTrue(McpCheckReceiveCommands(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps) +
      Pkt(Cmd('refs/mcp/incoming/b')) + '0000', Why, Refs), Why);
    CheckEquals(2, Refs.Count, 'two refs');
    CheckEquals('refs/mcp/incoming/b', Refs[1]);
  finally
    Refs.Free;
  end;
  CheckFalse(Ok(Pkt(Cmd('refs/heads/main') + #0 + Caps) + '0000'), 'a branch');
  CheckTrue(Pos('only refs/mcp/incoming', Why) > 0, 'says why: ' + Why);
  CheckFalse(Ok(Pkt(Cmd('refs/tags/v1') + #0 + Caps) + '0000'), 'a tag');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a/b') + #0 + Caps) + '0000'), 'a deeper path');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/' + StringOfChar('x', 65)) + #0 + Caps) + '0000'), '65 characters');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps) + Pkt(Cmd('refs/heads/x')) + '0000'),
    'one good command and one bad');
  CheckFalse(Ok(Pkt(StringOfChar('a', 40) + ' ' + StringOfChar('0', 40) + ' refs/mcp/incoming/x' + #0 + Caps) +
    '0000'), 'a delete');
  CheckTrue(Pos('delete', Why) > 0, 'says delete: ' + Why);
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps + ' push-options') + '0000'), 'push-options');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps + ' unknown-thing') + '0000'), 'an unknown capability');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps) + Pkt(Cmd('refs/mcp/incoming/b') + #0 + Caps) +
    '0000'), 'capabilities on a second command');
  CheckFalse(Ok(Pkt('shallow ' + StringOfChar('a', 40)) + '0000'), 'a shallow line');
  CheckFalse(Ok(Pkt(Cmd('refs/mcp/incoming/a') + #0 + Caps)), 'no flush');
  CheckFalse(Ok(''), 'nothing at all');
  CheckFalse(Ok('0000'), 'a flush and nothing else');
  CheckFalse(Ok('hello world'), 'not pkt-lines');
  CheckFalse(Ok('00zz' + StringOfChar('a', 90)), 'not hex');
  CheckFalse(Ok('0200' + Cmd('refs/mcp/incoming/a')), 'a length beyond the body');
  CheckFalse(Ok(Pkt(Copy(Cmd('refs/mcp/incoming/a'), 1, 70)) + '0000'), 'a short command');
end;

procedure TTestGitServe.TestPushIntoIncoming;
var
  Srv : TGitServe;
  Why, Box, Out_ : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    CheckTrue(Push(Box, Srv, 'HEAD:refs/mcp/incoming/fix1', Out_), 'the push: ' + Out_);
    CheckEquals(1, Srv.Pushed, 'one push counted');
    CheckTrue(Srv.Received > 0, 'bytes counted');
    CheckEquals(Rev(Box, 'HEAD'), Rev(FRepo, 'refs/mcp/incoming/fix1'), 'the ref holds the box commit');
    CheckFalse(FileExists(FRepo + PathDelim + 'b.txt'), 'the working tree is untouched');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPushToABranchIsRefused;
var
  Srv : TGitServe;
  Why, Box, Out_, Before : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    Before := Rev(FRepo, 'HEAD');
    CheckFalse(Push(Box, Srv, 'HEAD:refs/heads/evil', Out_), 'a new branch is refused');
    CheckEquals('', Rev(FRepo, 'refs/heads/evil'), 'no such branch');
    CheckFalse(Push(Box, Srv, 'HEAD:refs/tags/evil', Out_), 'a tag is refused');
    CheckEquals('', Rev(FRepo, 'refs/tags/evil'), 'no such tag');
    CheckFalse(Push(Box, Srv, ':refs/mcp/incoming/x', Out_), 'a delete is refused');
    CheckEquals(Before, Rev(FRepo, 'HEAD'), 'HEAD did not move');
    CheckEquals(0, Srv.Pushed, 'nothing was accepted');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPushWithoutReceiveIsRefused;
var
  Srv : TGitServe;
  Why, Box, Out_ : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    CheckFalse(Push(Box, Srv, 'HEAD:refs/mcp/incoming/fix1', Out_), 'a read-only server refuses a push');
    CheckEquals('', Rev(FRepo, 'refs/mcp/incoming/fix1'), 'nothing arrived');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPushRunsNoHook;
var
  Srv : TGitServe;
  Why, Box, Out_, Hook, Marker, Control : string;
begin
  if FGit = '' then Ignore('no git');
  Marker := StringReplace(FBase + PathDelim + 'hook_ran', '\', '/', [rfReplaceAll]);
  Hook := FRepo + PathDelim + '.git' + PathDelim + 'hooks' + PathDelim + 'pre-receive';
  ForceDirectories(ExtractFilePath(Hook));
  WriteLf(Hook, '#!/bin/sh' + #10 + 'echo ran > "' + Marker + '"' + #10 + 'exit 0' + #10);
  {$IFDEF UNIX}
  FpChmod(Hook, &755);
  {$ENDIF}
  Box := MakeBox;
  { control: a plain local push runs the hook, so a missing marker below means something }
  GitRun(Box, ['push', '-q', FRepo, 'HEAD:refs/mcp/incoming/control'], Out_);
  Control := Marker;
  if not FileExists(Control) then Ignore('hooks do not run here at all (no sh?): ' + Out_);
  DeleteFile(Control);
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    CheckTrue(Srv.Start(1, Why), Why);
    CheckTrue(Push(Box, Srv, 'HEAD:refs/mcp/incoming/viaserver', Out_), 'the push: ' + Out_);
    CheckFalse(FileExists(Marker), 'the pre-receive hook of the repository did not run');
    CheckEquals(Rev(Box, 'HEAD'), Rev(FRepo, 'refs/mcp/incoming/viaserver'), 'and the push arrived');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestAdvertisementHidesTheBranches;
var
  Srv : TGitServe;
  Why, Out_, Curl, Code : string;
  Left : Integer;
begin
  if FGit = '' then Ignore('no git');
  Curl := FindDefaultExecutablePath('curl');
  if Curl = '' then Ignore('no curl');
  GitRun(FRepo, ['branch', 'secret-branch'], Out_);
  GitRun(FRepo, ['tag', 'secret-tag'], Out_);
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    CheckTrue(Srv.Start(1, Why), Why);
    Code := Srv.Code(Left);
    CheckTrue(RunCommand(Curl, ['-s', '-m', '20', '-u', 'mcp:' + Code,
      'http://127.0.0.1:' + IntToStr(Srv.Port) + '/repo.git/info/refs?service=git-receive-pack'], Out_), 'curl');
    CheckTrue(Pos('# service=git-receive-pack', Out_) > 0, 'the answer is an advertisement: ' + Out_);
    CheckTrue(Pos('report-status', Out_) > 0, 'with capabilities');
    CheckEquals(0, Pos('secret-branch', Out_), 'no branch name');
    CheckEquals(0, Pos('secret-tag', Out_), 'no tag name');
    CheckEquals(0, Pos('refs/heads', Out_), 'no heads at all');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPushLimitClosesTheListener;
var
  Srv : TGitServe;
  Why, Box, Out_ : string;
  I : Integer;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    Srv.PushLimit := 1;
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    CheckTrue(Push(Box, Srv, 'HEAD:refs/mcp/incoming/one', Out_), 'the push: ' + Out_);
    for I := 1 to 100 do
      if Srv.Running then Sleep(20);
    CheckFalse(Srv.Running, 'closed itself after the push');
    CheckFalse(Push(Box, Srv, 'HEAD:refs/mcp/incoming/two', Out_), 'a second push finds nobody');
  finally
    Srv.Free;
  end;
end;

{ Found on the Linux box (2026-12-23): a push too big for http.postBuffer (1 MB) starts with a
  POST of "0000" to ask whether the server will take it; answering 403 ended every push of a
  whole history.  Only that exact flush is a probe. }
procedure TTestGitServe.TestReceiveProbeIsOnlyAFlush;
begin
  CheckTrue(McpIsReceiveProbe('0000'), 'the flush');
  CheckFalse(McpIsReceiveProbe(''), 'nothing');
  CheckFalse(McpIsReceiveProbe('00000000'), 'two flushes');
  CheckFalse(McpIsReceiveProbe('0000 '), 'a flush and a blank');
  CheckFalse(McpIsReceiveProbe('0032' + StringOfChar('0', 46)), 'a command');
end;

procedure TTestGitServe.TestPushLargerThanThePostBuffer;
var
  Srv : TGitServe;
  Why, Box, Out_ : string;
  F : TFileStream;
  Buf : array[0..65535] of Byte;
  I, J : Integer;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    { 2.5 MB that does not compress: more than the 1 MB git sends in one request }
    RandSeed := 12345;
    F := TFileStream.Create(Box + PathDelim + 'big.bin', fmCreate);
    try
      for I := 1 to 40 do
      begin
        for J := 0 to High(Buf) do Buf[J] := Random(256);
        F.WriteBuffer(Buf, SizeOf(Buf));
      end;
    finally
      F.Free;
    end;
    GitRun(Box, ['add', 'big.bin'], Out_);
    GitRun(Box, ['commit', '-q', '-m', 'a big file'], Out_);
    CheckTrue(Push(Box, Srv, 'HEAD:refs/mcp/incoming/big', Out_), 'the push: ' + Out_);
    CheckEquals(Rev(Box, 'HEAD'), Rev(FRepo, 'refs/mcp/incoming/big'), 'the ref holds the box commit');
    CheckEquals(1, Srv.Pushed, 'the probe is not a push');
  finally
    Srv.Free;
  end;
end;

procedure TTestGitServe.TestPushOverTheCapIsRefused;
var
  Srv : TGitServe;
  Why, Box, Out_ : string;
begin
  if FGit = '' then Ignore('no git');
  Srv := TGitServe.Create(FGit, FRepo, '127.0.0.1', McpServeKey('tok'));
  try
    Srv.Receive := True;
    Srv.ReceiveCap := 100;
    CheckTrue(Srv.Start(1, Why), Why);
    Box := MakeBox;
    CheckFalse(Push(Box, Srv, 'HEAD:refs/mcp/incoming/big', Out_), 'a push over the cap is refused');
    CheckEquals('', Rev(FRepo, 'refs/mcp/incoming/big'), 'nothing arrived');
    CheckEquals(0, Srv.Pushed, 'nothing counted');
  finally
    Srv.Free;
  end;
end;

initialization
  RegisterTest(TTestGitServe);

end.


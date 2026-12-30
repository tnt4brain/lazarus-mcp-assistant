{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpRunProgram;

{ Running the project without the debugger, with its output and exit code (ADR-016).

  project_run arms a handler on the IDE's "run without debug, after building" hook and
  calls DoRunProjectWithoutDebug; the handler starts the program on pipes and takes
  the run over (Handled).  Unarmed, the handler does nothing, so the user's Run menu is
  unchanged.  One reader thread polls both pipes into capped buffers; the worker thread
  of the MCP call waits for the end of the program, or for its output.

  Main thread: McpRunLaunch.  Worker thread: McpRunFinish, project_run_output. }

{$mode objfpc}{$H+}

interface

uses
  fpjson;

{ Main thread.  Stores 'args' in the run parameters when given, builds and starts the
  program.  Answers success, launched and pid, or success=false and an error text. }
function McpRunLaunch(Args: TJSONObject; out Err: Boolean): string;

{ Worker thread.  LaunchText is McpRunLaunch's answer; when the program started, waits up
  to WaitSeconds for it to end and answers with its output and exit code.  AMaxLines > 0 keeps
  only the last AMaxLines lines of each stream (omitted_stdout_lines and omitted_stderr_lines
  say how many were left out). }
function McpRunFinish(const LaunchText: string; WaitSeconds: Integer;
  AMaxLines: Integer = 0): string;

implementation

uses
  Classes, SysUtils, SyncObjs, process, pipes, jsonparser, Controls, Forms,
  LazIDEIntf, ProjectIntf, MacroIntf, LazFileUtils, LazUTF8,
  {$IFDEF UNIX} BaseUnix, {$ENDIF}
  McpToolContext, McpHeapReport, McpProgress, McpProcess, McpReport;

const
  MaxBuffer = 256 * 1024;   { unread bytes kept per stream; the oldest are dropped }
  MaxWait = 300;
  MaxInput = 1024 * 1024;   { input queued for the program and not yet written }

type
  TRunThread = class;

  { Writes the queued input to the program's stdin.  A write blocks while the program
    does not read, which must not hold up the tool call or the output pump. }
  TFeeder = class(TThread)
  private
    FRun: TRunThread;
  protected
    procedure Execute; override;
  public
    constructor Create(ARun: TRunThread);
  end;

  TRunThread = class(TThread)
  private
    FProc      : TProcess;
    FFeed      : TFeeder;
    FInEvent   : TEvent;
    FInBuf     : string;      { queued for stdin }
    FInOpen    : Boolean;     { more input is accepted }
    FInClose   : Boolean;     { close stdin once the queue is written }
    FLock      : TCriticalSection;
    FOut, FErr : string;     { read from the pipes, not yet handed out }
    FTruncated : Boolean;
    FDone      : TEvent;
    FExitCode  : Integer;
    {$IFDEF UNIX}
    FStopped   : Boolean;     { Stop killed it }
    {$ENDIF}
    FGone      : Boolean;     { Unix: the process vanished without TProcess seeing it end }
    FPid       : Integer;
    function Pump(Stream: TInputPipeStream; var Buf: string): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(AProc: TProcess; AKeepInput: Boolean);
    destructor Destroy; override;
    procedure Take(out AOut, AErr: string; out ATruncated: Boolean);
    function Pending: Boolean;
    function PendingSize: Integer;
    function QueueInput(const S: string; ACloseAfter: Boolean; out Err: string): Boolean;
    function InputOpen: Boolean;
    function WaitDone(Ms: Integer): Boolean;
    procedure Stop;
    property Pid: Integer read FPid;
    property ExitCode: Integer read FExitCode;
  end;

  TLaunchHandler = class
  public
    Armed       : Boolean;
    LaunchError : string;
    Launched    : Boolean;
    HasStdin    : Boolean;    { project_run was given stdin text }
    StdinText   : string;
    KeepStdin   : Boolean;    { stdin stays open for project_run_input }
    function OnInit(Sender: TObject; var Handled: Boolean): TModalResult;
    procedure NotifyFinished;
  end;

var
  GLock    : TCriticalSection;
  GRun     : TRunThread;       { the latest run; kept after it ends, for its exit code }
  GHandler : TLaunchHandler;
  GHooked  : Boolean;

{ ── The run ──────────────────────────────────────────────────────────────── }

constructor TFeeder.Create(ARun: TRunThread);
begin
  FRun := ARun;
  inherited Create(False);
end;

procedure TFeeder.Execute;
var
  S: string;
  Close, Broken: Boolean;
begin
  Broken := False;
  while not Terminated do
  begin
    FRun.FInEvent.WaitFor(200);
    FRun.FInEvent.ResetEvent;
    repeat
      FRun.FLock.Enter;
      try
        S := FRun.FInBuf;
        FRun.FInBuf := '';
        Close := FRun.FInClose;
      finally
        FRun.FLock.Leave;
      end;
      if (S <> '') and not Broken then
      try
        FRun.FProc.Input.WriteBuffer(S[1], Length(S));
      except
        Broken := True;   { the program ended or closed its stdin }
      end;
    until S = '';
    if Close or Broken then
    begin
      FRun.FLock.Enter;
      try
        FRun.FInOpen := False;
      finally
        FRun.FLock.Leave;
      end;
      try
        McpCloseInput(FRun.FProc);
      except
      end;
      Exit;
    end;
    if FRun.WaitDone(0) then Exit;
  end;
end;

constructor TRunThread.Create(AProc: TProcess; AKeepInput: Boolean);
begin
  FProc := AProc;
  FPid  := Integer(AProc.ProcessID);
  FLock := TCriticalSection.Create;
  FDone := TEvent.Create(nil, True, False, '');
  FInEvent := TEvent.Create(nil, True, False, '');
  if AKeepInput then
  begin
    {$IFDEF UNIX}
    { a write to a pipe the program has closed must fail, not kill the IDE }
    fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
    {$ENDIF}
    FInOpen := True;
    FFeed := TFeeder.Create(Self);
  end;
  inherited Create(False);
end;

destructor TRunThread.Destroy;
begin
  if Assigned(FFeed) then
  begin
    FFeed.Terminate;
    FInEvent.SetEvent;
    FFeed.WaitFor;
    FFeed.Free;
  end;
  FInEvent.Free;
  FProc.Free;
  FDone.Free;
  FLock.Free;
  inherited Destroy;
end;

function TRunThread.Pump(Stream: TInputPipeStream; var Buf: string): Boolean;
var
  Avail, N, Old: Integer;
begin
  Result := False;
  while Stream.NumBytesAvailable > 0 do
  begin
    Avail := Stream.NumBytesAvailable;
    if Avail > 65536 then Avail := 65536;
    FLock.Enter;
    try
      Old := Length(Buf);
      SetLength(Buf, Old + Avail);
      N := Stream.Read(Buf[Old + 1], Avail);
      SetLength(Buf, Old + N);
      if Length(Buf) > MaxBuffer then
      begin
        Delete(Buf, 1, Length(Buf) - MaxBuffer);
        FTruncated := True;
      end;
    finally
      FLock.Leave;
    end;
    if N <= 0 then Break;
    Result := True;
  end;
end;

procedure TRunThread.Execute;
var
  Alive, Got: Boolean;
begin
  repeat
    Alive := FProc.Running;
    {$IFDEF UNIX}
    { a debugger attached to the process can reap its end before TProcess does: the
      process is gone (ESRCH = 3) although Running says otherwise }
    if Alive and (fpkill(FPid, 0) <> 0) and (fpgeterrno = 3) then
    begin
      Alive := False;
      FGone := True;
    end;
    {$ENDIF}
    Got := Pump(FProc.Output, FOut);
    if Pump(FProc.Stderr, FErr) then Got := True;
    if not Alive and not Got then Break;
    if not Got then Sleep(10);
  until False;
  if FGone then
    FExitCode := 137   { 128 + SIGKILL: reaped elsewhere, its status is lost }
  else
    FExitCode := Integer(FProc.ExitCode);
  {$IFDEF UNIX}
  { a killed process has no exit code of its own: the shell convention, 128 + signal }
  if FStopped and (FExitCode = 0) then FExitCode := 128 + SIGKILL;
  {$ENDIF}
  FDone.SetEvent;
  { the IDE's own run reports its end to the hooks on the main thread }
  if Assigned(GHandler) then
    Queue(@GHandler.NotifyFinished);
end;

{ The start of a character cut by the end of the buffer stays for the next read. }
function CompleteUtf8Length(const S: string): Integer;
var
  I, Need: Integer;
begin
  Result := Length(S);
  I := Length(S);
  while (I > 0) and (Length(S) - I < 3) and (Ord(S[I]) and $C0 = $80) do Dec(I);
  if I = 0 then Exit;
  case Ord(S[I]) of
    $C0..$DF: Need := 2;
    $E0..$EF: Need := 3;
    $F0..$F7: Need := 4;
  else
    Exit;
  end;
  if Length(S) - I + 1 < Need then Result := I - 1;
end;

procedure TRunThread.Take(out AOut, AErr: string; out ATruncated: Boolean);
var
  Ended: Boolean;
  Cut: Integer;
begin
  Ended := FDone.WaitFor(0) = wrSignaled;
  FLock.Enter;
  try
    Cut := Length(FOut);
    if not Ended then Cut := CompleteUtf8Length(FOut);
    AOut := Copy(FOut, 1, Cut);
    Delete(FOut, 1, Cut);
    Cut := Length(FErr);
    if not Ended then Cut := CompleteUtf8Length(FErr);
    AErr := Copy(FErr, 1, Cut);
    Delete(FErr, 1, Cut);
    ATruncated := FTruncated;
    FTruncated := False;
  finally
    FLock.Leave;
  end;
  { a program may write anything; the answer is JSON }
  UTF8FixBroken(AOut);
  UTF8FixBroken(AErr);
end;

function TRunThread.Pending: Boolean;
begin
  FLock.Enter;
  try
    Result := (FOut <> '') or (FErr <> '');
  finally
    FLock.Leave;
  end;
end;

function TRunThread.PendingSize: Integer;
begin
  FLock.Enter;
  try
    Result := Length(FOut) + Length(FErr);
  finally
    FLock.Leave;
  end;
end;

function TRunThread.InputOpen: Boolean;
begin
  FLock.Enter;
  try
    Result := FInOpen and not WaitDone(0);
  finally
    FLock.Leave;
  end;
end;

function TRunThread.QueueInput(const S: string; ACloseAfter: Boolean; out Err: string): Boolean;
begin
  Result := False;
  Err := '';
  FLock.Enter;
  try
    if WaitDone(0) then
      Err := 'The program has ended'
    else if not FInOpen then
      Err := 'The program''s stdin is closed. Start it with project_run stdin or ' +
             'keep_stdin_open=true to send it input'
    else if Length(FInBuf) + Length(S) > MaxInput then
      Err := 'Too much input is waiting to be read by the program (' +
             IntToStr(Length(FInBuf)) + ' bytes): it does not read its stdin'
    else begin
      FInBuf := FInBuf + S;
      if ACloseAfter then
      begin
        FInClose := True;
        FInOpen  := False;
      end;
      Result := True;
    end;
  finally
    FLock.Leave;
  end;
  if Result then FInEvent.SetEvent;
end;

function TRunThread.WaitDone(Ms: Integer): Boolean;
begin
  Result := FDone.WaitFor(Ms) = wrSignaled;
end;

procedure TRunThread.Stop;
begin
  if not WaitDone(0) then
  try
    {$IFDEF UNIX}
    FStopped := True;
    fpkill(FPid, SIGKILL);
    {$ELSE}
    FProc.Terminate(1);
    {$ENDIF}
  except
    { it ended meanwhile }
  end;
end;

function RunIsActive: Boolean;
begin
  Result := Assigned(GRun) and not GRun.WaitDone(0);
end;

{ ── Starting the program (main thread, inside the IDE's run) ─────────────── }

function RunMode(Proj: TLazProject): TAbstractRunParamsOptionsMode;
begin
  Result := Proj.RunParameters.Find(Proj.RunParameters.ActiveModeName);
  if Result = nil then
    Result := Proj.RunParameters.GetOrCreate('default');
end;

function Substitute(const S: string; out Ok: Boolean): string;
begin
  Result := S;
  Ok := Assigned(IDEMacros) and IDEMacros.SubstituteMacros(Result);
  if not Ok then Result := '';
end;

{ The program as the IDE would start it: target file, the active run mode's arguments,
  working directory and environment.  Not ported (ADR-016): HideIDEOnRun, a launching
  application, macOS bundles, console window placement. }
function StartProgram(out ErrMsg: string): TRunThread;
var
  Proj    : TLazProject;
  Mode    : TAbstractRunParamsOptionsMode;
  Exe, Dir, CmdLine, Line : string;
  Ok, Keep : Boolean;
  Params  : TStringList;
  Proc    : TProcess;
  I, P    : Integer;
begin
  Result := nil;
  ErrMsg := '';
  Proj := LazarusIDE.ActiveProject;
  if Proj = nil then
  begin
    ErrMsg := 'No active project';
    Exit;
  end;
  Exe := Substitute('$(TargetFile)', Ok);
  if not Ok or (Exe = '') then
  begin
    ErrMsg := 'The project has no target file';
    Exit;
  end;
  if not FileExists(Exe) then
  begin
    ErrMsg := 'The program was not found: ' + Exe;
    Exit;
  end;
  Mode := RunMode(Proj);
  CmdLine := Substitute(Mode.CmdLineParams, Ok);
  if not Ok then
  begin
    ErrMsg := 'The command-line parameters use an unknown macro: ' + Mode.CmdLineParams;
    Exit;
  end;
  Dir := Substitute(Mode.WorkingDirectory, Ok);
  if not Ok then
  begin
    ErrMsg := 'The working directory uses an unknown macro: ' + Mode.WorkingDirectory;
    Exit;
  end;
  if (Dir <> '') and not FilenameIsAbsolute(Dir) then
    Dir := CreateAbsolutePath(Dir, ExtractFilePath(Proj.ProjectInfoFile));
  if Dir = '' then
    Dir := ExtractFilePath(Exe);
  if not DirectoryExists(Dir) then
  begin
    ErrMsg := 'The working directory does not exist: ' + Dir;
    Exit;
  end;

  Params := TStringList.Create;
  Proc   := TProcess.Create(nil);
  try
    SplitCmdLineParams(CmdLine, Params);
    Proc.Executable       := Exe;
    Proc.Parameters.Assign(Params);
    Proc.CurrentDirectory := Dir;
    Proc.Options          := [poUsePipes, poNoConsole];
    { the IDE's environment rules: system variables unless switched off, then the
      overrides, an empty value removing the variable }
    if Mode.IncludeSystemVariables then
      for I := 1 to GetEnvironmentVariableCount do
        Proc.Environment.Add(GetEnvironmentString(I));
    for I := 0 to Mode.UserOverrides.Count - 1 do
    begin
      Line := Mode.UserOverrides[I];
      P := Pos('=', Line);
      if P < 2 then Continue;
      if Copy(Line, P + 1, MaxInt) = '' then
      begin
        if Proc.Environment.IndexOfName(Copy(Line, 1, P - 1)) >= 0 then
          Proc.Environment.Delete(Proc.Environment.IndexOfName(Copy(Line, 1, P - 1)));
      end else
        Proc.Environment.Values[Copy(Line, 1, P - 1)] := Copy(Line, P + 1, MaxInt);
    end;
    try
      Proc.Execute;
    except
      on E: Exception do
      begin
        ErrMsg := 'Could not start ' + Exe + ': ' + E.Message;
        Exit;
      end;
    end;
    Keep := Assigned(GHandler) and (GHandler.HasStdin or GHandler.KeepStdin);
    { without input, reading stdin ends at once instead of waiting }
    if not Keep then Proc.CloseInput;
    Result := TRunThread.Create(Proc, Keep);
    Proc := nil;   { the thread owns it }
    if Keep and GHandler.HasStdin then
      Result.QueueInput(GHandler.StdinText, not GHandler.KeepStdin, Line);
  finally
    Proc.Free;
    Params.Free;
  end;
end;

{ the IDE's init-run event: the signature is fixed, Sender is not needed }
{$PUSH}{$WARN 5024 OFF}
function TLaunchHandler.OnInit(Sender: TObject; var Handled: Boolean): TModalResult;
var
  Run: TRunThread;
begin
  Result := mrOK;
  if not Armed then Exit;
  Handled := True;
  Run := StartProgram(LaunchError);
  if Run = nil then
    Exit(mrCancel);
  GLock.Enter;
  try
    GRun := Run;
  finally
    GLock.Leave;
  end;
  Launched := True;
end;
{$POP}

procedure TLaunchHandler.NotifyFinished;
begin
  if Assigned(LazarusIDE) then
    LazarusIDE.DoCallRunFinishedHandler;
end;

{ ── project_run ──────────────────────────────────────────────────────────── }

{ A finished run is freed when the next one starts (its exit code is kept until then). }
procedure ReleaseFinishedRun;
var
  Old: TRunThread;
begin
  GLock.Enter;
  try
    Old := GRun;
    if Assigned(Old) and Old.WaitDone(0) then GRun := nil else Old := nil;
  finally
    GLock.Leave;
  end;
  if Assigned(Old) then
  begin
    Old.WaitFor;
    Old.Free;
  end;
end;

function McpRunLaunch(Args: TJSONObject; out Err: Boolean): string;
var
  Obj  : TJSONObject;
  Res  : TModalResult;
  Proj : TLazProject;
begin
  Err := False;
  if not Assigned(LazarusIDE) then
  begin
    Err := True;
    Exit('No IDE available');
  end;
  if RunIsActive then
  begin
    Err := True;
    Exit('A program started by project_run is still running (pid ' +
         IntToStr(GRun.Pid) + '): read it with project_run_output, or stop it with ' +
         'project_run_output stop=true');
  end;
  if Assigned(Args) and (Args.IndexOfName('args') >= 0) then
  begin
    Proj := LazarusIDE.ActiveProject;
    if not Assigned(Proj) then
    begin
      Err := True;
      Exit('No active project');
    end;
    { stored in the project's run parameters, so debug runs use them too }
    RunMode(Proj).CmdLineParams := Args.Get('args', '');
  end;
  ReleaseFinishedRun;
  if not GHooked then
  begin
    LazarusIDE.AddHandlerOnRunWithoutDebugInit(@GHandler.OnInit, True);
    GHooked := True;
  end;
  GHandler.LaunchError := '';
  GHandler.Launched    := False;
  GHandler.Armed       := True;
  GHandler.HasStdin    := Assigned(Args) and (Args.IndexOfName('stdin') >= 0);
  GHandler.StdinText   := '';
  if GHandler.HasStdin then GHandler.StdinText := Args.Get('stdin', '');
  GHandler.KeepStdin   := Assigned(Args) and Args.Get('keep_stdin_open', False);
  try
    Res := LazarusIDE.DoRunProjectWithoutDebug;
  finally
    GHandler.Armed     := False;
    GHandler.HasStdin  := False;
    GHandler.KeepStdin := False;
    GHandler.StdinText := '';
  end;
  Obj := TJSONObject.Create;
  try
    Obj.Add('success', GHandler.Launched);
    Obj.Add('launched', GHandler.Launched);
    if GHandler.Launched then
      Obj.Add('pid', GRun.Pid)
    else if GHandler.LaunchError <> '' then
      Obj.Add('error', GHandler.LaunchError)
    else if Res <> mrOK then
      Obj.Add('error', 'The build failed or was cancelled: see project_get_compiler_errors ' +
                       'and ide_get_messages');
    Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
end;

{ ── Reporting (worker thread) ────────────────────────────────────────────── }

function ReportJSON(Run: TRunThread; Launch: TJSONObject; AMaxLines: Integer): string;
var
  Obj, Heap: TJSONObject;
  SOut, SErr, CutOut, CutErr: string;
  OmitOut, OmitErr: Integer;
  Trunc: Boolean;
  Done: Boolean;
begin
  Done := Run.WaitDone(0);
  Run.Take(SOut, SErr, Trunc);
  { the heap report is read from the whole of stderr: the budget cuts what is shown }
  CutOut := McpCapLines(SOut, AMaxLines, OmitOut);
  CutErr := McpCapLines(SErr, AMaxLines, OmitErr);
  Obj := TJSONObject.Create;
  try
    if Assigned(Launch) then
      Obj.Add('success', True);
    Obj.Add('running', not Done);
    Obj.Add('pid', Run.Pid);
    if Done then
      Obj.Add('exit_code', Run.ExitCode);
    if Run.InputOpen then
      Obj.Add('stdin_open', True);
    Obj.Add('stdout', CutOut);
    Obj.Add('stderr', CutErr);
    if OmitOut > 0 then
      Obj.Add('omitted_stdout_lines', OmitOut);
    if OmitErr > 0 then
      Obj.Add('omitted_stderr_lines', OmitErr);
    if ParseHeapReport(SErr, Heap) then
      Obj.Add('heap_report', Heap);
    if Trunc then
      Obj.Add('truncated', True);
    Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
end;

function ClampWait(Seconds: Integer): Integer;
begin
  if Seconds < 0 then Seconds := 0;
  if Seconds > MaxWait then Seconds := MaxWait;
  Result := Seconds;
end;

function CurrentRun: TRunThread;
begin
  GLock.Enter;
  try
    Result := GRun;
  finally
    GLock.Leave;
  end;
end;

function McpRunFinish(const LaunchText: string; WaitSeconds: Integer;
  AMaxLines: Integer): string;
var
  Data: TJSONData;
  Run : TRunThread;
  Total, Waited : Integer;
begin
  Result := LaunchText;
  Data := nil;
  try
    try
      Data := GetJSON(LaunchText);
    except
      Exit;   { an error text, not the launch answer }
    end;
    if not (Data is TJSONObject) or not TJSONObject(Data).Get('launched', False) then
      Exit;
    Run := CurrentRun;
    if Run = nil then Exit;
    Total  := ClampWait(WaitSeconds) * 1000;
    Waited := 0;
    { a cancel ends the wait, not the program: it keeps running (project_run_output stop=true) }
    while (Waited < Total) and not Run.WaitDone(100) do
    begin
      Inc(Waited, 100);
      if McpCancelRequested then Break;
    end;
    Result := ReportJSON(Run, TJSONObject(Data), AMaxLines);
  finally
    Data.Free;
  end;
end;

{ ── project_run_output ───────────────────────────────────────────────────── }

const
  SCHEMA_RUN_OUTPUT =
    '{"type":"object","properties":{' +
    '"timeout_s":{"type":"integer","description":"Seconds to wait (0..300, default 0 = do not wait) ' +
    'for the program to end or write something"},' +
    '"stop":{"type":"boolean","description":"Terminate the program first"},' +
    '"max_output_lines":{"type":"integer","description":"Keep only the last N lines of ' +
    'stdout and of stderr (the lines before them are dropped, counted in omitted_stdout_lines and ' +
    'omitted_stderr_lines). Default and 0: all of it"}}}';

const
  SCHEMA_RUN_INPUT =
    '{"type":"object","properties":{' +
    '"stdin":{"type":"string","description":"Written to the program''s stdin as it is: ' +
    'end a line with \n"},' +
    '"close":{"type":"boolean","description":"Close stdin after the text: the program ' +
    'then reads end of file"},' +
    '"timeout_s":{"type":"integer","description":"Seconds to wait (0..300, default 0 = do not wait) ' +
    'for the program to end or answer"}}}';

function DispatchRunOutputTool(const Name: string; var Ctx: TMcpToolCall): Boolean;
var
  Run  : TRunThread;
  Wait, Waited, Last, I, MaxLines : Integer;
  Err  : string;
  IsInput : Boolean;
begin
  IsInput := Name = 'project_run_input';
  Result := IsInput or (Name = 'project_run_output');
  if not Result then Exit;
  Run := CurrentRun;
  if Run = nil then
  begin
    Ctx.Error  := True;
    Ctx.Result := 'No program has been started by project_run';
    Exit;
  end;
  if IsInput then
  begin
    if not Assigned(Ctx.Params) or
       ((Ctx.Params.Get('stdin', '') = '') and not Ctx.Params.Get('close', False)) then
    begin
      Ctx.Error  := True;
      Ctx.Result := 'Give text to send, or close=true';
      Exit;
    end;
    if not Run.QueueInput(Ctx.Params.Get('stdin', ''), Ctx.Params.Get('close', False), Err) then
    begin
      Ctx.Error  := True;
      Ctx.Result := Err;
      Exit;
    end;
  end
  else if Assigned(Ctx.Params) and Ctx.Params.Get('stop', False) then
  begin
    Run.Stop;
    Run.WaitDone(3000);
  end;
  Wait := 0;
  if Assigned(Ctx.Params) then
    Wait := ClampWait(Ctx.Params.Get('timeout_s', 0)) * 1000;
  Waited := 0;
  while (Waited < Wait) and not Run.WaitDone(0) and not Run.Pending and
        not McpCancelRequested do
  begin
    Sleep(50);
    Inc(Waited, 50);
  end;
  { an answer arrives in pieces: wait until it pauses, so one call gets it whole }
  if Wait > 0 then
    for I := 1 to 10 do
    begin
      Last := Run.PendingSize;
      Sleep(100);
      if Run.WaitDone(0) or (Run.PendingSize = Last) then Break;
    end;
  MaxLines := 0;
  if Assigned(Ctx.Params) then
    MaxLines := Ctx.Params.Get('max_output_lines', 0);
  Ctx.Result := ReportJSON(Run, nil, MaxLines);
end;

procedure RegisterRunSchemas(Tools: TJSONArray);
begin
  Tools.Add(MakeTool('project_run_output',
    'Output of the program started by project_run: what it wrote to stdout and stderr ' +
    'since the last read, and its exit_code once it has ended. timeout_s waits for the ' +
    'end of the program or for new output; stop=true terminates it. The last run is ' +
    'kept until the next project_run.',
    SCHEMA_RUN_OUTPUT, MCP_ANN_WRITE));
  Tools.Add(MakeTool('project_run_input',
    'Sends text to the stdin of the program started by project_run (which must have been ' +
    'started with stdin or keep_stdin_open=true), then, with timeout_s, returns what it ' +
    'wrote in answer, as project_run_output does. close=true ends its input. The text goes ' +
    'out as given: add the line ending yourself. A program that is waiting for input ' +
    'shows stdin_open: true and no exit_code.',
    SCHEMA_RUN_INPUT, MCP_ANN_WRITE));
end;

procedure Shutdown;
var
  Run: TRunThread;
begin
  Run := GRun;
  GRun := nil;
  if Assigned(Run) then
  begin
    Run.Stop;
    Run.WaitFor;
    Run.Free;
  end;
  if GHooked and Assigned(LazarusIDE) then
    LazarusIDE.RemoveHandlerOnRunWithoutDebugInit(@GHandler.OnInit);
  GHooked := False;
  TThread.RemoveQueuedEvents(TThreadMethod(@GHandler.NotifyFinished));
end;

initialization
  GLock    := TCriticalSection.Create;
  GHandler := TLaunchHandler.Create;
  RegisterMcpBlockingGroup(@DispatchRunOutputTool);
  RegisterMcpSchemas(@RegisterRunSchemas);

finalization
  Shutdown;
  GHandler.Free;
  GLock.Free;

end.

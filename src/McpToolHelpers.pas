{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpToolHelpers;

{ Standalone helper functions used by tool dispatch groups and HandleToolsCall.
  None of these touch the IDE main thread — they are safe to call from the
  server thread without Synchronize. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, LazFileUtils, FileUtil, fpjson, jsonparser;

{ Read the interface section of a Pascal unit (everything above 'implementation'). }
function McpGetUnitInterface(const FilePath: string; out IsError: Boolean): string;

{ Run lazbuild on a .lpk or .lpi (AClean: with -B) and return filtered compiler output. }
function McpRunLazbuild(const LpkPath: string; out IsError: Boolean;
  AClean: Boolean = False): string;

{ McpRunLazbuild as a JSON object (method, success, errors, output); errors are the compiler's
  "file(line,col) Error: text" lines. }
function McpLazbuildJSON(const LpkPath: string; out IsError: Boolean;
  AClean: Boolean = False): string;

{ project_build with project_file: lazbuild on that .lpi (relative to AProjDir), as McpLazbuildJSON
  answers.  The open project is not touched.  An error text, IsError, when it is not an existing
  .lpi. }
function McpBuildProjectFile(const AFile, AProjDir: string; out IsError: Boolean): string;

{ '' when ASuite and AEnv of ide_run_tests are usable, else what is wrong with them. }
function McpTestArgsError(const ASuite: string; AEnv: TJSONObject): string;

{ Compile and run the FPCUnit test project at ResolvedLpi (must be non-empty
  and fully resolved by the caller).  ASuite runs one suite or test (--suite=)
  instead of all; AEnv (name: string value) is added to the program's
  environment.  AEnv may be nil.  AMaxLines > 0 shows only the last AMaxLines lines of the
  output (omitted_output_lines says how many were left out); the counts are read from all of it. }
function McpRunTests(const ResolvedLpi, JUnitOut, ASuite: string; AEnv: TJSONObject;
  out IsError: Boolean; AMaxLines: Integer = 0): string;

type
  { Fills ALines with the text of an open editor and returns True; False
    when the file isn't open, so it is read from disk. }
  TMcpReadLines = function(const AFileName: string; ALines: TStrings): Boolean;

const
  MCP_SEARCH_MAX_MATCHES = 500;

{ Search all files listed in FileListJSON (JSON array of paths) for Query,
  case-insensitively.  A JSON array of objects with file, line and text;
  past MCP_SEARCH_MAX_MATCHES it ends with one with truncated and
  max_matches. }
function McpDoSearchInProject(const FileListJSON, Query: string;
  AReadLines: TMcpReadLines = nil): string;

{ TODO/FIXME/DONE comments in the given files, as a JSON array. }
function McpDoListTodos(const FileListJSON: string; AIncludeDone: Boolean): string;

{ Convert a 1-based byte offset in S to 1-based (ALine, ACol). }
procedure McpOffsetToLineCol(const S: string; Offset: Integer;
                             out ALine, ACol: Integer);

{ Call before LazarusIDE.DoOpenEditorFile.  The IDE answers a missing file
  with a modal "File not found", and asks its file cache, which can still
  say missing for a file created outside the IDE after it was deleted.
  False (with AErr) when the file is not on disk; otherwise its cache entry
  is renewed. }
function McpCheckFileToOpen(const AFileName: string; out AErr: string): Boolean;

{ The folders a tool may create or change a file in: the active project's directory, the folder of
  every loaded package except those that ship with Lazarus (under $(LazarusDir), unless the project
  itself is there), the git working tree that holds either of those (a package's tests and
  docs sit above its source folder), and the system temp folder.  Without this a client, local
  or on another machine, could write anywhere the IDE's user can. }
procedure McpWritableRoots(ARoots: TStrings);

{ What limited mode lets a tool read besides the allowed folders: the open project, the loaded
  packages, the Lazarus folder, the FPC sources, the temp folder (ADR-034). }
procedure McpReadableRoots(ARoots: TStrings);

{ The open project's folder, '' without one: where limited mode takes a relative path from }
function McpBaseDir: string;

{ True when AFileName (absolute) may be written: inside McpWritableRoots, and not inside a .git
  folder (its hooks run code).  Else False with the reason. }
function McpCheckWritable(const AFileName: string; out AErr: string): Boolean;

{ The same for a folder a tool changes things in (a git working directory, the folder of a new
  package): the folder itself counts as inside a root.  '' means the folder the git tools use
  when work_dir is not given (the project's, else the active editor's). }
function McpCheckWritableFolder(const ADir: string; out AErr: string): Boolean;

{ The same for a package's .lpk, named by AName (a loaded package) or by ALpk.  A name that is not
  loaded passes: the tool reports it. }
function McpCheckPackageWritable(const AName, ALpk: string; out AErr: string): Boolean;

implementation

uses
  LazIDEIntf, ProjectIntf, PackageIntf, MacroIntf, SrcEditorIntf, McpUtils,
  McpLimitedMode, McpProcess, McpProgress, McpMessages, McpReport, IDEExternToolIntf, Forms;

procedure AddRoot(ARoots: TStrings; const ADir: string);
var
  R : string;
begin
  if ADir = '' then Exit;
  if ARoots.IndexOf(ADir) < 0 then ARoots.Add(ADir);
  R := McpRepoRoot(ADir);
  if (R <> '') and (ARoots.IndexOf(R) < 0) then ARoots.Add(R);
end;

function LazarusDirectory: string;
begin
  Result := '$(LazarusDir)';
  if not Assigned(IDEMacros) or not IDEMacros.SubstituteMacros(Result) then
    Result := '';
end;

procedure McpWritableRoots(ARoots: TStrings);
var
  I        : Integer;
  Proj     : string = '';
  LazDir   : string;
  Dir      : string;
begin
  if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
     (LazarusIDE.ActiveProject.ProjectInfoFile <> '') then
  begin
    Proj := ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile);
    AddRoot(ARoots, Proj);
  end;
  { The packages that come with Lazarus (LCL, IDEIntf, ...) are not the user's to change, unless
    the open project is itself inside the Lazarus folder: then it is the anchor. }
  LazDir := LazarusDirectory;
  if (LazDir <> '') and (Proj <> '') and McpPathIsUnder(Proj, LazDir) then LazDir := '';
  for I := 0 to PackageEditingInterface.GetPackageCount - 1 do
  begin
    Dir := PackageEditingInterface.GetPackages(I).DirectoryExpanded;
    if (LazDir <> '') and McpPathIsUnder(Dir, LazDir) then Continue;
    AddRoot(ARoots, Dir);
  end;
  { limited mode: a root counts only inside an allowed folder }
  if McpLimitedOn then
    for I := ARoots.Count - 1 downto 0 do
      if not McpInAllowedFolders(ARoots[I]) then ARoots.Delete(I);
  ARoots.Add(GetTempDir(False));
end;

procedure McpReadableRoots(ARoots: TStrings);
var
  I   : Integer;
  S   : string;
  Dir : string;
begin
  if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
     (LazarusIDE.ActiveProject.ProjectInfoFile <> '') then
    AddRoot(ARoots, ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile));
  for I := 0 to PackageEditingInterface.GetPackageCount - 1 do
  begin
    Dir := PackageEditingInterface.GetPackages(I).DirectoryExpanded;
    if Dir <> '' then ARoots.Add(Dir);
  end;
  S := LazarusDirectory;
  if S <> '' then ARoots.Add(S);
  S := '$(FPCSrcDir)';
  if Assigned(IDEMacros) and IDEMacros.SubstituteMacros(S) and (S <> '') then ARoots.Add(S);
  ARoots.Add(GetTempDir(False));
end;

function McpBaseDir: string;
begin
  Result := '';
  if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
     (LazarusIDE.ActiveProject.ProjectInfoFile <> '') then
    Result := ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile);
end;

{ the IDE's own settings folder: the options of the plugin (which hold limited mode), the IDE's
  (external tools, which run programs) and the tokens' hashes.  No tool writes there, in any
  mode. }
function InConfigFolder(const AReal: string): Boolean;
var
  Cfg : string;
begin
  Result := False;
  if not Assigned(LazarusIDE) then Exit;
  Cfg := LazarusIDE.GetPrimaryConfigPath;
  if Cfg <> '' then Result := McpPathIsUnder(AReal, McpRealPath(Cfg));
end;

function McpCheckWritable(const AFileName: string; out AErr: string): Boolean;
var
  Item, Real : string;
  Roots : TStringList;
begin
  AErr := '';
  if not FilenameIsAbsolute(AFileName) then
  begin
    AErr := 'Give an absolute path: ' + AFileName;
    Exit(False);
  end;
  Real := McpRealPath(AFileName);   { where it really is: links and short names resolved }
  if McpPathHasSegment(AFileName, '.git') or McpPathHasSegment(Real, '.git') then
  begin
    AErr := 'Refused: nothing is written inside a .git folder (hooks run code)';
    Exit(False);
  end;
  if InConfigFolder(Real) then
  begin
    AErr := 'Refused: nothing is written in the IDE''s settings folder (it holds the options, ' +
            'including what limits the tools, and what the IDE runs)';
    Exit(False);
  end;
  Roots := TStringList.Create;
  try
    McpWritableRoots(Roots);
    for Item in Roots do
      if McpPathIsUnder(Real, McpRealPath(Item)) then Exit(True);
    AErr := 'Refused: ' + AFileName + ' is outside the folders files may be changed in (the project ' +
      'directory, the folder of a loaded package that is not part of Lazarus, the git working tree holding either, the temp folder):';
    for Item in Roots do
      AErr := AErr + ' ' + Item;
    if McpLimitedOn then
      AErr := AErr + '. Limited mode is on: only folders inside ' + McpLimitFoldersText +
              ' count, set by the user in Tools > Options > MCP Assistant';
  finally
    Roots.Free;
  end;
  Result := False;
end;

function McpCheckWritableFolder(const ADir: string; out AErr: string): Boolean;
var
  Dir, Probe : string;
  Ed         : TSourceEditorInterface;
begin
  AErr := '';
  Dir := ADir;
  if Dir = '' then
  begin
    { the folder the git tools fall back to }
    if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
       (LazarusIDE.ActiveProject.ProjectInfoFile <> '') then
      Dir := ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile)
    else if Assigned(SourceEditorManagerIntf) then
    begin
      Ed := SourceEditorManagerIntf.ActiveEditor;
      if (Ed <> nil) and FilenameIsAbsolute(Ed.FileName) then
        Dir := ExtractFilePath(Ed.FileName);
    end;
    if Dir = '' then Exit(True);   { nothing to work in: the tool reports it }
  end;
  if not FilenameIsAbsolute(Dir) then
  begin
    AErr := 'Give an absolute path: ' + Dir;
    Exit(False);
  end;
  { a file in the folder stands for the folder: the roots contain it, or they do not }
  Probe := IncludeTrailingPathDelimiter(McpNormalizePath(Dir)) + '_';
  Result := McpCheckWritable(Probe, AErr);
  if not Result then
    AErr := StringReplace(AErr, Probe, ExcludeTrailingPathDelimiter(Dir), [rfReplaceAll]);
end;

function McpCheckPackageWritable(const AName, ALpk: string; out AErr: string): Boolean;
var
  F   : string;
  Pkg : TIDEPackage;
begin
  AErr := '';
  F := ALpk;
  if F = '' then
  begin
    Pkg := PackageEditingInterface.FindPackageWithName(AName);
    if Pkg <> nil then F := Pkg.Filename;
  end;
  if F = '' then Exit(True);
  Result := McpCheckWritable(F, AErr);
end;

function McpCheckFileToOpen(const AFileName: string; out AErr: string): Boolean;
begin
  AErr   := '';
  Result := FileExists(AFileName) and not DirectoryExists(AFileName);
  if Result then
    InvalidateFileStateCache(AFileName)
  else
  begin
    AErr := 'File not found: ' + AFileName;
    { an unsaved project (the IDE's default one) has files only in the IDE }
    if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
       (LazarusIDE.ActiveProject.ProjectInfoFile = '') then
      AErr := AErr + '. The active project has not been saved, so its files exist only in ' +
              'the IDE: create a project with project_create or open one with project_open';
  end;
end;

{ ── Unit interface extractor ─────────────────────────────────────────────── }

function McpGetUnitInterface(const FilePath: string; out IsError: Boolean): string;
var
  Lines : TStringList;
  I     : Integer;
  ULine : string;
begin
  IsError := False;
  if not FileExists(FilePath) then
  begin
    IsError := True;
    Result  := 'Error: file not found: ' + FilePath;
    Exit;
  end;
  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(FilePath);
      for I := 0 to Lines.Count - 1 do
      begin
        ULine := Trim(LowerCase(Lines[I]));
        if (ULine = 'implementation') or
           (Copy(ULine, 1, 15) = 'implementation ') or
           (Copy(ULine, 1, 15) = 'implementation{') then
        begin
          while Lines.Count > I do
            Lines.Delete(Lines.Count - 1);
          Result := Lines.Text;
          Exit;
        end;
      end;
      Result := Lines.Text; // no implementation keyword — return everything
    except
      on E: Exception do
      begin
        IsError := True;
        Result  := 'Error reading file: ' + E.Message;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

{ ── lazbuild output filter ───────────────────────────────────────────────── }

{ On success: keep only Error/Warning/Hint lines + the "N lines compiled" summary.
  On failure: return everything so the full error context is visible. }
function FilterLazbuildOutput(const Raw: string; IsError: Boolean): string;
var
  Item : string;
  Lines : TStringList;
  Line  : string;
begin
  if Raw = '' then Exit('(no output)');
  if IsError then Exit(Raw);
  Lines := TStringList.Create;
  try
    Lines.Text := Raw;
    Result := '';
    for Item in Lines do
    begin
      Line := Item;
      if (Pos(') Error:',   Line) > 0) or
         (Pos(') Warning:', Line) > 0) or
         (Pos(') Hint:',    Line) > 0) or
         (Pos('lines compiled', Line) > 0) then
        Result := Result + Line + LineEnding;
    end;
    if Result = '' then Result := '(compiled clean, no diagnostics)';
  finally
    Lines.Free;
  end;
end;

{ ── lazbuild runner ──────────────────────────────────────────────────────── }

{ lazbuild next to the running IDE, else on PATH.  A Linux IDE rebuilt by the
  user runs from ~/.lazarus/bin, which has no lazbuild. }
function LazbuildPath: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) +
            'lazbuild' + GetExeExt;
  if not FileExists(Result) and (FindDefaultExecutablePath('lazbuild') <> '') then
    Result := FindDefaultExecutablePath('lazbuild');
end;

{ The config folder this IDE runs with, as lazbuild's --pcp argument; empty when the IDE does not
  say.  Without it lazbuild reads its own default folder, and two Lazarus installs mix their
  settings and package links (a question dialog stops the build). }
function LazbuildPcpArg: string;
begin
  Result := '';
  if Assigned(LazarusIDE) and (LazarusIDE.GetPrimaryConfigPath <> '') then
    Result := '--pcp=' + ExcludeTrailingPathDelimiter(LazarusIDE.GetPrimaryConfigPath);
end;

function McpLazbuildJSON(const LpkPath: string; out IsError: Boolean;
  AClean: Boolean = False): string;
var
  Item : string;
  Text, S : string;
  Lines   : TStringList;
  Obj, E  : TJSONObject;
  Errors  : TJSONArray;
  P, Q    : Integer;
  Pos1    : string;
  Parts   : TStringList;
begin
  Text := McpRunLazbuild(LpkPath, IsError, AClean);
  Obj := TJSONObject.Create;
  Errors := TJSONArray.Create;
  Lines := TStringList.Create;
  try
    Lines.Text := Text;
    for Item in Lines do
    begin
      S := Item;
      P := Pos(') Error: ', S);
      if P = 0 then P := Pos(') Fatal: ', S);
      if P = 0 then Continue;
      E := TJSONObject.Create;
      Q := P;
      while (Q > 0) and (S[Q] <> '(') do Dec(Q);
      E.Add('file', Copy(S, 1, Q - 1));
      Pos1 := Copy(S, Q + 1, P - Q - 1);
      Parts := TStringList.Create;
      try
        Parts.CommaText := Pos1;
        if Parts.Count > 0 then E.Add('line', StrToIntDef(Parts[0], 0));
        if Parts.Count > 1 then E.Add('column', StrToIntDef(Parts[1], 0));
      finally
        Parts.Free;
      end;
      E.Add('message', Trim(Copy(S, P + 9, MaxInt)));
      Errors.Add(E);
    end;
    Obj.Add('method',  'lazbuild');
    Obj.Add('success', not IsError);
    Obj.Add('errors',  Errors); Errors := nil;
    Obj.Add('output',  Text);
    Result := Obj.AsJSON;
  finally
    Errors.Free;
    Lines.Free;
    Obj.Free;
  end;
end;

function McpRunLazbuild(const LpkPath: string; out IsError: Boolean;
  AClean: Boolean = False): string;
var
  LazbuildExe : string;
  Args        : TStringArray = nil;
  Code        : Integer;
  Ended       : TMcpRunEnd;
begin
  IsError := False;
  LazbuildExe := LazbuildPath;
  if not FileExists(LazbuildExe) then
  begin
    IsError := True;
    Result  := 'lazbuild not found at: ' + LazbuildExe;
    Exit;
  end;

  if LazbuildPcpArg <> '' then
    McpAddArg(Args, LazbuildPcpArg);
  if AClean then
    McpAddArg(Args, '-B');   { rebuild everything }
  McpAddArg(Args, LpkPath);
  Ended   := McpRunCapture(LazbuildExe, Args, '', Result, Code);
  IsError := (Ended <> reExited) or (Code <> 0);
  Result  := FilterLazbuildOutput(Result, IsError);
end;

{ ── FPCUnit summary parser ───────────────────────────────────────────────── }

{ Parse the FPCUnit plain-text summary line:
    Time:HH.SSS N:X E:X F:X I:X
  Returns True if the line was found; fills out-params. }
function ParseFPCUnitSummary(const Output: string;
  out Total, Errors, Failures, Ignored: Integer): Boolean;
var
  Lines : TStringList;
  I     : Integer;
  Line  : string;

  function ReadInt(const S, Key: string): Integer;
  var
    K, E : Integer;
  begin
    K := Pos(Key, S);
    if K = 0 then Exit(-1);
    Inc(K, Length(Key));
    E := K;
    while (E <= Length(S)) and (S[E] in ['0'..'9']) do Inc(E);
    Result := StrToIntDef(Copy(S, K, E - K), -1);
  end;

begin
  Result   := False;
  Total    := 0;
  Errors   := 0;
  Failures := 0;
  Ignored  := 0;
  Lines    := TStringList.Create;
  try
    Lines.Text := Output;
    for I := 0 to Lines.Count - 1 do
    begin
      Line := Lines[I];
      if (Pos(' N:', Line) > 0) and (Pos(' E:', Line) > 0) and
         (Pos(' F:', Line) > 0) and (Pos(' I:', Line) > 0) then
      begin
        Total    := ReadInt(Line, 'N:');
        Errors   := ReadInt(Line, 'E:');
        Failures := ReadInt(Line, 'F:');
        Ignored  := ReadInt(Line, 'I:');
        Result := (Total >= 0);
        if Result then Exit;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

{ ── Test runner ──────────────────────────────────────────────────────────── }

function McpTestArgsError(const ASuite: string; AEnv: TJSONObject): string;
var
  I, J : Integer;
  N    : string;
  En   : TJSONEnum;
begin
  Result := '';
  for I := 1 to Length(ASuite) do
    if not (ASuite[I] in ['A'..'Z', 'a'..'z', '0'..'9', '_', '.']) then
      Exit('suite must be a test class or Class.Test name (letters, digits, _ and .)');
  if not Assigned(AEnv) then Exit;
  if AEnv.Count > 32 then Exit('env: at most 32 variables');
  for En in AEnv do
  begin
    N := En.Key;
    if (N = '') or (N[1] in ['0'..'9']) then
      Exit('env: "' + N + '" is not a variable name');
    for J := 1 to Length(N) do
      if not (N[J] in ['A'..'Z', 'a'..'z', '0'..'9', '_']) then
        Exit('env: "' + N + '" is not a variable name');
    if En.Value.JSONType <> jtString then
      Exit('env: the value of ' + N + ' must be a string');
  end;
end;

type
  { a line for the Messages window, made on the request thread, added on the main one }
  TTestsPaneLine = class
    Text : string;
    procedure AddAsync(Data: PtrInt);
  end;

{ QueueAsyncCall fixes the signature; Data is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TTestsPaneLine.AddAsync(Data: PtrInt);
begin
  try
    McpAddMessage(mluProgress, Text);
  finally
    Free;
  end;
end;
{$POP}

threadvar
  GTestsLineAt : QWord;

{ The test program says which test it is at ("212/608 TTestX.TestY"): a line in the Messages window
  every 10 s, and the first at once, so a run that takes minutes shows where it is. }
procedure TestsProgressLine(const AMessage: string);
var
  L : TTestsPaneLine;
begin
  if (GTestsLineAt <> 0) and (GetTickCount64 - GTestsLineAt < 10000) then Exit;
  GTestsLineAt := GetTickCount64;
  L := TTestsPaneLine.Create;
  L.Text := 'tests: ' + AMessage;
  Application.QueueAsyncCall(@L.AddAsync, 0);
end;

{ RunOut without the lines the test program wrote for the progress }
function WithoutProgressLines(const AOutput: string): string;
var
  Lines : TStringList;
  I     : Integer;
begin
  if Pos(McpProgressMark, AOutput) = 0 then Exit(AOutput);
  Lines := TStringList.Create;
  try
    Lines.Text := AOutput;
    for I := Lines.Count - 1 downto 0 do
      if Copy(Lines[I], 1, Length(McpProgressMark)) = McpProgressMark then
        Lines.Delete(I);
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

function McpRunTests(const ResolvedLpi, JUnitOut, ASuite: string; AEnv: TJSONObject;
  out IsError: Boolean; AMaxLines: Integer): string;
var
  LazbuildExe : string;
  TestExe     : string;
  BuildOut    : string;
  RunOut      : string;
  ShownOut    : string;
  Omitted     : Integer;
  Args        : TStringArray = nil;
  Env         : TStringArray = nil;
  Code        : Integer;
  Total, Errors, Failures, Ignored : Integer;
  Parsed      : Boolean;
  Obj         : TJSONObject;
  En          : TJSONEnum;
begin
  IsError := False;
  LazbuildExe := LazbuildPath;
  if not FileExists(LazbuildExe) then
  begin
    IsError := True;
    Result  := 'lazbuild not found at: ' + LazbuildExe;
    Exit;
  end;

  if not FileExists(ResolvedLpi) then
  begin
    IsError := True;
    Result  := 'Test project not found: ' + ResolvedLpi;
    Exit;
  end;

  // Step 1: compile.
  if LazbuildPcpArg <> '' then
    McpAddArg(Args, LazbuildPcpArg);
  McpAddArg(Args, ResolvedLpi);
  IsError := (McpRunCapture(LazbuildExe, Args, '', BuildOut, Code) <> reExited) or (Code <> 0);

  if IsError then
  begin
    Obj := TJSONObject.Create;
    try
      Obj.Add('compiled', False);
      Obj.Add('run',      False);
      ShownOut := McpCapLines(BuildOut, AMaxLines, Omitted);
      Obj.Add('output',   ShownOut);
      if Omitted > 0 then
        Obj.Add('omitted_output_lines', Omitted);
      Result := Obj.AsJSON;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  // Step 2: run.
  TestExe := ChangeFileExt(ResolvedLpi, GetExeExt);
  if not FileExists(TestExe) then
    TestExe := ChangeFileExt(ResolvedLpi, '') + GetExeExt;

  if not FileExists(TestExe) then
  begin
    IsError := True;
    Obj := TJSONObject.Create;
    try
      Obj.Add('compiled', True);
      Obj.Add('run',      False);
      Obj.Add('output',   'Compiled but binary not found at: ' + TestExe);
      Result := Obj.AsJSON;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  Args := nil;
  if Assigned(AEnv) then
    for En in AEnv do
      McpAddArg(Env, En.Key + '=' + En.Value.AsString);
  if ASuite <> '' then
    McpAddArg(Args, '--suite=' + ASuite)
  else
    McpAddArg(Args, '--all');
  McpAddArg(Args, '--format=plain');
  if JUnitOut <> '' then
    McpAddArg(Args, '--junit-out=' + JUnitOut);
  { a non-zero exit is test failures, not a tool error }
  GTestsLineAt := 0;
  McpProgressSetHook(@TestsProgressLine);
  try
    McpRunCapture(TestExe, Args, '', RunOut, Code, 0, '', Env);
  finally
    McpProgressSetHook(nil);
  end;
  RunOut := WithoutProgressLines(RunOut);

  Parsed := ParseFPCUnitSummary(RunOut, Total, Errors, Failures, Ignored);

  Obj := TJSONObject.Create;
  try
    Obj.Add('test_project', ResolvedLpi);
    if ASuite <> '' then
      Obj.Add('suite', ASuite);
    Obj.Add('compiled', True);
    Obj.Add('run',      True);
    if Parsed then
    begin
      Obj.Add('total',    Total);
      Obj.Add('errors',   Errors);
      Obj.Add('failures', Failures);
      Obj.Add('ignored',  Ignored);
      Obj.Add('passed',   (Errors = 0) and (Failures = 0));
    end;
    if JUnitOut <> '' then
      Obj.Add('junit_out', JUnitOut);
    ShownOut := McpCapLines(RunOut, AMaxLines, Omitted);
    Obj.Add('output', ShownOut);
    if Omitted > 0 then
      Obj.Add('omitted_output_lines', Omitted);
    Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
  IsError := False;
end;

function McpBuildProjectFile(const AFile, AProjDir: string; out IsError: Boolean): string;
var
  Lpi : string;
begin
  IsError := True;
  Lpi := AFile;
  if not FilenameIsAbsolute(Lpi) and (AProjDir <> '') then
    Lpi := CreateAbsolutePath(Lpi, AProjDir);
  if not SameText(ExtractFileExt(Lpi), '.lpi') then
    Exit('project_file must be a .lpi file: ' + AFile);
  if not FileExists(Lpi) then
    Exit('project_file not found: ' + Lpi);
  Result := McpLazbuildJSON(Lpi, IsError);
end;

{ ── Project-wide text search ─────────────────────────────────────────────── }

function McpDoSearchInProject(const FileListJSON, Query: string;
  AReadLines: TMcpReadLines): string;
var
  En : TJSONEnum;
  FileList : TJSONArray;
  Results  : TJSONArray;
  Match    : TJSONObject;
  Lines    : TStringList;
  FilePath : string;
  Q        : string;
  J        : Integer;
begin
  if Query = '' then
    Exit('{"error":"query argument required"}');

  Q       := LowerCase(Query);
  Results := TJSONArray.Create;
  Lines   := TStringList.Create;
  try
    FileList := TJSONArray(GetJSON(FileListJSON));
    try
      for En in FileList do
      begin
        FilePath := En.Value.AsString;
        try
          { an open editor's text, unsaved changes included }
          if not (Assigned(AReadLines) and AReadLines(FilePath, Lines)) then
          begin
            if not FileExists(FilePath) then Continue;
            Lines.LoadFromFile(FilePath);
          end;
          for J := 0 to Lines.Count - 1 do
            if Pos(Q, LowerCase(Lines[J])) > 0 then
            begin
              if Results.Count >= MCP_SEARCH_MAX_MATCHES then
              begin
                Match := TJSONObject.Create;
                Match.Add('truncated',   True);
                Match.Add('max_matches', MCP_SEARCH_MAX_MATCHES);
                Results.Add(Match);
                Break;
              end;
              Match := TJSONObject.Create;
              Match.Add('file', FilePath);
              Match.Add('line', J + 1);
              Match.Add('text', Trim(Lines[J]));
              Results.Add(Match);
            end;
        except
          // skip unreadable files
        end;
        if Results.Count > MCP_SEARCH_MAX_MATCHES then Break;
      end;
    finally
      FileList.Free;
    end;
    Result := Results.AsJSON;
  finally
    Lines.Free;
    Results.Free;
  end;
end;

{ ── ToDo list scanner ────────────────────────────────────────────────────── }

{ Same markers the IDE's ToDo List understands (TODO and #todo, DONE and
  #done in brace comments) plus // TODO and FIXME comments. }
function McpDoListTodos(const FileListJSON: string; AIncludeDone: Boolean): string;
const
  Markers : array[0..9] of string = (
    '{ todo', '{todo', '{#todo', '{ #todo', '// todo', '//todo', '(* todo',
    'fixme', '{ done', '{#done');
var
  En : TJSONEnum;
  FileList : TJSONArray;
  Results  : TJSONArray;
  Item     : TJSONObject;
  Lines    : TStringList;
  FilePath : string;
  L        : string;
  Kind     : string;
  J, M     : Integer;
begin
  Results := TJSONArray.Create;
  Lines   := TStringList.Create;
  try
    FileList := TJSONArray(GetJSON(FileListJSON));
    try
      for En in FileList do
      begin
        FilePath := En.Value.AsString;
        if not FileExists(FilePath) then Continue;
        try
          Lines.LoadFromFile(FilePath);
        except
          Continue;  { skip unreadable files }
        end;
        for J := 0 to Lines.Count - 1 do
        begin
          L := LowerCase(Lines[J]);
          for M := Low(Markers) to High(Markers) do
            if Pos(Markers[M], L) > 0 then
            begin
              if M >= 8 then Kind := 'done'
              else if M = 7 then Kind := 'fixme'
              else Kind := 'todo';
              if (Kind = 'done') and not AIncludeDone then Break;
              Item := TJSONObject.Create;
              Item.Add('file', FilePath);
              Item.Add('line', J + 1);
              Item.Add('kind', Kind);
              Item.Add('text', Trim(Lines[J]));
              Results.Add(Item);
              Break;
            end;
        end;
      end;
    finally
      FileList.Free;
    end;
    Result := Results.AsJSON;
  finally
    Lines.Free;
    Results.Free;
  end;
end;

{ ── Offset-to-line/col helper ────────────────────────────────────────────── }

procedure McpOffsetToLineCol(const S: string; Offset: Integer;
                             out ALine, ACol: Integer);
var
  K : Integer;
begin
  ALine := 1;
  ACol  := 1;
  for K := 1 to Offset - 1 do
  begin
    if S[K] = #10 then begin Inc(ALine); ACol := 1; end
    else if S[K] <> #13 then Inc(ACol);
  end;
end;

end.

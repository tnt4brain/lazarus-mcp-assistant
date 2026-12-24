{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit TGitReturn;

{ TTestGitReturn — git_serve incoming, discard and discard_all (ADR-035 amendment 2, decision 6).

  The receiving service itself is tested in TGitServeTests (TTestGitServe); here only what the
  tool does with the refs that arrived: list them, and delete them without ever reaching
  anything outside refs/mcp/incoming/.  Each test works in a throwaway repository.

  Requires a running MCP server (with these tools) and git. }

{$mode objfpc}{$H+}

interface

uses
  fpcunit, testregistry, THttpHelper, McpUtils;

type
  TTestGitReturn = class(TTestCase)
  private
    FDir : string;
    function Git(const AArgs: array of string): string;
    function GitFails(const AArgs: array of string): Boolean;
    function Tool(const AArgs: string): string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestIncomingListsWhatArrived;
    procedure TestIncomingIsEmptyWithoutRefs;
    procedure TestDiscardDeletesOnlyThatRef;
    procedure TestDiscardAllLeavesBranchesAndTags;
    procedure TestDiscardRefusesNamesOutsideTheNamespace;
    procedure TestDiscardOfAMissingNameIsAnError;
  end;

implementation

uses
  Classes, SysUtils, FileUtil, Process, fpjson, jsonparser;

function IsError(const T: string): Boolean;
begin
  Result := (Pos('TOOL ERROR', T) = 1) or (Pos('RPC ERROR', T) = 1) or (Pos('HTTP ', T) = 1);
end;

function ResultObject(const T: string): TJSONObject;
var
  D : TJSONData;
begin
  D := GetJSON(Copy(T, Pos('{', T), MaxInt));
  if not (D is TJSONObject) then
  begin
    D.Free;
    raise Exception.Create('not a JSON object: ' + T);
  end;
  Result := TJSONObject(D);
end;

function TTestGitReturn.Git(const AArgs: array of string): string;
var
  O : string;
begin
  if not RunCommandInDir(FDir, 'git', AArgs, O, [poNoConsole], swoHide) then
    Fail('git ' + AArgs[0] + ' failed: ' + O);
  Result := Trim(O);
end;

function TTestGitReturn.GitFails(const AArgs: array of string): Boolean;
var
  O : string;
begin
  Result := not RunCommandInDir(FDir, 'git', AArgs, O, [poNoConsole], swoHide);
end;

function TTestGitReturn.Tool(const AArgs: string): string;
begin
  Result := CallToolText('git_serve', '{' + AArgs + ',"work_dir":' + JsonStr(FDir) + '}', []);
end;

procedure TTestGitReturn.SetUp;
var
  O : string;
begin
  { a folder per test, new each run: git's read-only object files can outlive
    DeleteDirectory on Windows }
  FDir := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'mcpgitreturn' + PathDelim +
    TestName + IntToStr(GetTickCount64) + PathDelim;
  ForceDirectories(FDir);
  if not RunCommandInDir(FDir, 'git', ['init', '-q'], O, [poNoConsole], swoHide) then
    Ignore('git not usable here: ' + O);
  Git(['symbolic-ref', 'HEAD', 'refs/heads/trunk']);
  Git(['config', 'user.name', 'MCP Test']);
  Git(['config', 'user.email', 'mcp@test.invalid']);
  Git(['config', 'core.autocrlf', 'false']);
  with TStringList.Create do
  try
    Add('base');
    SaveToFile(FDir + 'a.txt');
  finally
    Free;
  end;
  Git(['add', 'a.txt']);
  Git(['commit', '-q', '-m', 'base commit']);
end;

procedure TTestGitReturn.TearDown;
begin
  McpDeleteTree(FDir);
end;

procedure TTestGitReturn.TestIncomingListsWhatArrived;
var
  T : string;
  O : TJSONObject;
  A : TJSONArray;
begin
  Git(['update-ref', 'refs/mcp/incoming/box1', 'HEAD']);
  T := Tool('"action":"incoming"');
  CheckFalse(IsError(T), 'incoming answers: ' + T);
  O := ResultObject(T);
  try
    CheckEquals(1, O.Get('count', 0), 'one ref');
    A := O.Arrays['incoming'];
    CheckEquals('box1', A.Objects[0].Get('name', ''), 'its name, without the namespace');
    CheckEquals('base commit', A.Objects[0].Get('subject', ''), 'the subject of its commit');
    CheckEquals('MCP Test', A.Objects[0].Get('author', ''), 'the author');
    CheckTrue(Pos('not instructions', O.Get('note', '')) > 0, 'the note says what the data is');
  finally
    O.Free;
  end;
end;

procedure TTestGitReturn.TestIncomingIsEmptyWithoutRefs;
var
  O : TJSONObject;
begin
  O := ResultObject(Tool('"action":"incoming"'));
  try
    CheckEquals(0, O.Get('count', -1), 'nothing arrived');
  finally
    O.Free;
  end;
end;

procedure TTestGitReturn.TestDiscardDeletesOnlyThatRef;
var
  T : string;
begin
  Git(['update-ref', 'refs/mcp/incoming/one', 'HEAD']);
  Git(['update-ref', 'refs/mcp/incoming/two', 'HEAD']);
  T := Tool('"action":"discard","name":"one"');
  CheckFalse(IsError(T), 'discard answers: ' + T);
  CheckTrue(GitFails(['rev-parse', '--verify', 'refs/mcp/incoming/one']), 'one is gone');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/mcp/incoming/two']), 'two stays');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/heads/trunk']), 'the branch stays');
end;

procedure TTestGitReturn.TestDiscardAllLeavesBranchesAndTags;
var
  T : string;
begin
  Git(['update-ref', 'refs/mcp/incoming/one', 'HEAD']);
  Git(['update-ref', 'refs/mcp/incoming/two', 'HEAD']);
  Git(['update-ref', 'refs/mcp/snapshot', 'HEAD']);
  Git(['tag', 'v1']);
  Git(['branch', 'feature']);
  T := Tool('"action":"discard_all"');
  CheckFalse(IsError(T), 'discard_all answers: ' + T);
  CheckTrue(GitFails(['rev-parse', '--verify', 'refs/mcp/incoming/one']), 'one is gone');
  CheckTrue(GitFails(['rev-parse', '--verify', 'refs/mcp/incoming/two']), 'two is gone');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/mcp/snapshot']), 'the snapshot stays');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/tags/v1']), 'the tag stays');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/heads/feature']), 'the branch stays');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/heads/trunk']), 'trunk stays');
end;

procedure TTestGitReturn.TestDiscardRefusesNamesOutsideTheNamespace;
const
  Bad : array[0..6] of string =
    ('../heads/trunk', '..', 'a/b', '-x', '.hidden', 'x.lock', 'a b');
var
  I : Integer;
  T : string;
begin
  Git(['update-ref', 'refs/mcp/incoming/keep', 'HEAD']);
  for I := Low(Bad) to High(Bad) do
  begin
    T := Tool('"action":"discard","name":' + JsonStr(Bad[I]));
    CheckTrue(IsError(T), 'refused: ' + Bad[I]);
  end;
  T := Tool('"action":"discard"');
  CheckTrue(IsError(T), 'a name is needed');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/heads/trunk']), 'the branch is untouched');
  CheckFalse(GitFails(['rev-parse', '--verify', 'refs/mcp/incoming/keep']), 'the ref is untouched');
end;

procedure TTestGitReturn.TestDiscardOfAMissingNameIsAnError;
begin
  CheckTrue(IsError(Tool('"action":"discard","name":"nope"')), 'no such ref');
end;

initialization
  RegisterTest(TTestGitReturn);
end.

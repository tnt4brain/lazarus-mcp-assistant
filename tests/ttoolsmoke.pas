{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit TToolSmoke;

{ TTestToolSmoke — one read-only call per tool group against the running IDE:
  editor, CodeTools, forms, git, project, packages, debugger.  The code and form tools
  read tests/fixtures/fixtureform.pas (never modified); form_list_components
  opens it in the designer, and the test closes it again.
  Requires a running MCP server. }

{$mode objfpc}{$H+}

interface

uses
  fpcunit, testregistry, THttpHelper, McpUtils;

type
  TTestToolSmoke = class(TTestCase)
  published
    procedure TestEditorListOpen;
    procedure TestResultsAreCompactJson;
    procedure TestCodeGetOutline;
    procedure TestCodeGetOutlineWholeUnit;
    procedure TestCodeGetOutlineDirectives;
    { directives:true, and the far corners of it: the parser is CodeTools', these tests say what we pass on }
    procedure TestDirectivesBranchesAndActivity;
    procedure TestDirectivesSeveralOnOneLineAndOverLines;
    procedure TestDirectivesUnbalanced;
    procedure TestDirectivesLineEndingsQuotesAndBytes;
    procedure TestDirectivesHugeAndDeep;
    procedure TestCodeGetUnitInterface;
    procedure TestCodeNewFileInKnownFolder;
    procedure TestProjectCreateRefusesUnsavedEditor;
    procedure TestFormListComponentsForwardSlashes;
    procedure TestPathSpellingsNameOneFile;
    procedure TestGitStatus;
    procedure TestGitBlameActiveEditor;
    procedure TestGitCommitMessage;
    procedure TestEditorReadFileRange;
    procedure TestProjectSearchDirectory;
    procedure TestEditorReplaceRange;
    procedure TestEditorFileDeletedAndCreatedAgain;
    procedure TestProjectGetSettings;
    procedure TestProjectSwitchesRefused;
    procedure TestProjectUnitSearchPath;
    procedure TestProjectBuildOfAnotherProject;
    procedure TestProjectFileOnlyForTheBuild;
    procedure TestProjectOpenAlreadyOpen;
    procedure TestPackageGetInfo;
    procedure TestPackageFindUnit;
    procedure TestPackageUninstallUnknown;
    procedure TestShowMarkdownFile;
    procedure TestArgsValidated;
    procedure TestCodeToolsKeepDiskUntouched;
    procedure TestAddUnknownPackageRefused;
    procedure TestEditorUndoRedo;
    procedure TestEditorSaveAll;
    procedure TestIdeWindows;
    procedure TestProjectListPackages;
    procedure TestDebugGetState;
  end;

implementation

uses
  Classes, SysUtils, Process, FileUtil, fpjson, jsonparser;

function TestsDir: string;
begin
  Result := ExtractFilePath(ExpandFileName(ParamStr(0)));
end;

function FixtureUnit: string;
begin
  Result := TestsDir + 'fixtures' + PathDelim + 'fixtureform.pas';
end;

function Call(const ATool, AArgs: string): string;
begin
  Result := CallToolText(ATool, AArgs, []);
end;

procedure CheckNoError(ACase: TTestCase; const ATool, AText: string);
begin
  ACase.CheckFalse((Pos('TOOL ERROR', AText) = 1) or (Pos('RPC ERROR', AText) = 1) or
    (Pos('HTTP ', AText) = 1), ATool + ' failed: ' + AText);
end;

{ Tool results cost a model every character: no blanks around the colons and commas. }
procedure TTestToolSmoke.TestResultsAreCompactJson;
var
  T : string;
begin
  T := Call('project_get_directory', '{}');
  CheckNoError(Self, 'project_get_directory', T);
  CheckTrue(Pos('" : ', T) = 0, 'no blanks around a colon: ' + T);
  CheckTrue(Pos('", "', T) = 0, 'no blank after a comma: ' + T);
  CheckTrue(Pos('":', T) > 0, 'still JSON: ' + T);
end;

procedure TTestToolSmoke.TestEditorListOpen;
var
  T : string;
  D : TJSONData;
begin
  T := Call('editor_list_open', '{}');
  CheckNoError(Self, 'editor_list_open', T);
  D := GetJSON(T);
  try
    CheckTrue(D is TJSONArray, 'editor_list_open returns an array: ' + T);
  finally
    D.Free;
  end;
end;

procedure TTestToolSmoke.TestCodeGetOutline;
var
  T : string;
begin
  T := Call('code_get_outline', '{"file":' + JsonStr(FixtureUnit) + '}');
  CheckNoError(Self, 'code_get_outline', T);
  CheckTrue(Pos('"TFixtureForm"', T) > 0, 'outline lists the class: ' + T);
  CheckTrue(Pos('"FixtureFormInst"', T) > 0, 'outline lists the variable: ' + T);
end;

{ The outline covers the implementation and the members in class sections,
  and follows unsaved edits in the editor (CodeTools' copy of the file used
  to lag behind it). }
procedure TTestToolSmoke.TestCodeGetOutlineWholeUnit;
var
  F, T : string;
  SL   : TStringList;
begin
  F  := GetTempDir(False) + 'mcpoutline' + PathDelim + 'outlined.pas';
  ForceDirectories(ExtractFileDir(F));
  SL := TStringList.Create;
  try
    SL.Text :=
      'unit outlined;' + LineEnding +                       { 1 }
      '{$mode objfpc}{$H+}' + LineEnding +                  { 2 }
      'interface' + LineEnding +                            { 3 }
      'type' + LineEnding +                                 { 4 }
      '  TShown = class' + LineEnding +                     { 5 }
      '  private' + LineEnding +                            { 6 }
      '    FCount: Integer;' + LineEnding +                 { 7 }
      '  public' + LineEnding +                             { 8 }
      '    procedure Bump;' + LineEnding +                  { 9 }
      '    property Count: Integer read FCount;' + LineEnding + { 10 }
      '  end;' + LineEnding +                               { 11 }
      'implementation' + LineEnding +                       { 12 }
      'procedure Helper;' + LineEnding +                    { 13 }
      'begin' + LineEnding + 'end;' + LineEnding +
      'procedure TShown.Bump;' + LineEnding +               { 16 }
      'begin' + LineEnding + '  Inc(FCount);' + LineEnding + 'end;' + LineEnding +
      'end.';
    SL.SaveToFile(F);
  finally
    SL.Free;
  end;
  try
    T := Call('code_get_outline', '{"file":' + JsonStr(F) + '}');
    CheckNoError(Self, 'code_get_outline', T);
    CheckTrue(Pos('"line":7,"name":"FCount"', T) > 0, 'private field: ' + T);
    CheckTrue(Pos('"line":10,"name":"Count"', T) > 0, 'property: ' + T);
    CheckTrue(Pos('"line":13,"name":"Helper"', T) > 0, 'implementation routine: ' + T);
    CheckTrue(Pos('"line":16,"name":"TShown.Bump"', T) > 0, 'method body: ' + T);
    { each entry says which section it is in }
    CheckTrue(Pos('"line":7,"name":"FCount","section":"interface"', T) > 0, 'section of a field: ' + T);
    CheckTrue(Pos('"line":9,"name":"Bump","section":"interface"', T) > 0, 'section of a declaration: ' + T);
    CheckTrue(Pos('"line":13,"name":"Helper","section":"implementation"', T) > 0, 'section of a routine: ' + T);
    CheckTrue(Pos('"line":16,"name":"TShown.Bump","section":"implementation"', T) > 0, 'section of a body: ' + T);
    Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":4,"start_col":1,"new_text":"// a\n// b\n"}');
    T := Call('code_get_outline', '{"file":' + JsonStr(F) + '}');
    CheckTrue(Pos('"line":18,"name":"TShown.Bump"', T) > 0, 'unsaved edit followed: ' + T);
  finally
    Call('editor_revert', '{"file":' + JsonStr(F) + '}');
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    McpDeleteTree(ExtractFileDir(F));
  end;
end;

{ Directives: a branch that is not compiled is not in the outline (as for the compiler), and a routine
  an include file brings in is reported with that file and its line there (it used to get a line of
  the unit, which meant another routine). }
procedure TTestToolSmoke.TestCodeGetOutlineDirectives;
var
  Dir, F, T : string;
  SL        : TStringList;
begin
  Dir := GetTempDir(False) + 'mcpoutlinedir' + PathDelim;
  ForceDirectories(Dir);
  F  := Dir + 'dirunit.pas';
  SL := TStringList.Create;
  try
    SL.Text :=
      'unit dirunit;' + LineEnding +                        { 1 }
      '{$mode objfpc}{$H+}' + LineEnding +                  { 2 }
      'interface' + LineEnding +                            { 3 }
      '{$IFDEF MCP_NEVER_DEFINED}' + LineEnding +           { 4 }
      'procedure OnlyInInactiveBranch;' + LineEnding +      { 5 }
      '{$ELSE}' + LineEnding +                              { 6 }
      'procedure InActiveBranch;' + LineEnding +            { 7 }
      '{$ENDIF}' + LineEnding +                             { 8 }
      '{$I dirinc.inc}' + LineEnding +                      { 9 }
      'procedure AfterTheInclude;' + LineEnding +           { 10 }
      'implementation' + LineEnding +
      'procedure InActiveBranch;' + LineEnding + 'begin' + LineEnding + 'end;' + LineEnding +
      'procedure FromTheInclude;' + LineEnding + 'begin' + LineEnding + 'end;' + LineEnding +
      'procedure AfterTheInclude;' + LineEnding + 'begin' + LineEnding + 'end;' + LineEnding +
      'end.';
    SL.SaveToFile(F);
    SL.Text := LineEnding + '{ a comment line }' + LineEnding + 'procedure FromTheInclude;' + LineEnding;
    SL.SaveToFile(Dir + 'dirinc.inc');
  finally
    SL.Free;
  end;
  try
    T := Call('code_get_outline', '{"file":' + JsonStr(F) + '}');
    CheckNoError(Self, 'code_get_outline', T);
    CheckTrue(Pos('OnlyInInactiveBranch', T) = 0, 'a branch that is not compiled is not listed: ' + T);
    CheckTrue(Pos('"line":7,"name":"InActiveBranch","section":"interface"', T) > 0, 'the branch that is: ' + T);
    CheckTrue(Pos('"line":3,"name":"FromTheInclude","section":"interface","file":', T) > 0,
      'a routine from the include file has its line there: ' + T);
    CheckTrue(Pos('dirinc.inc', T) > 0, 'and names that file: ' + T);
    CheckTrue(Pos('"line":10,"name":"AfterTheInclude","section":"interface"', T) > 0,
      'what follows the include is in the unit again: ' + T);
  finally
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    McpDeleteTree(Dir);
  end;
end;

{ ── directives:true ─────────────────────────────────────────────────────── }

var
  NastyCount: Integer = 0;

{ Writes ASource exactly as it is (a string list would change the line endings) and returns the
  outline with directives. }
function DirectiveOutline(const ASource: string): string;
var
  Dir, F : string;
  FS     : TFileStream;
begin
  { a new folder and name each time: CodeTools keeps the buffer of a path it has seen }
  Inc(NastyCount);
  Dir := GetTempDir(False) + 'mcpdirnasty' + IntToStr(NastyCount) + '_' + IntToStr(GetTickCount64) + PathDelim;
  ForceDirectories(Dir);
  F  := Dir + 'nasty.pas';
  FS := TFileStream.Create(F, fmCreate);
  try
    if Length(ASource) > 0 then FS.WriteBuffer(ASource[1], Length(ASource));
  finally
    FS.Free;
  end;
  try
    Result := Call('code_get_outline', '{"file":' + JsonStr(F) + ',"directives":true}');
  finally
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    McpDeleteTree(Dir);
  end;
end;

function CountOf(const ASub, AText: string): Integer;
var
  P : Integer;
begin
  Result := 0;
  P := Pos(ASub, AText);
  while P > 0 do
  begin
    Inc(Result);
    P := Pos(ASub, AText, P + Length(ASub));
  end;
end;

procedure TTestToolSmoke.TestDirectivesBranchesAndActivity;
var
  T : string;
begin
  T := DirectiveOutline(
    'unit nasty;' + #10 +                         { 1 }
    '{$mode objfpc}' + #10 +                      { 2 }
    'interface' + #10 +                           { 3 }
    '{$IFDEF MCP_NEVER_DEFINED}' + #10 +          { 4 }
    'procedure Hidden;' + #10 +                   { 5 }
    '{$ELSE}' + #10 +                             { 6 }
    'procedure Shown;' + #10 +                    { 7 }
    '{$ENDIF}' + #10 +                            { 8 }
    '{$DEFINE LOCAL}' + #10 +                     { 9 }
    '{$UNDEF LOCAL}' + #10 +                      { 10 }
    'implementation' + #10 +
    'procedure Shown; begin end;' + #10 +
    'end.');
  CheckNoError(Self, 'code_get_outline', T);
  CheckTrue(Pos('"line":4,"name":"IFDEF MCP_NEVER_DEFINED","to":5,"active":false', T) > 0, 'the inactive branch: ' + T);
  CheckTrue(Pos('"line":6,"name":"ELSE","to":7,"active":true', T) > 0, 'the active one: ' + T);
  CheckTrue(Pos('"line":8,"name":"ENDIF"', T) > 0, 'the end: ' + T);
  CheckTrue(Pos('"line":9,"name":"DEFINE LOCAL"', T) > 0, 'define: ' + T);
  CheckTrue(Pos('"line":10,"name":"UNDEF LOCAL"', T) > 0, 'undef: ' + T);
  CheckTrue(Pos('Hidden', T) = 0, 'code of a branch that is not compiled is not listed: ' + T);
  CheckTrue(Pos('"mode', LowerCase(T)) = 0, 'a switch like mode is not a directive entry: ' + T);
  { the directives are among the entries, in the order of the source }
  CheckTrue(Pos('"name":"ELSE"', T) < Pos('"name":"Shown"', T), 'in line order: ' + T);
end;

procedure TTestToolSmoke.TestDirectivesSeveralOnOneLineAndOverLines;
var
  T : string;
begin
  T := DirectiveOutline(
    'unit nasty;' + #10 +                                        { 1 }
    'interface' + #10 +                                          { 2 }
    '{$IFDEF A}{$IFDEF B}procedure P;{$ENDIF}{$ENDIF}' + #10 +   { 3 }
    '{$IF defined(A) and' + #10 +                                { 4 }
    '      defined(B)}' + #10 +                                  { 5 }
    'procedure Q;' + #10 +                                       { 6 }
    '{$ENDIF}' + #10 +                                           { 7 }
    'implementation' + #10 + 'end.');
  CheckNoError(Self, 'code_get_outline', T);
  CheckEquals(2, CountOf('"line":3,"name":"IFDEF', T), 'two directives on line 3: ' + T);
  CheckTrue(Pos('"line":3,"name":"IFDEF A","to":3', T) > 0, 'a branch that ends on its own line: ' + T);
  CheckTrue(Pos('"line":4,"name":"IF defined(A) and       defined(B)","to":6', T) > 0,
    'a directive over two lines is one line of text: ' + T);
  CheckTrue(Pos('"line":7,"name":"ENDIF"', T) > 0, 'what follows is on the right line: ' + T);
end;

{ Unbalanced directives: CodeTools' scanner and directive parser decide, as they do for the IDE.  We
  pass on what they say: a parse error of the tool, or the outline with a directive_error entry.
  What must never happen: a hang, a crash, or an empty answer. }
procedure TTestToolSmoke.TestDirectivesUnbalanced;
  procedure Sane(const AWhat, T: string);
  begin
    CheckTrue((Pos('TOOL ERROR', T) > 0) or (Pos('directive_error', T) > 0) or (Pos('"kind":"directive"', T) > 0),
      AWhat + ': ' + T);
  end;
begin
  Sane('an IF never closed', DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '{$IFDEF A}' + #10 +
    'procedure P;' + #10 + 'implementation' + #10 + 'end.'));
  Sane('an ENDIF without an IF', DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '{$ENDIF}' + #10 +
    'implementation' + #10 + 'end.'));
  Sane('an ELSE without an IF', DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '{$ELSE}' + #10 +
    'implementation' + #10 + 'end.'));
  { after "end." CodeTools reads nothing: an empty outline is its answer }
  CheckTrue(DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 +
    'implementation' + #10 + 'end.' + #10 + '{$IFDEF X') <> '', 'a directive comment never closed');
  Sane('a directive comment never closed before the end', DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 +
    '{$IFDEF X' + #10 + 'implementation' + #10 + 'end.'));
end;

{ CR LF, a bare CR, quotes and apostrophes, UTF-8 and stray bytes }
procedure TTestToolSmoke.TestDirectivesLineEndingsQuotesAndBytes;
var
  T : string;
begin
  T := DirectiveOutline('unit nasty;' + #13 + 'interface' + #13 + '{$IFDEF A}' + #13 + 'implementation' + #13 + '{$ENDIF}' + #13 + 'end.');
  CheckTrue(Pos('"line":3,"name":"IFDEF A"', T) > 0, 'a file of bare CRs: ' + T);
  T := DirectiveOutline('unit nasty;' + #13#10 + 'interface' + #13#10 + '{$IFDEF A}' + #13#10 + '{$ENDIF}' + #13#10 +
    'implementation' + #13#10 + 'end.');
  CheckTrue(Pos('"line":3,"name":"IFDEF A"', T) > 0, 'CR LF: ' + T);
  T := DirectiveOutline(
    'unit nasty;' + #10 +                                        { 1 }
    'interface' + #10 +                                          { 2 }
    'const S = ''it''''s {$IFDEF Fake} here'';' + #10 +          { 3 }
    '{ it''s a comment }' + #10 +                                { 4 }
    '// don''t {$IFDEF AlsoFake}' + #10 +                        { 5 }
    '(* isn''t {$IFDEF StillFake} *)' + #10 +                    { 6 }
    '{ ' + #$D0#$9F#$D1#$80#$D0#$B8#$D0#$B2#$D0#$B5#$D1#$82 + ' }' + #10 +   { 7 }
    '{$IFDEF Real}' + #10 + '{$ENDIF}' + #10 +                   { 8, 9 }
    'implementation' + #10 + 'end.');
  CheckTrue(Pos('Fake', T) = 0, 'a directive inside a string or a comment is none: ' + T);
  CheckTrue(Pos('"line":8,"name":"IFDEF Real"', T) > 0, 'the real one after all that: ' + T);
  { a stray high byte is text; a NUL ends the source for CodeTools (FF FE looks like a UTF-16 BOM to
    it): in each case an answer comes, error or not }
  T := DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '// ' + #$80 + #10 + '{$IFDEF A}{$ENDIF}' + #10 +
    'implementation' + #10 + 'end.');
  CheckTrue(T <> '', 'a stray byte in a comment');
  T := DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '// ' + #255#254 + #10 + '{$IFDEF A}{$ENDIF}' + #10 +
    'implementation' + #10 + 'end.');
  CheckTrue(T <> '', 'FF FE in a comment');
  T := DirectiveOutline('unit nasty;' + #10 + 'interface' + #10 + '// ' + #0 + #10 + '{$IFDEF A}{$ENDIF}' + #10 +
    'implementation' + #10 + 'end.');
  CheckTrue(T <> '', 'a NUL byte');
end;

{ thousands of directives and a deep nesting: no recursion that runs out, no minutes }
procedure TTestToolSmoke.TestDirectivesHugeAndDeep;
var
  S, T : string;
  I    : Integer;
  T0   : QWord;
begin
  S := 'unit nasty;' + #10 + 'interface' + #10;
  for I := 1 to 3000 do
    S := S + '{$IFDEF D' + IntToStr(I) + '}' + #10 + '// filler' + #10 + '{$ENDIF}' + #10;
  for I := 1 to 500 do S := S + '{$IFDEF N' + IntToStr(I) + '}' + #10;
  for I := 1 to 500 do S := S + '{$ENDIF}' + #10;
  S := S + 'implementation' + #10 + 'end.';
  T0 := GetTickCount64;
  T := DirectiveOutline(S);
  CheckTrue(GetTickCount64 - T0 < 20000, 'took ' + IntToStr(GetTickCount64 - T0) + ' ms');
  CheckEquals(7000, CountOf('"kind":"directive"', T), 'every directive is there (3000 pairs and 500 nested)');
  CheckEquals(0, CountOf('directive_error', T), 'no error: ' + Copy(T, 1, 200));
end;

procedure TTestToolSmoke.TestCodeGetUnitInterface;
var
  T : string;
begin
  T := Call('code_get_unit_interface', '{"file":' + JsonStr(FixtureUnit) + '}');
  CheckNoError(Self, 'code_get_unit_interface', T);
  CheckTrue(Pos('function Twice(AValue: Integer): Integer;', T) > 0,
    'interface section returned: ' + T);
  CheckEquals(0, Pos('Result := AValue * 2', T), 'implementation is left out');
end;

procedure TTestToolSmoke.TestCodeNewFileInKnownFolder;
{ Regression: a unit written into a folder the IDE had already looked at was
  "Could not load" for CodeTools, its file caches still saying it was not
  there. }
var
  Dir, First, Second, T : string;

  procedure WriteUnit(const AFile, AName: string);
  var
    SL : TStringList;
  begin
    SL := TStringList.Create;
    try
      SL.Text := 'unit ' + AName + ';' + LineEnding + 'interface' + LineEnding +
                 'procedure P' + AName + ';' + LineEnding + 'implementation' + LineEnding +
                 'procedure P' + AName + ';' + LineEnding + 'begin' + LineEnding +
                 'end;' + LineEnding + 'end.' + LineEnding;
      SL.SaveToFile(AFile);
    finally
      SL.Free;
    end;
  end;

begin
  Dir    := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'mcpnewfile' +
            IntToStr(GetTickCount64) + PathDelim;
  First  := Dir + 'mcpfirst.pas';
  Second := Dir + 'mcpsecond.pas';
  ForceDirectories(Dir);
  try
    WriteUnit(First, 'McpFirst');
    T := Call('code_get_outline', '{"file":' + JsonStr(First) + '}');
    CheckNoError(Self, 'code_get_outline', T);
    WriteUnit(Second, 'McpSecond');
    T := Call('code_get_outline', '{"file":' + JsonStr(Second) + '}');
    CheckNoError(Self, 'code_get_outline on the new file', T);
    CheckTrue(Pos('"name":"PMcpSecond"', T) > 0, 'procedures by name: ' + T);
  finally
    DeleteFile(First);
    DeleteFile(Second);
    RemoveDir(Dir);
  end;
end;

procedure TTestToolSmoke.TestProjectCreateRefusesUnsavedEditor;
{ Regression: project_create closed the current project without the checks
  project_open makes, so the IDE asked "Save changes?" in a dialog and the
  call waited for it.  Never creates a project: it must refuse. }
var
  Dir, F, T, Before : string;
  SL : TStringList;
begin
  Dir := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'mcpprojcreate' +
         IntToStr(GetTickCount64) + PathDelim;
  F   := Dir + 'mcpunsaved.pas';
  ForceDirectories(Dir);
  SL := TStringList.Create;
  try
    SL.Text := 'unit McpUnsaved;' + LineEnding + 'interface' + LineEnding +
               'implementation' + LineEnding + 'end.' + LineEnding;
    SL.SaveToFile(F);
  finally
    SL.Free;
  end;
  Before := Call('project_get_settings', '{}');
  try
    T := Call('editor_open', '{"file_path":' + JsonStr(F) + '}');
    CheckNoError(Self, 'editor_open', T);
    T := Call('editor_edit_text', '{"file":' + JsonStr(F) +
              ',"old_text":"interface","new_text":"interface\n// changed"}');
    CheckNoError(Self, 'editor_edit_text', T);
    T := Call('project_create', '{"project_dir":' + JsonStr(Dir + 'p') +
              ',"project_name":"mcpnever"}');
    CheckTrue(Pos('TOOL ERROR', T) = 1, 'refused: ' + T);
    CheckTrue((Pos('Unsaved changes', T) > 0) or (Pos('unsaved changes', T) > 0) or
              (Pos('busy', T) > 0), 'says why: ' + T);
    CheckEquals(Before, Call('project_get_settings', '{}'), 'project unchanged');
  finally
    Call('editor_revert', '{"file":' + JsonStr(F) + '}');
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    DeleteFile(F);
    RemoveDir(Dir);
  end;
end;

procedure TTestToolSmoke.TestFormListComponentsForwardSlashes;
{ Regression: with D:/... paths the open editor (D:\...) wasn't recognised
  and every form_* tool failed with "Could not open the form unit". }
var
  Fx : string;
  T  : string;
begin
  Fx := StringReplace(FixtureUnit, '\', '/', [rfReplaceAll]);
  try
    T := Call('form_list_components', '{"file":' + JsonStr(Fx) + '}');
    CheckNoError(Self, 'form_list_components', T);
    CheckTrue(Pos('"btnOK"', T) > 0, 'the fixture''s button is listed: ' + T);
    CheckTrue(Pos('"TButton"', T) > 0, 'with its class: ' + T);
  finally
    Call('editor_close', '{"file":' + JsonStr(FixtureUnit) + '}');
  end;
end;

procedure TTestToolSmoke.TestPathSpellingsNameOneFile;
{ The server normalises path arguments: opened with forward slashes, found
  again through a '..' detour, closed with the native spelling. }
var
  Slashes, Detour, T : string;
begin
  Slashes := StringReplace(FixtureUnit, '\', '/', [rfReplaceAll]);
  Detour  := StringReplace(TestsDir + 'fixtures/../fixtures/fixtureform.pas',
                           '\', '/', [rfReplaceAll]);
  try
    T := Call('editor_open', '{"file_path":' + JsonStr(Slashes) + '}');
    CheckNoError(Self, 'editor_open', T);
    T := Call('editor_open', '{"file_path":' + JsonStr(Detour) + '}');
    CheckTrue(Pos('"already_open":true', T) > 0, 'same file through ..: ' + T);
    T := Call('editor_list_open', '{}');
    CheckTrue(Pos(JsonStr(FixtureUnit), T) > 0, 'listed with the native path: ' + T);
  finally
    T := Call('editor_close', '{"file":' + JsonStr(FixtureUnit) + '}');
  end;
  CheckTrue(Pos('"closed":true', T) > 0, 'closed by its native path: ' + T);
end;

procedure TTestToolSmoke.TestGitStatus;
var
  Repo : string;
  T    : string;
begin
  Repo := ExpandFileName(TestsDir + '..');
  if not DirectoryExists(IncludeTrailingPathDelimiter(Repo) + '.git') then
    Ignore('not a git checkout: ' + Repo);
  T := Call('git_status', '{"work_dir":' + JsonStr(Repo) + '}');
  if Pos('TOOL ERROR', T) = 1 then
    Ignore('git not usable here: ' + T);
  CheckTrue(Pos('"output"', T) > 0, 'git_status returns its output: ' + T);
end;

procedure TTestToolSmoke.TestGitBlameActiveEditor;
{ Blame defaults to the active editor's cursor line; an unsaved line is
  "uncommitted" and the committed line below it keeps its commit (the buffer
  is written with the file's own line endings). The fixture is reverted. }
var
  T : string;
begin
  if not DirectoryExists(ExpandFileName(TestsDir + '..') + PathDelim + '.git') then
    Ignore('not a git checkout');
  try
    T := Call('editor_open', '{"file_path":' + JsonStr(FixtureUnit) + '}');
    CheckNoError(Self, 'editor_open', T);
    Call('editor_set_cursor', '{"line":1,"col":1}');
    T := Call('git_blame', '{}');
    if Pos('TOOL ERROR', T) = 1 then
      Ignore('git not usable here: ' + T);
    CheckTrue(Pos('"line":1,"commit":"', T) > 0, 'cursor line blamed: ' + T);
    CheckEquals(0, Pos('uncommitted', T), 'saved fixture is committed: ' + T);
    Call('editor_replace_range',
      '{"start_line":1,"start_col":1,"new_text":"// scratch\n"}');
    T := Call('git_blame', '{"start_line":1,"end_line":2}');
    CheckTrue(Pos('"editor_modified":true', T) > 0, 'buffer blamed: ' + T);
    CheckTrue(Pos('"line":1,"commit":"uncommitted"', T) > 0, 'new line: ' + T);
    CheckEquals(0, Pos('"line":2,"commit":"uncommitted"', T),
      'old line keeps its commit: ' + T);
    T := Call('git_diff', '{"active_file":true}');
    CheckTrue(Pos('"editor_modified":true', T) > 0, 'diff warns about unsaved edits: ' + T);
  finally
    Call('editor_revert', '{"file":' + JsonStr(FixtureUnit) + '}');
    Call('editor_close', '{"file":' + JsonStr(FixtureUnit) + '}');
  end;
end;

{ git_commit with a message as assistants write them: double quotes, an
  apostrophe, line breaks, non-ASCII.  As a -m argument the message was cut
  into words on Windows (each became a pathspec); it goes through stdin now.
  Works in a throwaway repository in the temp folder. }
procedure TTestToolSmoke.TestGitCommitMessage;
const
  Msg = 'fix: the "file" argument, client''s limit' + #10#10 +
        'Body line with "quotes" and ünïcödé.';
var
  Dir, T, O : string;
  SL        : TStringList;
begin
  Dir := GetTempDir(False) + 'mcpgitcommit';
  McpDeleteTree(Dir);
  ForceDirectories(Dir);
  try
    if not RunCommandInDir(Dir, 'git', ['init', '-q'], O, [poNoConsole], swoHide) then
      Ignore('git not usable here: ' + O);
    RunCommandInDir(Dir, 'git', ['config', 'user.name', 'MCP Test'], O, [poNoConsole], swoHide);
    RunCommandInDir(Dir, 'git', ['config', 'user.email', 'mcp@test.invalid'], O, [poNoConsole], swoHide);
    SL := TStringList.Create;
    try
      { new content each run: git's read-only object files can outlive
        DeleteDirectory on Windows, and the repository is then reused }
      SL.Text := IntToStr(GetTickCount64);
      SL.SaveToFile(Dir + PathDelim + 'a.txt');
    finally
      SL.Free;
    end;
    T := Call('git_add', '{"paths":["a.txt"],"work_dir":' + JsonStr(Dir) + '}');
    CheckNoError(Self, 'git_add', T);
    T := Call('git_commit', '{"message":' + JsonStr(Msg) + ',"work_dir":' + JsonStr(Dir) + '}');
    CheckNoError(Self, 'git_commit', T);
    RunCommandInDir(Dir, 'git', ['log', '-1', '--format=%B'], O, [poNoConsole], swoHide);
    CheckEquals(Msg, TrimRight(AdjustLineBreaks(O, tlbsLF)), 'message kept whole');
  finally
    McpDeleteTree(Dir);
  end;
end;

{ project_search in a directory instead of the project (a package's sources),
  with an open file searched in its editor, unsaved edit included. }
procedure TTestToolSmoke.TestProjectSearchDirectory;
var
  Dir, F, T : string;
  SL        : TStringList;
begin
  Dir := GetTempDir(False) + 'mcpsearchdir';
  ForceDirectories(Dir + PathDelim + 'sub');
  F   := Dir + PathDelim + 'sub' + PathDelim + 'searched.pas';
  SL  := TStringList.Create;
  try
    SL.Text := 'unit searched;' + LineEnding + '// alpha on disk' + LineEnding + 'end.';
    SL.SaveToFile(F);
    SL.Text := 'not pascal: alpha';
    SL.SaveToFile(Dir + PathDelim + 'notes.txt');
  finally
    SL.Free;
  end;
  try
    T := Call('project_search', '{"query":"ALPHA","directory":' + JsonStr(Dir) + '}');
    CheckNoError(Self, 'project_search', T);
    CheckTrue(Pos('searched.pas', T) > 0, 'subfolder searched, case-insensitive: ' + T);
    CheckEquals(0, Pos('notes.txt', T), 'default mask is Pascal sources: ' + T);
    T := Call('project_search', '{"query":"alpha","directory":' + JsonStr(Dir) +
      ',"mask":"*.txt"}');
    CheckTrue(Pos('notes.txt', T) > 0, 'mask: ' + T);
    Call('editor_edit_text', '{"file":' + JsonStr(F) +
      ',"old_text":"// alpha on disk","new_text":"// zeta only in the editor"}');
    T := Call('project_search', '{"query":"zeta only","directory":' + JsonStr(Dir) + '}');
    CheckTrue(Pos('"line":2', T) > 0, 'unsaved edit found: ' + T);
    T := Call('project_search', '{"query":"x","directory":' + JsonStr(Dir + 'missing') + '}');
    CheckTrue(Pos('Directory not found', T) > 0, 'missing directory: ' + T);
  finally
    Call('editor_revert', '{"file":' + JsonStr(F) + '}');
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    McpDeleteTree(Dir);
  end;
end;

{ editor_read_file: a range of lines, and a large file cut after about
  40,000 characters with where to go on. }
procedure TTestToolSmoke.TestEditorReadFileRange;
var
  F, T : string;
  SL   : TStringList;
  J    : TJSONObject;
  I    : Integer;
begin
  F  := GetTempDir(False) + 'mcpreadrange.pas';
  SL := TStringList.Create;
  try
    for I := 1 to 3000 do
      SL.Add(Format('// line %d of a large file, long enough to pass the cap', [I]));
    SL.SaveToFile(F);
  finally
    SL.Free;
  end;
  try
    T := Call('editor_read_file', '{"file":' + JsonStr(F) + ',"start_line":2,"end_line":3}');
    CheckNoError(Self, 'editor_read_file', T);
    J := TJSONObject(GetJSON(T));
    try
      CheckEquals('// line 2 of a large file, long enough to pass the cap'#10 +
                  '// line 3 of a large file, long enough to pass the cap'#10,
                  J.Get('content', ''), 'lines 2..3');
      CheckEquals(3000, J.Get('total_lines', 0));
      CheckNull(J.Find('truncated'), 'a small range is whole');
    finally
      J.Free;
    end;
    T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
    J := TJSONObject(GetJSON(T));
    try
      CheckTrue(J.Get('truncated', False), 'cut: ' + Copy(T, 1, 200));
      CheckTrue(Length(J.Get('content', '')) <= 40000, 'within the cap');
      CheckEquals(J.Get('end_line', 0) + 1, J.Get('next_line', 0), 'goes on after the last line');
    finally
      J.Free;
    end;
    T := Call('editor_read_file', '{"file":' + JsonStr(F) + ',"start_line":3001}');
    CheckTrue(Pos('past the end', T) > 0, 'past the end: ' + T);
  finally
    DeleteFile(F);
  end;
end;

{ editor_replace_range: the end as a position, as a length (the old
  editor_edit_at_position), or neither for an insert. }
procedure TTestToolSmoke.TestEditorReplaceRange;
var
  F, T : string;
  SL   : TStringList;
  J    : TJSONData;

  function Buffer: string;
  begin
    J := GetJSON(Call('editor_read_file', '{"file":' + JsonStr(F) + '}'));
    try
      Result := AdjustLineBreaks(TJSONObject(J).Get('content', ''), tlbsLF);
    finally
      J.Free;
    end;
  end;

begin
  F  := GetTempDir(False) + 'mcpreplacerange.pas';
  SL := TStringList.Create;
  try
    SL.Text := 'abc' + LineEnding + 'def' + LineEnding + 'ghi';
    SL.SaveToFile(F);
  finally
    SL.Free;
  end;
  try
    { "bc", the line break and "de" }
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":1,"start_col":2,"delete_len":5,"new_text":"X"}');
    CheckNoError(Self, 'editor_replace_range', T);
    CheckEquals('aXf'#10'ghi'#10, Buffer, 'delete_len');
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":2,"start_col":1,"end_line":2,"end_col":4,"new_text":"Y"}');
    CheckNoError(Self, 'editor_replace_range', T);
    CheckEquals('aXf'#10'Y'#10, Buffer, 'end_line/end_col');
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":1,"start_col":1,"new_text":"Z"}');
    CheckNoError(Self, 'editor_replace_range', T);
    CheckEquals('ZaXf'#10'Y'#10, Buffer, 'insert');
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":1,"start_col":1,"end_line":1,"end_col":2,"delete_len":1,"new_text":""}');
    CheckTrue(Pos('not both', T) > 0, 'both ends refused: ' + T);
    CheckEquals('ZaXf'#10'Y'#10, Buffer, 'unchanged after the refusal');
  finally
    Call('editor_revert', '{"file":' + JsonStr(F) + '}');
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    DeleteFile(F);
  end;
end;

{ A file the IDE saw missing and the shell created again (the rerun of
  TestEditorReplaceRange): the IDE's file cache still said missing, and
  opening it showed the modal "File not found".  A missing file is an error
  of the tool, without the dialog. }
procedure TTestToolSmoke.TestEditorFileDeletedAndCreatedAgain;
var
  F, T : string;
  SL   : TStringList;

  procedure Write;
  begin
    SL := TStringList.Create;
    try
      SL.Text := 'unit mcprecreated;' + LineEnding + 'interface' + LineEnding +
                 'implementation' + LineEnding + 'end.';
      SL.SaveToFile(F);
    finally
      SL.Free;
    end;
  end;

begin
  F := GetTempDir(False) + 'mcprecreated.pas';
  Write;
  try
    CheckNoError(Self, 'editor_open', Call('editor_open', '{"file":' + JsonStr(F) + '}'));
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    DeleteFile(F);
    Call('code_get_outline', '{"file":' + JsonStr(F) + '}');   { the IDE looks for it }
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":1,"start_col":1,"new_text":"// x\n"}');
    CheckTrue(Pos('File not found', T) > 0, 'missing: ' + T);
    T := Call('editor_open', '{"file":' + JsonStr(F) + '}');
    CheckTrue(Pos('File not found', T) > 0, 'editor_open, missing: ' + T);
    Write;
    T := Call('editor_replace_range', '{"file":' + JsonStr(F) +
      ',"start_line":1,"start_col":1,"new_text":"// x\n"}');
    CheckNoError(Self, 'editor_replace_range on the new file', T);
  finally
    Call('editor_revert', '{"file":' + JsonStr(F) + '}');
    Call('editor_close', '{"file":' + JsonStr(F) + '}');
    DeleteFile(F);
  end;
end;

procedure TTestToolSmoke.TestProjectGetSettings;
var
  T : string;
begin
  T := Call('project_get_settings', '{}');
  if (Pos('TOOL ERROR', T) = 1) and (Pos('project', LowerCase(T)) > 0) then
    Ignore('no project open: ' + T);
  CheckNoError(Self, 'project_get_settings', T);
  CheckTrue(Pos('"project_file"', T) > 0, 'settings name the project: ' + T);
  { the debug-run switches are reported, as booleans and a level }
  CheckTrue(Pos('"heaptrc":', T) > 0, 'heaptrc is reported: ' + T);
  CheckTrue(Pos('"range_checks":', T) > 0, 'range_checks is reported: ' + T);
  CheckTrue(Pos('"optimization":', T) > 0, 'optimization is reported: ' + T);
  CheckTrue(Pos('"build_mode":', T) > 0, 'the active build mode is reported: ' + T);
  CheckTrue(Pos('"build_modes":[', T) > 0, 'the build modes are listed: ' + T);
  CheckTrue(Pos('"mode_options":[{"name":', T) > 0, 'each mode with its options: ' + T);
  CheckTrue(Pos('"active":true', T) > 0, 'the active mode is marked: ' + T);
  CheckTrue(Pos('"icon_bytes":', T) > 0, 'the icon is reported: ' + T);
  CheckTrue(Pos('"use_manifest":', T) > 0, 'use_manifest is reported: ' + T);
end;

procedure TTestToolSmoke.TestProjectSwitchesRefused;
{ A wrong switch value is refused before anything changes (the project is not touched). }
var
  Before, T : string;
begin
  Before := Call('project_get_settings', '{}');
  if Pos('TOOL ERROR', Before) = 1 then
    Ignore('no project open: ' + Before);
  T := Call('project_set_settings', '{"heaptrc":"yes","output_dir":"lib/never"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'a string is not a boolean: ' + T);
  CheckTrue(Pos('heaptrc', T) > 0, 'the message names the parameter: ' + T);
  T := Call('project_set_settings', '{"optimization":7,"output_dir":"lib/never"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'optimization 7 is refused: ' + T);
  CheckTrue(Pos('optimization', T) > 0, 'the message names the parameter: ' + T);
  T := Call('project_set_settings', '{"optimization":1.5}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'a fraction is refused: ' + T);
  T := Call('project_set_settings', '{"build_mode":"NoSuchMode","output_dir":"lib/never"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'an unknown build mode is refused: ' + T);
  CheckTrue(Pos('one of:', T) > 0, 'the refusal lists the known modes: ' + T);
  T := Call('project_set_settings', '{"icon":"no/such/icon.ico","output_dir":"lib/never"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'a missing icon file is refused: ' + T);
  CheckTrue(Pos('not found', T) > 0, T);
  { a file that exists but is not an .ico (the options file of the plugin) }
  T := Call('project_set_settings', '{"icon":"' + StringReplace(GOptionsFile, '\', '/', [rfReplaceAll]) +
    '","output_dir":"lib/never"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'a file that is no icon is refused: ' + T);
  CheckTrue(Pos('not a Windows .ico', T) > 0, T);
  T := Call('project_set_settings', '{"use_manifest":"yes"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'use_manifest must be a boolean: ' + T);
  CheckEquals(Before, Call('project_get_settings', '{}'), 'nothing changed');
end;

procedure TTestToolSmoke.TestProjectUnitSearchPath;
{ Issue from a user: no tool set the unit search path (-Fu in custom_options is not seen
  by the IDE's code tools).  Set, read back, and put the old value back. }
var
  Before, T, Old : string;
  D              : TJSONData;
begin
  Before := Call('project_get_settings', '{}');
  if Pos('TOOL ERROR', Before) = 1 then
    Ignore('no project open: ' + Before);
  D := GetJSON(Before);
  try
    CheckTrue(TJSONObject(D).IndexOfName('unit_search_path') >= 0, 'reported: ' + Before);
    Old := TJSONObject(D).Get('unit_search_path', '');
  finally
    D.Free;
  end;
  try
    T := Call('project_set_settings', '{"unit_search_path":"mcp_probe_a;mcp_probe_b"}');
    CheckNoError(Self, 'project_set_settings', T);
    CheckTrue(Pos('mcp_probe_a;mcp_probe_b', T) > 0, 'the answer shows it: ' + T);
    T := Call('project_get_settings', '{}');
    CheckTrue(Pos('mcp_probe_a;mcp_probe_b', T) > 0, 'read back: ' + T);
  finally
    Call('project_set_settings', '{"unit_search_path":' + JsonStr(Old) + '}');
  end;
  CheckEquals(Before, Call('project_get_settings', '{}'), 'the project is as it was');
end;

procedure TTestToolSmoke.TestProjectBuildOfAnotherProject;
{ project_build with project_file builds that .lpi with lazbuild and leaves the open project alone:
  its directory and settings are the same afterwards. }
var
  Lpi, DirBefore, SetBefore, T : string;
begin
  Lpi := TestsDir + 'debuggee' + PathDelim + 'mcpdebuggee.lpi';
  CheckTrue(FileExists(Lpi), 'the fixture exists: ' + Lpi);
  DirBefore := Call('project_get_directory', '{}');
  SetBefore := Call('project_get_settings', '{}');

  T := Call('project_build', '{"project_file":' + JsonStr(Lpi) + '}');
  CheckNoError(Self, 'project_build', T);
  CheckTrue(Pos('"success":true', T) > 0, 'built: ' + T);
  CheckTrue(Pos('lazbuild', T) > 0, 'by lazbuild: ' + T);
  CheckEquals(DirBefore, Call('project_get_directory', '{}'), 'the open project is the same');
  CheckEquals(SetBefore, Call('project_get_settings', '{}'), 'its settings are the same');

  { what is not a project file to build }
  T := Call('project_build', '{"project_file":"no/such/other.lpi"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'a missing file is an error: ' + T);
  CheckTrue(Pos('not found', T) > 0, 'says so: ' + T);
  T := Call('project_build', '{"project_file":' + JsonStr(ChangeFileExt(Lpi, '.lpr')) + '}');
  CheckTrue((Pos('TOOL ERROR', T) = 1) and (Pos('.lpi', T) > 0), 'only a .lpi: ' + T);
end;

procedure TTestToolSmoke.TestProjectFileOnlyForTheBuild;
{ The IDE runs and debugs its open project only, and a hidden project switch is not wanted:
  project_run and debug_run do not take project_file (project_open is the way to switch). }
var
  T : string;
begin
  T := Call('project_run', '{"project_file":"x.lpi","timeout_s":0}');
  CheckTrue((Pos('TOOL ERROR', T) = 1) and (Pos('project_file', T) > 0), 'project_run: ' + T);
  T := Call('debug_run', '{"project_file":"x.lpi"}');
  CheckTrue((Pos('TOOL ERROR', T) = 1) and (Pos('project_file', T) > 0), 'debug_run: ' + T);
end;

procedure TTestToolSmoke.TestProjectOpenAlreadyOpen;
{ Opening the active project again changes nothing and says so. }
var
  T, Prj : string;
  D      : TJSONData;
begin
  T := Call('project_get_settings', '{}');
  if Pos('TOOL ERROR', T) = 1 then
    Ignore('no project open: ' + T);
  D := GetJSON(T);
  try
    Prj := TJSONObject(D).Get('project_file', '');
  finally
    D.Free;
  end;
  if Prj = '' then
    Ignore('the open project has no file yet');
  T := Call('project_open', '{"file_path":' + JsonStr(Prj) + '}');
  CheckNoError(Self, 'project_open', T);
  D := GetJSON(T);
  try
    CheckTrue(TJSONObject(D).Get('already_open', False), 'already_open: ' + T);
    CheckTrue(SameFileName(Prj, TJSONObject(D).Get('project_file', '')), T);
  finally
    D.Free;
  end;
end;

procedure TTestToolSmoke.TestPackageGetInfo;
{ The plugin's own package: resolved requirements, its files, and the IDE as user. }
var
  T : string;
begin
  T := Call('package_get_info', '{"package_name":"LazMcpAssistant","files":true}');
  CheckNoError(Self, 'package_get_info', T);
  CheckTrue(Pos('"name":"IDEIntf","status":"ok"', T) > 0, 'IDEIntf resolved: ' + T);
  CheckTrue(Pos('"unit":"McpToolsPackages"', T) > 0, 'files listed: ' + T);
  CheckTrue(Pos('"required_by":["IDE"]', T) > 0, 'installed in the IDE: ' + T);
end;

procedure TTestToolSmoke.TestPackageFindUnit;
var
  T : string;
begin
  T := Call('package_find_unit', '{"unit_name":"synedit"}');
  CheckNoError(Self, 'package_find_unit', T);
  CheckTrue(Pos('"package":"SynEdit"', T) > 0, 'SynEdit unit is in package SynEdit: ' + T);
  T := Call('package_find_unit', '{"unit_name":"NoSuchUnitXyz"}');
  CheckTrue(Pos('"packages":[]', T) > 0, 'unknown unit: no packages: ' + T);
end;

{ ide_show_markdown with file: either-or with markdown, a tab per file that follows it.
  The argument rules need no window; showing a tab does, so it only runs with
  MCP_DEBUG_TESTS like the other window tests. }
procedure TTestToolSmoke.TestShowMarkdownFile;
var
  T, T2, F : string;
  SL : TStringList;
begin
  T := Call('ide_show_markdown', '{}');
  CheckTrue(Pos('is required', T) > 0, 'neither: ' + T);
  F := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'mcpshowmd.md';
  T := Call('ide_show_markdown', '{"markdown":"# x","file":' + JsonStr(F) + '}');
  CheckTrue(Pos('not both', T) > 0, 'both: ' + T);
  T := Call('ide_show_markdown', '{"file":' + JsonStr(F + '.nothere') + '}');
  CheckTrue(Pos('no such file', T) > 0, 'missing file: ' + T);
  if GetEnvironmentVariable('MCP_DEBUG_TESTS') = '' then Exit;
  SL := TStringList.Create;
  try
    SL.Text := '# Shown from a file' + LineEnding;
    SL.SaveToFile(F);
  finally
    SL.Free;
  end;
  try
    T := Call('ide_show_markdown', '{"file":' + JsonStr(F) + '}');
    CheckTrue(Pos('"follows_file":true', T) > 0, 'shown: ' + T);
    T2 := Call('ide_show_markdown', '{"file":' + JsonStr(F) + '}');
    CheckEquals(Copy(T, Pos('"tab":', T), 12), Copy(T2, Pos('"tab":', T2), 12),
      'the same file reuses its tab');
  finally
    DeleteFile(F);
  end;
end;

{ package_uninstall runs on ide_rebuild's path now: an unknown package is
  refused there, before anything is stopped or rebuilt }
procedure TTestToolSmoke.TestPackageUninstallUnknown;
var
  T : string;
begin
  T := Call('package_uninstall', '{"package_name":"NoSuchPackageXyz"}');
  CheckTrue(Pos('Package not found: NoSuchPackageXyz', T) > 0, 'refused: ' + T);
  T := Call('package_uninstall', '{}');
  CheckTrue(Pos('package_name or lpk_path required', T) > 0, 'no name: ' + T);
  CheckEquals(200, McpPost('{"jsonrpc":"2.0","id":1,"method":"ping"}').Code,
    'the IDE is still up');
end;

{ code_add_uses works on the editor's unsaved text and leaves the file on disk
  as it was (it used to save the buffer first), so editor_revert gets back to
  the file as saved }
procedure TTestToolSmoke.TestCodeToolsKeepDiskUntouched;
var
  F, T, Orig : string;
  SL         : TStringList;

  function DiskText: string;
  begin
    SL.LoadFromFile(F);
    Result := SL.Text;
  end;

begin
  F  := GetTempDir(False) + 'mcpkeepdisk' + PathDelim + 'keepdisk.pas';
  ForceDirectories(ExtractFileDir(F));
  SL := TStringList.Create;
  try
    SL.Text := 'unit keepdisk;' + LineEnding + '{$mode objfpc}{$H+}' + LineEnding +
               'interface' + LineEnding + 'implementation' + LineEnding + 'end.' + LineEnding;
    SL.SaveToFile(F);
    Orig := DiskText;
    try
      Call('editor_open', '{"file":' + JsonStr(F) + '}');
      Call('editor_edit_text', '{"file":' + JsonStr(F) +
           ',"old_text":"interface","new_text":"// unsaved\ninterface"}');
      T := Call('code_add_uses', '{"file":' + JsonStr(F) + ',"unit_name":"Classes"}');
      CheckNoError(Self, 'code_add_uses', T);
      CheckEquals(Orig, DiskText, 'file on disk unchanged');
      T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
      CheckTrue((Pos('// unsaved', T) > 0) and (Pos('Classes', T) > 0),
        'both edits are in the buffer: ' + T);
      Call('editor_revert', '{"file":' + JsonStr(F) + '}');
      T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
      CheckTrue((Pos('// unsaved', T) = 0) and (Pos('Classes', T) = 0),
        'revert is the saved file: ' + T);
    finally
      Call('editor_revert', '{"file":' + JsonStr(F) + '}');
      Call('editor_close', '{"file":' + JsonStr(F) + '}');
      DeleteFile(F);
      RemoveDir(ExtractFileDir(F));
    end;
  finally
    SL.Free;
  end;
end;

{ ide_list_windows names the windows of the IDE, ide_get_window reads one; an id that is not a window
  is refused }
procedure TTestToolSmoke.TestIdeWindows;
var
  T, Id : string;
  P     : Integer;
begin
  T := Call('ide_list_windows', '{}');
  CheckTrue(Pos('TOOL ERROR', T) <> 1, 'listed: ' + T);
  CheckTrue(Pos('"kind":"ide"', T) > 0, 'the main window of the IDE is in the list: ' + T);
  P := Pos('"id":"', T);
  CheckTrue(P > 0, 'every window has an id: ' + T);
  Id := Copy(T, P + 6, Pos('"', Copy(T, P + 6, 40)) - 1);
  T := Call('ide_get_window', '{"id":' + JsonStr(Id) + ',"max_chars":50}');
  CheckTrue(Pos('TOOL ERROR', T) <> 1, 'read: ' + T);
  CheckTrue(Pos('"text_parts"', T) > 0, 'the answer has its text parts: ' + T);
  T := Call('ide_get_window', '{"id":"w1"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'an id that is no window is refused: ' + T);
  CheckTrue(Pos('No window', T) > 0, 'and says why: ' + T);
end;

{ editor_undo and editor_redo walk the editor's own stack: one tool edit is one step; to_saved goes
  back to the file on disk; a file that is not open is refused, nothing is opened }
procedure TTestToolSmoke.TestEditorUndoRedo;
var
  F, T : string;
  SL   : TStringList;
begin
  F  := GetTempDir(False) + 'mcpundo' + PathDelim + 'undo.pas';
  ForceDirectories(ExtractFileDir(F));
  SL := TStringList.Create;
  try
    SL.Text := 'unit undo;' + LineEnding + '{$mode objfpc}{$H+}' + LineEnding +
               'interface' + LineEnding + 'implementation' + LineEnding + 'end.' + LineEnding;
    SL.SaveToFile(F);
    try
      T := Call('editor_undo', '{"file":' + JsonStr(F) + '}');
      CheckTrue(Pos('TOOL ERROR', T) = 1, 'not open: refused: ' + T);
      CheckTrue(Pos('not open', T) > 0, 'says why: ' + T);
      CheckTrue(Pos('undo.pas', Call('editor_list_open', '{}')) = 0, 'nothing was opened');

      Call('editor_open', '{"file":' + JsonStr(F) + '}');
      Call('editor_edit_text', '{"file":' + JsonStr(F) +
           ',"old_text":"interface","new_text":"// one\ninterface"}');
      Call('editor_edit_text', '{"file":' + JsonStr(F) +
           ',"old_text":"implementation","new_text":"// two\nimplementation"}');

      T := Call('editor_undo', '{"file":' + JsonStr(F) + '}');
      CheckNoError(Self, 'editor_undo', T);
      CheckTrue(Pos('"steps":1', T) > 0, 'one step: ' + T);
      CheckTrue(Pos('"can_redo":true', T) > 0, 'can redo: ' + T);
      T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
      CheckTrue((Pos('// two', T) = 0) and (Pos('// one', T) > 0), 'only the last edit is undone: ' + T);

      T := Call('editor_redo', '{"file":' + JsonStr(F) + '}');
      CheckTrue(Pos('"steps":1', T) > 0, 'redo took a step: ' + T);
      CheckTrue(Pos('"can_redo":false', T) > 0, 'nothing more to redo: ' + T);
      T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
      CheckTrue(Pos('// two', T) > 0, 'redone: ' + T);

      T := Call('editor_undo', '{"file":' + JsonStr(F) + ',"to_saved":true}');
      CheckTrue(Pos('"steps":2', T) > 0, 'two steps back to the saved file: ' + T);
      CheckTrue(Pos('"modified":false', T) > 0, 'not modified any more: ' + T);
      T := Call('editor_read_file', '{"file":' + JsonStr(F) + '}');
      CheckTrue((Pos('// one', T) = 0) and (Pos('// two', T) = 0), 'both edits gone: ' + T);

      T := Call('editor_undo', '{"file":' + JsonStr(F) + '}');
      CheckTrue(Pos('"steps":0', T) > 0, 'nothing left to undo: ' + T);
      T := Call('editor_undo', '{"file":' + JsonStr(F) + ',"steps":0}');
      CheckTrue(Pos('TOOL ERROR', T) = 1, 'steps 0 refused: ' + T);
    finally
      Call('editor_revert', '{"file":' + JsonStr(F) + '}');
      Call('editor_close', '{"file":' + JsonStr(F) + '}');
      DeleteFile(F);
      RemoveDir(ExtractFileDir(F));
    end;
  finally
    SL.Free;
  end;
end;

{ editor_save all writes every modified editor (it would also write any other unsaved buffer
  of the IDE under test, which is the point of the tool) }
procedure TTestToolSmoke.TestEditorSaveAll;
var
  Dir, A, B, T : string;
  SL           : TStringList;
  procedure Make(const AFile: string);
  begin
    SL.Text := 'unit x;' + LineEnding + 'interface' + LineEnding + 'implementation' + LineEnding +
               'end.' + LineEnding;
    SL.SaveToFile(AFile);
  end;
  function OnDisk(const AFile: string): string;
  begin
    SL.LoadFromFile(AFile);
    Result := SL.Text;
  end;
begin
  Dir := GetTempDir(False) + 'mcpsaveall' + PathDelim;
  A := Dir + 'a.pas';
  B := Dir + 'b.pas';
  ForceDirectories(Dir);
  SL := TStringList.Create;
  try
    Make(A); Make(B);
    try
      Call('editor_open', '{"file":' + JsonStr(A) + '}');
      Call('editor_open', '{"file":' + JsonStr(B) + '}');
      Call('editor_edit_text', '{"file":' + JsonStr(A) + ',"old_text":"interface","new_text":"// in a\ninterface"}');
      Call('editor_edit_text', '{"file":' + JsonStr(B) + ',"old_text":"interface","new_text":"// in b\ninterface"}');
      CheckTrue(Pos('// in a', OnDisk(A)) = 0, 'not written yet');

      T := Call('editor_save', '{"all":true,"file":' + JsonStr(A) + '}');
      CheckTrue(Pos('TOOL ERROR', T) = 1, 'file and all together are refused: ' + T);
      CheckTrue(Pos('// in a', OnDisk(A)) = 0, 'and nothing was written');

      T := Call('editor_save', '{"all":true}');
      CheckNoError(Self, 'editor_save', T);
      CheckTrue(Pos('a.pas', T) > 0, 'a is listed: ' + T);
      CheckTrue(Pos('b.pas', T) > 0, 'b is listed: ' + T);
      CheckTrue(Pos('"failed":[]', T) > 0, 'nothing failed: ' + T);
      CheckTrue(Pos('// in a', OnDisk(A)) > 0, 'a is on disk');
      CheckTrue(Pos('// in b', OnDisk(B)) > 0, 'b is on disk');

      T := Call('editor_save', '{"all":true}');
      CheckTrue(Pos('"saved_count":0', T) > 0, 'a second call has nothing to do: ' + T);
    finally
      Call('editor_close', '{"file":' + JsonStr(A) + '}');
      Call('editor_close', '{"file":' + JsonStr(B) + '}');
      DeleteFile(A); DeleteFile(B);
      RemoveDir(Dir);
    end;
  finally
    SL.Free;
  end;
end;

{ a package the IDE can't resolve is refused: added, it leaves a modal
  "Broken dependency" that fails every later build }
procedure TTestToolSmoke.TestAddUnknownPackageRefused;
var
  T : string;
begin
  T := Call('project_add_package', '{"package_name":"NoSuchPackageXyz"}');
  CheckTrue(Pos('TOOL ERROR', T) = 1, 'refused: ' + T);
  CheckTrue((Pos('Package not found: NoSuchPackageXyz', T) > 0) or
            (Pos('No active project', T) > 0), 'says why: ' + T);
end;

{ a missing required or a misspelt parameter is refused before the tool runs }
procedure TTestToolSmoke.TestArgsValidated;
var
  T : string;
begin
  T := Call('code_replace_procedure_body', '{"file":"x.pas","proc_name":"P"}');
  CheckTrue(Pos('Missing required parameter(s): new_body', T) > 0, 'missing: ' + T);
  T := Call('editor_replace_range', '{"file":"x.pas","text":"y"}');
  CheckTrue(Pos('Unknown parameter(s): text', T) > 0, 'unknown: ' + T);
  CheckTrue(Pos('Accepted by editor_replace_range', T) > 0, 'accepted listed: ' + T);
  CheckTrue(Pos('did you mean new_text', T) > 0, 'a near name is suggested: ' + T);
  T := Call('editor_open', '{"form_file":"x.pas"}');
  CheckTrue(Pos('did you mean file', T) > 0, 'one name inside the other: ' + T);
  T := Call('git_log', '{"limt":3}');
  CheckTrue(Pos('did you mean limit', T) > 0, 'a typo is suggested: ' + T);
  T := Call('git_log', '{"zzzzzz":3}');
  CheckTrue((Pos('Unknown parameter(s): zzzzzz.', T) > 0) and (Pos('did you mean', T) = 0),
    'nothing near, no guess: ' + T);
end;

procedure TTestToolSmoke.TestProjectListPackages;
var
  T : string;
begin
  T := Call('project_list_packages', '{"recursive":true}');
  if (Pos('TOOL ERROR', T) = 1) and (Pos('project', LowerCase(T)) > 0) then
    Ignore('no project open: ' + T);
  CheckNoError(Self, 'project_list_packages', T);
  CheckTrue(Pos('"requires"', T) > 0, 'direct requirements: ' + T);
  CheckTrue(Pos('"compile_order"', T) > 0, 'recursive graph: ' + T);
end;

procedure TTestToolSmoke.TestDebugGetState;
var
  T : string;
begin
  T := Call('debug_get_state', '{}');
  CheckNoError(Self, 'debug_get_state', T);
  CheckTrue(Pos('"state"', T) > 0, 'debugger state reported: ' + T);
end;

end.

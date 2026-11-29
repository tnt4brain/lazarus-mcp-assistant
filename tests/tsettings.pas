{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit TSettings;

{ TTestSettingsFile — mcpassistantoptions.xml round trip (McpSettingsFile),
  on a temporary file.  No running server required. }

{$mode objfpc}{$H+}

interface

uses
  fpcunit, testregistry;

type
  TTestSettingsFile = class(TTestCase)
  private
    FFile : string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestMissingFileGivesDefaults;
    procedure TestRoundTrip;
    procedure TestObsoleteKeysRemoved;
    procedure TestConfigArgsKeptAndEmptyAllowed;
  end;

implementation

uses
  Classes, SysUtils, McpSettingsFile, McpLauncher;

procedure TTestSettingsFile.SetUp;
begin
  FFile := IncludeTrailingPathDelimiter(GetTempDir) +
           Format('mcp-settings-test-%d.xml', [Random(1000000)]);
  DeleteFile(FFile);
end;

procedure TTestSettingsFile.TearDown;
begin
  DeleteFile(FFile);
end;

procedure TTestSettingsFile.TestMissingFileGivesDefaults;
var
  S : TMcpIdeSettings;
begin
  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    CheckEquals(FFile, S.ConfigFileName);
    CheckEquals('', S.ClaudePath);
    CheckEquals(MCP_DEFAULT_CONFIG_ARGS, S.ConfigArgs, 'Claude Code''s arguments by default');
    CheckEquals('', S.GitPath);
    CheckEquals('default', S.WinTerminal, 'Windows keeps its console by default');
    CheckFalse(S.AllowPackageInstall, 'installing packages is off by default');
    CheckEquals('127.0.0.1', S.ListenAddress, 'listens on the loopback by default');
    CheckEquals('ask', S.ReviewPolicy, 'a changed file with unsaved edits asks by default');
    CheckEquals(0, S.MarkdownZoom, 'the Markdown view starts at its default size');
    CheckTrue(S.AutoStartServer, 'the server starts with the IDE by default');
  finally
    S.Free;
  end;
end;

procedure TTestSettingsFile.TestRoundTrip;
var
  S : TMcpIdeSettings;
begin
  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    S.ServerToken         := 'tok123';
    S.ServerPort          := 54321;
    S.LastConfigPath      := 'C:\cfg\mcp.json';
    S.ClaudePath          := '/opt/claude/bin/claude';
    S.WorkingDirectory    := 'D:\work dir';
    S.ExtraClaudeArgs     := '--model opus "quoted arg"';
    S.TerminalCommand     := 'kitty -e';
    S.WinTerminal         := 'wt';
    S.WinTerminalCustom   := 'myterm.exe --cwd {dir} -- {cmd}';
    S.GitPath             := 'C:\Program Files\Git\cmd\git.exe';
    S.AllowPackageInstall := True;
    S.ListenAddress       := '192.168.1.5';
    S.ReviewPolicy        := 'disk';
    S.MarkdownZoom        := -3;
    S.AutoStartServer     := False;
    S.SaveSettings;
  finally
    S.Free;
  end;
  CheckTrue(FileExists(FFile), 'SaveSettings writes the file');

  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    CheckEquals('tok123', S.ServerToken);
    CheckEquals(54321, S.ServerPort);
    CheckEquals('C:\cfg\mcp.json', S.LastConfigPath);
    CheckEquals('/opt/claude/bin/claude', S.ClaudePath);
    CheckEquals('D:\work dir', S.WorkingDirectory);
    CheckEquals('--model opus "quoted arg"', S.ExtraClaudeArgs);
    CheckEquals('kitty -e', S.TerminalCommand);
    CheckEquals('wt', S.WinTerminal);
    CheckEquals('myterm.exe --cwd {dir} -- {cmd}', S.WinTerminalCustom);
    CheckEquals('C:\Program Files\Git\cmd\git.exe', S.GitPath);
    CheckTrue(S.AllowPackageInstall);
    CheckEquals('192.168.1.5', S.ListenAddress);
    CheckEquals('disk', S.ReviewPolicy);
    CheckEquals(-3, S.MarkdownZoom, 'a zoom below the default survives too');
    CheckFalse(S.AutoStartServer, 'the choice not to start with the IDE survives');
  finally
    S.Free;
  end;
end;

procedure TTestSettingsFile.TestObsoleteKeysRemoved;
var
  SL : TStringList;
  S  : TMcpIdeSettings;
begin
  SL := TStringList.Create;
  try
    SL.Text :=
      '<?xml version="1.0" encoding="UTF-8"?>' + LineEnding +
      '<CONFIG>' + LineEnding +
      '  <Server Token="old" Port="1234" ExecutablePath="x" Arguments="y"/>' + LineEnding +
      '  <Claude ApiKey="sk-secret" Model="m" Path="/bin/claude"/>' + LineEnding +
      '  <System Prompt="p"/>' + LineEnding +
      '</CONFIG>';
    SL.SaveToFile(FFile);

    S := TMcpIdeSettings.Create;
    try
      S.LoadSettings(FFile);
      CheckEquals('old', S.ServerToken);
      CheckEquals('/bin/claude', S.ClaudePath);
      CheckEquals(MCP_DEFAULT_CONFIG_ARGS, S.ConfigArgs,
        'a file from before the setting existed keeps Claude Code''s arguments');
      CheckTrue(S.AutoStartServer, 'a file from before the setting existed still starts the server');
      S.SaveSettings;
    finally
      S.Free;
    end;

    SL.LoadFromFile(FFile);
    CheckEquals(0, Pos('sk-secret', SL.Text), 'the plain-text API key is deleted');
    CheckEquals(0, Pos('ExecutablePath', SL.Text));
    CheckEquals(0, Pos('<System', SL.Text));
    CheckEquals(0, Pos('Model=', SL.Text));
    CheckTrue(Pos('/bin/claude', SL.Text) > 0, 'current settings are kept');
  finally
    SL.Free;
  end;
end;

{ Another assistant: its own arguments, or none.  An empty entry is a choice, not a
  missing one, so it must not come back as Claude Code's. }
procedure TTestSettingsFile.TestConfigArgsKeptAndEmptyAllowed;
var
  S : TMcpIdeSettings;
begin
  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    S.ConfigArgs := '--config {config}';
    S.SaveSettings;
  finally
    S.Free;
  end;
  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    CheckEquals('--config {config}', S.ConfigArgs);
    S.ConfigArgs := '';
    S.SaveSettings;
  finally
    S.Free;
  end;
  S := TMcpIdeSettings.Create;
  try
    S.LoadSettings(FFile);
    CheckEquals('', S.ConfigArgs, 'empty stays empty');
  finally
    S.Free;
  end;
end;

initialization
  Randomize;
  RegisterTest(TTestSettingsFile);
end.

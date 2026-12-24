{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpOptions;

{ The plugin's page in Tools > Options ("MCP Assistant").  Values live in
  McpSettings (mcpassistantoptions.xml): ReadSettings shows them, OK
  (WriteSettings) stores and saves them, Cancel changes nothing.  Server
  state (token, port, last config path) is not shown. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Controls, StdCtrls, ExtCtrls, EditBtn, Forms,
  IDEOptionsIntf, IDEOptEditorIntf, MenuIntf;

type
  { Options group; the settings themselves are in McpSettings. }
  TMcpOptionsGroup = class(TAbstractIDEEnvironmentOptions)
  public
    class function GetGroupCaption: string; override;
    class function GetInstance: TAbstractIDEOptions; override;
  end;

  TMcpOptionsFrame = class(TAbstractIDEOptionsEditor)
  private
    FTop             : Integer;
    FClaudeGroup     : TGroupBox;
    FToolsGroup      : TGroupBox;
    FSecurityGroup   : TGroupBox;
    FClaudePath      : TFileNameEdit;
    FWorkDir         : TDirectoryEdit;
    FConfigArgs      : TEdit;     { how the assistant gets the MCP config }
    FExtraArgs       : TEdit;
    FTerminal        : TEdit;     { Unix: terminal command; Windows: custom template }
    FWinChoice       : TComboBox; { Windows: the terminal host }
    FWinIds          : TStringList;
    FGitPath        : TFileNameEdit;
    FHelpFolders    : TEdit;     { more folders with .chm files (help_list) }
    FAllowInstall    : TCheckBox;
    FAliasStrict     : TCheckBox;
    FReviewGroup     : TGroupBox;
    FReviewPolicy    : TComboBox;  { ask, editor wins, disk wins (ADR-025) }
    FServerGroup     : TGroupBox;
    FAutoStart       : TCheckBox;  { start the server with the IDE }
    FListen          : TEdit;
    FListenNote      : TLabel;
    FFileLabel       : TLabel;
    FTestBtn         : TButton;    { Server: the connection test (ADR-032) }
    FTestOut         : TMemo;
    FTestTimer       : TTimer;
    FTestThread      : TThread;
    procedure ListenChanged(Sender: TObject);
    procedure TestClicked(Sender: TObject);
    procedure TestTick(Sender: TObject);
    procedure WinChoiceChanged(Sender: TObject);
    procedure FillWinChoices;
    function AddGroup(const ACaption: string): TGroupBox;
    function AddLabel(AParent: TWinControl; const ACaption: string): TLabel;
    procedure Place(AControl: TControl; AParent: TWinControl; ASpaceAfter: Integer = 8);
    procedure UpdateHints;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    function GetTitle: string; override;
    procedure Setup(ADialog: TAbstractOptionsEditorDialog); override;
    procedure ReadSettings(AOptions: TAbstractIDEOptions); override;
    procedure WriteSettings(AOptions: TAbstractIDEOptions); override;
    class function SupportedOptionsClass: TAbstractIDEOptionsClass; override;
  end;

var
  McpOptionsGroupIndex : Integer;
  { Tools > MCP Assistant > Allow Assistants to Install Packages }
  McpAllowInstallCmd   : TIDEMenuCommand = nil;

{ Register the page; call from the package's Register. }
procedure RegisterMcpOptionsPage;
{ Make the menu checkmark match McpSettings.AllowPackageInstall. }
procedure McpSyncAllowInstallMenu;

implementation

{$R *.lfm}

uses
  FileUtil,
  McpIdeState, McpLauncher, McpIdeServer, McpUtils, McpTokensOptions, McpLoggingOptions, McpFoldersOptions,
  McpSelfTest;

type
  { Runs the connection test off the main thread: check 5 needs the main thread free.  Holds
    copies only, so the page may close while it runs. }
  TMcpTestThread = class(TThread)
  private
    FHost  : string;
    FPort  : Word;
    FToken : string;
  public
    Text : string;
    constructor Create(const AHost: string; APort: Word; const AToken: string);
    procedure Execute; override;
  end;

constructor TMcpTestThread.Create(const AHost: string; APort: Word; const AToken: string);
begin
  FHost  := AHost;
  FPort  := APort;
  FToken := AToken;
  inherited Create(False);
end;

procedure TMcpTestThread.Execute;
begin
  try
    Text := McpSelfTestText(McpRunSelfTest(FHost, FPort, FToken));
  except
    on E: Exception do Text := 'The test itself failed: ' + E.Message;
  end;
end;

{ TMcpOptionsGroup }

class function TMcpOptionsGroup.GetGroupCaption: string;
begin
  Result := 'MCP Assistant';
end;

class function TMcpOptionsGroup.GetInstance: TAbstractIDEOptions;
begin
  Result := nil;  { no options object: the frame reads McpSettings }
end;

{ TMcpOptionsFrame }

function TMcpOptionsFrame.AddGroup(const ACaption: string): TGroupBox;
begin
  Result := TGroupBox.Create(Self);
  Result.Caption  := ACaption;
  Result.AutoSize := True;
  Result.ChildSizing.LeftRightSpacing := 8;
  Result.ChildSizing.TopBottomSpacing := 6;
  Result.Align    := alTop;
  Result.BorderSpacing.Bottom := 8;
  Result.Top      := FTop;  { alTop keeps creation order via Top }
  Inc(FTop, 1000);
  Result.Parent   := Self;
end;

function TMcpOptionsFrame.AddLabel(AParent: TWinControl; const ACaption: string): TLabel;
begin
  Result := TLabel.Create(Self);
  Result.Caption := ACaption;
  Result.WordWrap := True;
  Place(Result, AParent, 2);
end;

procedure TMcpOptionsFrame.Place(AControl: TControl; AParent: TWinControl;
  ASpaceAfter: Integer);
begin
  AControl.Align := alTop;
  AControl.BorderSpacing.Bottom := ASpaceAfter;
  AControl.Top   := FTop;
  Inc(FTop, 100);
  AControl.Parent := AParent;
end;

constructor TMcpOptionsFrame.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FTop := 0;

  FClaudeGroup := AddGroup('Assistant to launch (Launch MCP Assistant; Claude Code by default)');
  AddLabel(FClaudeGroup, 'Executable (empty: claude on PATH; for another assistant ' +
                         'enter its full path):');
  FClaudePath := TFileNameEdit.Create(Self);
  Place(FClaudePath, FClaudeGroup);
  AddLabel(FClaudeGroup, 'Working directory (empty: the project''s directory):');
  FWorkDir := TDirectoryEdit.Create(Self);
  Place(FWorkDir, FClaudeGroup);
  AddLabel(FClaudeGroup, 'Arguments that hand over the MCP config, space-separated; {config} ' +
                         'is the config file. Claude Code: ' + MCP_DEFAULT_CONFIG_ARGS +
                         '. Empty: the assistant gets none (it is set up to find the server itself):');
  FConfigArgs := TEdit.Create(Self);
  Place(FConfigArgs, FClaudeGroup);
  AddLabel(FClaudeGroup, 'Extra command-line options (space-separated), ' +
                         'e.g. --model claude-opus-5-5:');
  FExtraArgs := TEdit.Create(Self);
  Place(FExtraArgs, FClaudeGroup);
  FWinIds := TStringList.Create;  { used on Windows only }
  {$IFDEF WINDOWS}
  AddLabel(FClaudeGroup, 'Terminal (only the ones installed are listed):');
  FWinChoice := TComboBox.Create(Self);
  FWinChoice.Style := csDropDownList;
  FWinChoice.OnChange := @WinChoiceChanged;
  Place(FWinChoice, FClaudeGroup);
  AddLabel(FClaudeGroup, 'Custom terminal: executable and arguments; {cmd} is the command ' +
                         'to run, {dir} the working directory, {script} the launch script, ' +
                         'e.g. myterm.exe --cwd {dir} -- {cmd}:');
  {$ELSE}
  AddLabel(FClaudeGroup, 'Terminal command, before "sh <script>" ' +
                         '(empty: detect), e.g. gnome-terminal -- or kitty -e:');
  {$ENDIF}
  FTerminal := TEdit.Create(Self);
  Place(FTerminal, FClaudeGroup);

  FToolsGroup := AddGroup('Tools');
  AddLabel(FToolsGroup, 'git executable (empty: git on PATH):');
  FGitPath := TFileNameEdit.Create(Self);
  Place(FGitPath, FToolsGroup);
  AddLabel(FToolsGroup, 'Folders with help (.chm) files for help_list, besides the docs/chm folder ' +
                        'of Lazarus; separate several with ; :');
  FHelpFolders := TEdit.Create(Self);
  Place(FHelpFolders, FToolsGroup);

  FReviewGroup := AddGroup('A file with unsaved edits changed on disk');
  AddLabel(FReviewGroup, 'What to do when a file changed on disk (an assistant wrote it) ' +
                         'while its editor holds unsaved edits:');
  FReviewPolicy := TComboBox.Create(Self);
  FReviewPolicy.Style := csDropDownList;
  FReviewPolicy.Items.Add('Ask me: open the review window');
  FReviewPolicy.Items.Add('The editor wins: keep my text, save the disk version as name.ext.agent');
  FReviewPolicy.Items.Add('The disk wins: the editor takes the disk text (Ctrl+Z undoes it)');
  Place(FReviewPolicy, FReviewGroup);

  FServerGroup := AddGroup('Server');
  FAutoStart := TCheckBox.Create(Self);
  FAutoStart.Caption := 'Start the server when the IDE starts (off: use Tools > MCP Assistant > ' +
                        'Start MCP Server; applied at the next IDE start)';
  Place(FAutoStart, FServerGroup, 2);
  AddLabel(FServerGroup, 'Listen on this IPv4 address (127.0.0.1: this machine only; ' +
                         '0.0.0.0: every interface):');
  FListen := TEdit.Create(Self);
  FListen.OnChange := @ListenChanged;
  Place(FListen, FServerGroup);
  FListenNote := AddLabel(FServerGroup, '');
  FTestBtn := TButton.Create(Self);
  FTestBtn.Caption := 'Test the connection';
  FTestBtn.Align   := alTop;
  FTestBtn.AutoSize := True;
  FTestBtn.OnClick := @TestClicked;
  FTestBtn.BorderSpacing.Top := 6;
  Place(FTestBtn, FServerGroup, 4);
  FTestOut := TMemo.Create(Self);
  FTestOut.ReadOnly   := True;
  FTestOut.ScrollBars := ssAutoVertical;
  FTestOut.WordWrap   := True;
  FTestOut.Height     := 120;
  FTestOut.Text       := 'Asks the running server what a client asks: initialize with the token, ' +
                         'tools/list, a wrong token, a call into the IDE.';
  Place(FTestOut, FServerGroup);
  FTestTimer := TTimer.Create(Self);
  FTestTimer.Enabled  := False;
  FTestTimer.Interval := 200;
  FTestTimer.OnTimer  := @TestTick;

  FSecurityGroup := AddGroup('Security');
  FAllowInstall := TCheckBox.Create(Self);
  FAllowInstall.Caption := 'Allow assistants to install packages';
  Place(FAllowInstall, FSecurityGroup, 2);
  AddLabel(FSecurityGroup, 'Each install is still shown to you for confirmation.');
  AddLabel(FSecurityGroup, 'Limiting the tools to folders: see the Directories page.');
  FAliasStrict := TCheckBox.Create(Self);
  FAliasStrict.Caption := 'Refuse old tool and parameter names (what 2.0 will do)';
  Place(FAliasStrict, FSecurityGroup, 2);

  FFileLabel := TLabel.Create(Self);
  FFileLabel.Align := alTop;
  FFileLabel.Top   := FTop;
  FFileLabel.Parent := Self;
end;

{ Windows: list Default, Custom and whichever hosts are installed. }
procedure TMcpOptionsFrame.FillWinChoices;
  procedure Add(const AId, ACaption: string);
  begin
    FWinIds.Add(AId);
    FWinChoice.Items.Add(ACaption);
  end;
begin
  if FWinChoice = nil then Exit;
  FWinIds.Clear;
  FWinChoice.Items.Clear;
  Add(MCP_TERM_DEFAULT, 'Default (claude in a new console)');
  if McpFindWindowsTerminal(MCP_TERM_CMD) <> '' then
    Add(MCP_TERM_CMD, 'Command Prompt');
  if McpFindWindowsTerminal(MCP_TERM_POWERSHELL) <> '' then
    Add(MCP_TERM_POWERSHELL, 'PowerShell');
  if McpFindWindowsTerminal(MCP_TERM_WT) <> '' then
    Add(MCP_TERM_WT, 'Windows Terminal');
  if McpFindWindowsTerminal(MCP_TERM_GITBASH) <> '' then
    Add(MCP_TERM_GITBASH, 'Git Bash');
  Add(MCP_TERM_CUSTOM, 'Custom');
end;

{ event handlers: the LCL fixes the signature, Sender is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpOptionsFrame.WinChoiceChanged(Sender: TObject);
begin
  FTerminal.Enabled := (FWinChoice.ItemIndex >= 0) and
    (FWinIds[FWinChoice.ItemIndex] = MCP_TERM_CUSTOM);
end;

procedure TMcpOptionsFrame.ListenChanged(Sender: TObject);
var
  A: string;
begin
  A := Trim(FListen.Text);
  if not McpValidListenAddress(A) then
    FListenNote.Caption := 'Not an IPv4 address: the change is not saved.'
  else if McpIsLoopback(A) then
    FListenNote.Caption := 'Only programs on this machine can connect. Applied when OK is pressed.'
  else
    FListenNote.Caption := 'Warning: other machines can connect. Everyone who has the token ' +
      'can drive this IDE (edit files, run programs), and the connection is not encrypted: ' +
      'use it on a network you trust, or tunnel it (ssh -L). Applied when OK is pressed.';
end;

procedure TMcpOptionsFrame.TestClicked(Sender: TObject);
begin
  if Assigned(FTestThread) then Exit;
  if not IsServerRunning then
  begin
    FTestOut.Text := 'FAILED  The server is not running in this IDE. Start it from the ' +
                     'Tools > MCP Assistant menu, or look at the Messages window.';
    Exit;
  end;
  FTestBtn.Enabled := False;
  FTestBtn.Caption := 'Testing...';
  FTestOut.Text := 'Testing ' + GetServerHost + ':' + IntToStr(GetServerPort) + ' ...';
  FTestThread := TMcpTestThread.Create(GetServerHost, GetServerPort, GetServerToken);
  FTestTimer.Enabled := True;
end;

procedure TMcpOptionsFrame.TestTick(Sender: TObject);
begin
  if not Assigned(FTestThread) or not FTestThread.Finished then Exit;
  FTestTimer.Enabled := False;
  FTestOut.Text := TMcpTestThread(FTestThread).Text;
  FreeAndNil(FTestThread);
  FTestBtn.Caption := 'Test the connection';
  FTestBtn.Enabled := True;
end;
{$POP}

destructor TMcpOptionsFrame.Destroy;
begin
  { a test still running finishes and frees itself: it holds no reference to this page }
  if Assigned(FTestThread) then
  begin
    if FTestThread.Finished then FTestThread.Free
    else FTestThread.FreeOnTerminate := True;
    FTestThread := nil;
  end;
  FWinIds.Free;
  inherited Destroy;
end;

function TMcpOptionsFrame.GetTitle: string;
begin
  Result := 'General';
end;

{ the options editor's override: the signature is fixed, ADialog is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpOptionsFrame.Setup(ADialog: TAbstractOptionsEditorDialog);
begin
end;
{$POP}

{ Grey text in an empty field: what is used when the field stays empty. }
function FoundOnPath(const AExe: string): string;
begin
  Result := FindDefaultExecutablePath(AExe);
  if Result <> '' then
    Result := Result + '  (from PATH)'
  else
    Result := AExe + ' is not on PATH: enter its full path';
end;

procedure TMcpOptionsFrame.UpdateHints;
{$IFNDEF WINDOWS}
var
  Argv : TStringList;
{$ENDIF}
begin
  FClaudePath.TextHint := FoundOnPath('claude');
  if Assigned(McpProject) and (McpProject.GetProjectDirectory <> '') then
    FWorkDir.TextHint := McpProject.GetProjectDirectory + '  (the project''s directory)'
  else
    FWorkDir.TextHint := 'the open project''s directory';
  FConfigArgs.TextHint := 'none';
  FExtraArgs.TextHint := 'none';
  {$IFDEF WINDOWS}
  FTerminal.TextHint := 'myterm.exe --cwd {dir} -- {cmd}';
  {$ELSE}
  Argv := TStringList.Create;
  try
    if McpTerminalArgs('', 'script', GetEnvironmentVariable('PATH'),
         {$IFDEF DARWIN}True{$ELSE}False{$ENDIF}, Argv) then
    begin
      {$IFDEF DARWIN}
      FTerminal.TextHint := 'Terminal.app';
      {$ELSE}
      FTerminal.TextHint := Argv[0] + ' ' + Argv[1] + '  (detected)';
      {$ENDIF}
    end
    else
      FTerminal.TextHint := 'no terminal found: enter one, e.g. kitty -e';
  finally
    Argv.Free;
  end;
  {$ENDIF}
  FGitPath.TextHint := FoundOnPath('git');
end;

{ the options editor's overrides: the signatures are fixed, AOptions is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpOptionsFrame.ReadSettings(AOptions: TAbstractIDEOptions);
begin
  if not Assigned(McpSettings) then Exit;
  UpdateHints;
  FClaudePath.Text     := McpSettings.ClaudePath;
  FWorkDir.Text        := McpSettings.WorkingDirectory;
  FConfigArgs.Text     := McpSettings.ConfigArgs;
  FExtraArgs.Text      := McpSettings.ExtraClaudeArgs;
  {$IFDEF WINDOWS}
  FillWinChoices;
  { a saved choice whose terminal is gone shows as Default }
  FWinChoice.ItemIndex := FWinIds.IndexOf(McpSettings.WinTerminal);
  if FWinChoice.ItemIndex < 0 then FWinChoice.ItemIndex := 0;
  FTerminal.Text       := McpSettings.WinTerminalCustom;
  WinChoiceChanged(nil);
  {$ELSE}
  FTerminal.Text       := McpSettings.TerminalCommand;
  {$ENDIF}
  FGitPath.Text       := McpSettings.GitPath;
  FHelpFolders.Text   := McpSettings.HelpFolders;
  FAllowInstall.Checked := McpSettings.AllowPackageInstall;
  FAliasStrict.Checked  := McpSettings.AliasStrict;
  case McpSettings.ReviewPolicy of
    'editor': FReviewPolicy.ItemIndex := 1;
    'disk':   FReviewPolicy.ItemIndex := 2;
  else
    FReviewPolicy.ItemIndex := 0;
  end;
  FAutoStart.Checked   := McpSettings.AutoStartServer;
  FListen.Text         := McpSettings.ListenAddress;
  ListenChanged(nil);
  FFileLabel.Caption   := 'Stored in ' + McpSettings.ConfigFileName;
end;
{$POP}

{ the options editor's overrides: the signatures are fixed, AOptions is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpOptionsFrame.WriteSettings(AOptions: TAbstractIDEOptions);
var
  Addr: string;
begin
  if not Assigned(McpSettings) then Exit;
  Addr := Trim(FListen.Text);
  if McpValidListenAddress(Addr) and (Addr <> McpSettings.ListenAddress) then
  begin
    McpSettings.ListenAddress := Addr;
    McpSettings.SaveSettings;
    { the server listens on the new address from now on; clients reconnect }
    if IsServerRunning then
    begin
      FinalizeMcpServer;
      InitializeMcpServer;
    end;
  end;
  McpSettings.AutoStartServer     := FAutoStart.Checked;
  McpSettings.ClaudePath          := Trim(FClaudePath.Text);
  McpSettings.WorkingDirectory    := Trim(FWorkDir.Text);
  McpSettings.ConfigArgs          := Trim(FConfigArgs.Text);
  McpSettings.ExtraClaudeArgs     := Trim(FExtraArgs.Text);
  {$IFDEF WINDOWS}
  if FWinChoice.ItemIndex >= 0 then
    McpSettings.WinTerminal       := FWinIds[FWinChoice.ItemIndex];
  McpSettings.WinTerminalCustom   := Trim(FTerminal.Text);
  {$ELSE}
  McpSettings.TerminalCommand     := Trim(FTerminal.Text);
  {$ENDIF}
  McpSettings.GitPath             := Trim(FGitPath.Text);
  McpSettings.HelpFolders         := Trim(FHelpFolders.Text);
  McpSettings.AllowPackageInstall := FAllowInstall.Checked;
  McpSettings.AliasStrict         := FAliasStrict.Checked;
  case FReviewPolicy.ItemIndex of
    1: McpSettings.ReviewPolicy := 'editor';
    2: McpSettings.ReviewPolicy := 'disk';
  else McpSettings.ReviewPolicy := 'ask';
  end;
  McpSettings.SaveSettings;
  McpSyncAllowInstallMenu;
end;
{$POP}

class function TMcpOptionsFrame.SupportedOptionsClass: TAbstractIDEOptionsClass;
begin
  Result := nil;
end;

{ Registration }

procedure RegisterMcpOptionsPage;
begin
  RegisterIDEOptionsEditor(McpOptionsGroupIndex, TMcpOptionsFrame, 1);
  RegisterMcpTokensPage(McpOptionsGroupIndex);
  RegisterMcpLoggingPage(McpOptionsGroupIndex);
  RegisterMcpFoldersPage(McpOptionsGroupIndex);
end;

procedure McpSyncAllowInstallMenu;
begin
  if Assigned(McpAllowInstallCmd) and Assigned(McpSettings) then
    McpAllowInstallCmd.Checked := McpSettings.AllowPackageInstall;
end;

initialization
  McpOptionsGroupIndex := GetFreeIDEOptionsGroupIndex(GroupEditor);
  RegisterIDEOptionsGroup(McpOptionsGroupIndex, TMcpOptionsGroup, False);
end.

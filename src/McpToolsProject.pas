{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpToolsProject;

{ Project lifecycle tools: ide_ping, ide_get_open_dialogs, ide_answer_dialog,
  project_get_directory, project_get_settings, project_set_settings,
  get_lazarus_reference, project_add_file, project_remove_file, project_clean,
  form_create, project_list_templates, project_create.
  Also owns KnowledgeText and IsDescriptorInteractive. }

{$mode objfpc}{$H+}

interface

uses McpDebugLease, LCLVersion;

function GetSystemPromptText: string;

implementation

uses
  Classes, SysUtils,
  LazIDEIntf, ProjectIntf, PackageIntf, SrcEditorIntf, LazFileUtils, FileUtil, CompOptsIntf,
  MacroIntf, Controls, Forms, StdCtrls, IDEDialogs, LCLPlatformDef, StrUtils, MenuIntf, ExtCtrls,
  Project, ProjectIcon, ModeMatrixOpts, TransferMacros,   { IdeProject/IdeConfig, linked via IdeDebugger }
  PackageDefs,
  fpjson, jsonparser,
  McpToolContext, McpToolHelpers, McpToolsPackages, McpDialogWatch, McpIdeListeners,
  McpSessionLog, McpToolLog, McpReport, McpConsent, McpNativeDialog, McpLimitedMode
  {$IF lcl_fullversion >= 4090000}, LazVersion, ProjectBuildMode{$ENDIF};   { moved out of LCLPlatformDef and Project in 5.0 }

{ ── Compiled-in reference knowledge & system prompt ─────────────────────── }

const
  KnowledgeText   : string = {$I lazarus_knowledge.inc};
  SystemPromptText: string = {$I system_prompt.inc};

{ ── Schema constants ─────────────────────────────────────────────────────── }

const
  SCHEMA_PING =
    '{"type":"object","properties":{}}';

  SCHEMA_REPORT =
    '{"type":"object","properties":{}}';

  SCHEMA_GET_OPEN_DIALOGS =
    '{"type":"object","properties":{}}';

  SCHEMA_ANSWER_DIALOG =
    '{"type":"object","properties":{' +
    '"button":{"type":"string","description":"Caption of the button to click, as shown ' +
    'by ide_get_open_dialogs buttons field (accelerator markers and case ignored)."},' +
    '"caption":{"type":"string","description":"Optional: the dialog''s caption from ' +
    'ide_get_open_dialogs, checked before clicking so a race (a different dialog took ' +
    'its place) is caught instead of clicking the wrong one."}},' +
    '"required":["button"]}';

  SCHEMA_GET_PROJECT_DIRECTORY =
    '{"type":"object","properties":{}}';

  SCHEMA_GET_PROJECT_SETTINGS =
    '{"type":"object","properties":{}}';

  SCHEMA_SET_PROJECT_SETTINGS =
    '{"type":"object","properties":{' +
    '"target_os":{"type":"string","description":"Target OS (e.g. win64, linux); empty string = host OS"},' +
    '"target_cpu":{"type":"string","description":"Target CPU (e.g. x86_64, aarch64); empty string = host CPU"},' +
    '"output_dir":{"type":"string","description":"Unit output directory; macros like $(TargetOS) are expanded at build time"},' +
    '"custom_options":{"type":"string","description":"Custom compiler options string (REPLACES existing value; read project_get_settings first to preserve existing flags)"},' +
    '"unit_search_path":{"type":"string","description":"Unit search path (Other unit files, -Fu), directories separated by semicolons, relative to the project folder or absolute (REPLACES the existing value; read project_get_settings first). Use this rather than -Fu in custom_options: the compiler honours both, but the IDE''s code tools (event handlers, find declaration) see only this one"},' +
    '"debug_info":{"type":"string","description":"Debug information (-g): none, dwarf3, dwarf2, dwarf2set, stabs or auto. The FpDebug debugger (debug_run) needs a dwarf format; rebuild afterwards"},' +
    '"build_mode":{"type":"string","description":"Make this build mode the active one (name as listed in build_modes of project_get_settings). Applied first: target_os, widgetset, the switches and the other settings in the same call change this mode. The other modes keep theirs"},' +
    '"icon":{"type":"string","description":"Application icon: the path of a Windows .ico file (relative to the project folder), \"default\" for the IDE''s icon, or \"none\" to remove it. Stored in the project and written next to it as <project>.ico at the next build"},' +
    '"use_manifest":{"type":"boolean","description":"Embed the Windows application manifest (visual styles, DPI awareness; Windows targets)"},' +
    '"heaptrc":{"type":"boolean","description":"Heap-leak report at exit (-gh, unit heaptrc). The report goes to stderr; project_run returns it as heap_report. Rebuild afterwards"},' +
    '"trash_variables":{"type":"boolean","description":"Fill new variables and heap blocks with junk to expose use of uninitialised data (-gt)"},' +
    '"line_info":{"type":"boolean","description":"Source lines in run-time error and heaptrc call stacks (-gl, unit lineinfo)"},' +
    '"io_checks":{"type":"boolean","description":"I/O checking (-Ci)"},' +
    '"range_checks":{"type":"boolean","description":"Range checking (-Cr)"},' +
    '"overflow_checks":{"type":"boolean","description":"Integer overflow checking (-Co)"},' +
    '"stack_checks":{"type":"boolean","description":"Stack checking (-Ct)"},' +
    '"assertions":{"type":"boolean","description":"Generate code for assert() (-Sa)"},' +
    '"smart_link":{"type":"boolean","description":"Smart-link units, a smaller executable (-CX -XX)"},' +
    '"verify_method_calls":{"type":"boolean","description":"Verify that a method is called on a valid object (-CR)"},' +
    '"optimization":{"type":"integer","description":"Optimization level 0 (none) to 3 (-O1..-O3)"},' +
    '"widgetset":{"type":"string","description":"LCL widgetset of the active build mode (win32, qt5, qt6, gtk2, gtk3, cocoa, ...); \"default\" or empty string = the platform''s default. Packages using the LCL are rebuilt for it at the next build"}}}';

  SCHEMA_ADD_FILE_TO_PROJECT =
    '{"type":"object","properties":{' +
    '"file":{"type":"string","description":"Absolute path to the existing .pas (or other source) file to add"}},' +
    '"required":["file"]}';

  SCHEMA_REMOVE_FILE_FROM_PROJECT =
    '{"type":"object","properties":{' +
    '"file":{"type":"string","description":"Absolute path to the file to remove from the project (file is NOT deleted from disk)"}},' +
    '"required":["file"]}';

  SCHEMA_CREATE_FORM =
    '{"type":"object","properties":{' +
    '"unit_name":{"type":"string","description":"Name of the NEW unit to create for the form (e.g. UnitSettings)"},' +
    '"kind":{"type":"string","enum":["form","datamodule","frame"],"description":"What to create (default form)"},' +
    '"directory":{"type":"string","description":"Directory for the new files; defaults to the active project directory, or the package directory with package_name/lpk_path"},' +
    '"package_name":{"type":"string","description":"Add the new unit to this loaded package instead of the active project"},' +
    '"lpk_path":{"type":"string","description":"Absolute path of the .lpk to add the unit to (loaded if needed); alternative to package_name"}},' +
    '"required":["unit_name"]}';

  SCHEMA_CLOSE_PROJECT = '{"type":"object","properties":{}}';

  SCHEMA_LIST_PROJECT_TEMPLATES =
    '{"type":"object","properties":{' +
    '"visible_only":{"type":"boolean","description":"If true (default), return only templates shown in the New Project dialog. Pass false to include hidden/internal templates."}}}';

  SCHEMA_CREATE_PROJECT =
    '{"type":"object","properties":{' +
    '"project_type":{"type":"string","description":"Template name from project_list_templates (case-insensitive). Default: ''Application'' (GUI app with Form1)."},' +
    '"project_dir":{"type":"string","description":"Absolute path for the project directory; created if absent"},' +
    '"project_name":{"type":"string","description":"Project name (becomes the .lpi filename without extension)"}},' +
    '"required":["project_dir","project_name"]}';

  SCHEMA_CLEAN_PROJECT =
    '{"type":"object","properties":{' +
    '"package_name":{"type":"string","description":"Clean this loaded package''s source ' +
    'directory instead of the active project''s"},' +
    '"lpk_path":{"type":"string","description":"Or a package by its .lpk path"},' +
    '"dry_run":{"type":"boolean","description":"List the stray files without deleting them ' +
    '(default true); pass false to actually delete"}}}';

  SCHEMA_LIST_DIRECTORY =
    '{"type":"object","properties":{' +
    '"directory":{"type":"string","description":"The folder to list: absolute, or relative to the project''s folder (default: the project''s folder)"},' +
    '"depth":{"type":"integer","description":"Levels to list, 1..5 (default 1: the folder''s own entries)"},' +
    '"max_entries":{"type":"integer","description":"At most this many entries, 1..5000 (default 500); the result says truncated"},' +
    '"include_hidden":{"type":"boolean","description":"Also list names that start with a dot, .git included (default false)"}}}';

  SCHEMA_OPEN_PROJECT =
    '{"type":"object","properties":{' +
    '"file":{"type":"string","description":"Absolute path of the project''s .lpi, or of a program''s .lpr: without an .lpi next to it one is written (debug info on; LCL required when it uses Forms or Interfaces)"},' +
    '"unit_paths":{"type":"string","description":"Only when an .lpi is written from an .lpr: other unit search paths, '';''-separated, relative to the .lpr"}},' +
    '"required":["file"]}';

{ ── IsDescriptorInteractive helper ──────────────────────────────────────── }

type
  TProjectDescHack = class(TProjectDescriptor)
  public
    function DoInitDescriptorCode: Pointer;
  end;


function TProjectDescHack.DoInitDescriptorCode: Pointer;
type TInitFunc = function: TModalResult of object;
var F: TInitFunc;
begin
  F      := @DoInitDescriptor;    { protected — accessible from subclass }
  Result := TMethod(F).Code;      { FPC reads Self's actual VMT entry }
end;

var GBaseDoInitCode: Pointer = nil;

function IsDescriptorInteractive(Desc: TProjectDescriptor): Boolean;
var Probe: TProjectDescHack;
begin
  if GBaseDoInitCode = nil then
  begin
    Probe := TProjectDescHack.Create;
    try
      GBaseDoInitCode := Probe.DoInitDescriptorCode;
    finally
      Probe.Free;
    end;
  end;
  if GBaseDoInitCode = nil then
    Exit(True);   { couldn't determine base — assume interactive to be safe }
  Result := TProjectDescHack(Desc).DoInitDescriptorCode <> GBaseDoInitCode;
end;

{ ── Resource accessors ──────────────────────────────────────────────────── }

function GetKnowledgeText: string;
begin
  Result := KnowledgeText;
end;

function GetSystemPromptText: string;
begin
  Result := SystemPromptText;
end;

{ A Save As dialog that shows nothing: it answers with a file in
  GMcpSaveDir, under the name the IDE suggests (GMcpSaveProjectName for the
  project file).  Installed as IDESaveDialogClass only while project_create
  saves a new project. }
type
  TMcpSaveDialog = class(TIDESaveDialog)
  protected
    function DoExecute: boolean; override;
  public
    class function NeedOverwritePrompt: boolean; override;
  end;

var
  GMcpSaveDir         : string = '';
  GMcpSaveProjectName : string = '';

function TMcpSaveDialog.DoExecute: boolean;
begin
  if SameText(ExtractFileExt(FileName), '.lpi') then
    FileName := GMcpSaveDir + GMcpSaveProjectName + '.lpi'
  else
    FileName := GMcpSaveDir + ExtractFileName(FileName);
  Result := True;
end;

class function TMcpSaveDialog.NeedOverwritePrompt: boolean;
begin
  Result := False;  { project_create only saves into an empty folder }
end;

{ Why the current project cannot be closed for AAction ('' when it can):
  closing it would otherwise ask the user about unsaved changes in a dialog,
  and the tool call would wait for it. }
function ProjectCloseRefusal(const AAction: string): string;
var
  I : Integer;
begin
  Result := '';
  if LazarusIDE.ToolStatus <> itNone then
    Exit('The IDE is busy (debugging or building). Stop that first (debug_stop), ' +
         'then try ' + AAction + ' again.');
  if Assigned(LazarusIDE.ActiveProject) and LazarusIDE.ActiveProject.Modified then
    Exit('The current project ' + LazarusIDE.ActiveProject.ProjectInfoFile +
         ' has unsaved changes. Ask the user to save or discard them first.');
  for I := 0 to SourceEditorManagerIntf.SourceEditorCount - 1 do
    if SourceEditorManagerIntf.SourceEditors[I].Modified then
      Exit('Unsaved changes in ' + SourceEditorManagerIntf.SourceEditors[I].FileName +
           '. Save them (editor_save) or ask the user before ' + AAction + '.');
end;

{ After File > Close Project the IDE runs its "Project Wizard" modally
  (TMainIDE.DoNoProjectWizard) and keeps it up until it is answered.  A tool
  call runs inside that dialog's message loop, so project_create succeeds and
  the wizard stays on screen, blocking the user.  Closing it any plain way
  (Cancel, Escape) returns tpws_closeIDE, and the IDE would then quit.  So end
  it the way a user would: "open recent" with the project that is now open.
  The IDE re-opens that saved project once the dialog returns.  Does nothing
  when no wizard is up.  Looked up by class name, as for TIDEExceptionDlg. }
procedure DismissProjectWizard(const AProjectFile: string);
var
  I  : Integer;
  F  : TCustomForm;
  Cb : TComponent;
begin
  for I := 0 to Screen.CustomFormCount - 1 do
  begin
    F := Screen.CustomForms[I];
    if not (F.ClassNameIs('TProjectWizardDialog') and (fsModal in F.FormState)) then
      Continue;
    Cb := F.FindComponent('cbRecentProjects');
    if (Cb is TComboBox) and Assigned(TComboBox(Cb).OnSelect) then
    begin
      { csDropDownList: Text only takes a string that is an item }
      with TComboBox(Cb) do
      begin
        ItemIndex := Items.IndexOf(AProjectFile);
        if ItemIndex < 0 then
          ItemIndex := Items.Add(AProjectFile);
        OnSelect(Cb);   { sets the wizard's result, ModalResult := mrOK }
      end;
    end;
    Exit;
  end;
end;

{ project_close: the IDE's own File > Close Project, so the IDE ends up as it
  does for the user: no project, and the Project Wizard up (project_create and
  project_open then dismiss it).  The menu item's handler ends in the
  wizard's modal loop, so it must not run inside the tool call (which would
  never return): a one-shot timer runs it after the call is answered.  Not
  Application.QueueAsyncCall: the server runs Application.Idle before it
  answers, and that drains the async queue, so the click would run, and sit in
  the wizard, inside the call (the call timed out, 2026-11-05). }
type
  TMcpCloseProjectClick = class
  private
    FTimer: TTimer;
    procedure Fire(Sender: TObject);
  public
    Item: TIDEMenuItem;
    procedure Arm;
    destructor Destroy; override;
  end;

var
  GCloseProjectClick : TMcpCloseProjectClick = nil;

procedure TMcpCloseProjectClick.Arm;
begin
  if FTimer = nil then
  begin
    FTimer := TTimer.Create(nil);
    FTimer.Enabled  := False;
    FTimer.Interval := 200;
    FTimer.OnTimer  := @Fire;
  end;
  FTimer.Enabled := True;
end;

{ a menu click: the signature is fixed by the IDE, Sender is not needed }
{$PUSH}{$WARN 5024 OFF}
procedure TMcpCloseProjectClick.Fire(Sender: TObject);
begin
  FTimer.Enabled := False;
  if Assigned(Item) and Assigned(Item.MenuItem) then
    Item.MenuItem.Click;
end;
{$POP}

destructor TMcpCloseProjectClick.Destroy;
begin
  FTimer.Free;
  inherited Destroy;
end;

{ The item named AName anywhere below ASection (the IDE names its menu items,
  e.g. itmProjectClose). }
function FindMenuItemByName(ASection: TIDEMenuSection; const AName: string): TIDEMenuItem;
var
  I : Integer;
  C : TIDEMenuItem;
begin
  Result := nil;
  if ASection = nil then Exit;
  for I := 0 to ASection.Count - 1 do
  begin
    C := ASection.Items[I];
    if SameText(C.Name, AName) then Exit(C);
    if C is TIDEMenuSection then
    begin
      Result := FindMenuItemByName(TIDEMenuSection(C), AName);
      if Assigned(Result) then Exit;
    end;
  end;
end;

{ ── Widgetset ────────────────────────────────────────────────────────────── }

{ A project chooses its widgetset per build mode with an IDE-macro option
  LCLWidgetType:=<ws> in its build-mode matrix, as Project Options >
  Compiler Options > Additions and Overrides > Set "LCLWidgetType" adds it.
  Session options (.lps) are applied after the shared ones (.lpi). }

type
  TMatrixLists = array[0..1] of TBuildMatrixOptions;

function MatrixLists(Proj: TProject): TMatrixLists;
begin
  Result[0] := Proj.BuildModes.SharedMatrixOptions;
  Result[1] := Proj.BuildModes.SessionMatrixOptions;
end;

{ M without its option at AIndex.  Not M.Delete: an option's destructor
  removes it from the list, which owns it and frees it a second time
  (an access violation, Lazarus 4.6).  Assign rebuilds the list, as the
  Project Options dialog does. }
procedure DeleteMatrixOption(M: TBuildMatrixOptions; AIndex: Integer);
var
  Rest : TBuildMatrixOptions;
  I    : Integer;
begin
  Rest := TBuildMatrixOptions.Create;
  try
    for I := 0 to M.Count - 1 do
      if I <> AIndex then
        TBuildMatrixOption.Create(Rest).Assign(M[I]);
    M.Assign(Rest);
  finally
    Rest.Free;
  end;
end;

function IsWidgetsetOption(Opt: TBuildMatrixOption; const ModeId: string): Boolean;
begin
  Result := (Opt.Typ = bmotIDEMacro) and SameText(Opt.MacroName, 'LCLWidgetType') and
            Opt.FitsMode(ModeId);
end;

{ The active build mode's own widgetset, '' for the platform's default. }
function WidgetsetOverride(Proj: TProject): string;
var
  M   : TBuildMatrixOptions;
  I   : Integer;
  Mode: string;
begin
  Result := '';
  Mode := Proj.ActiveBuildMode.Identifier;
  for M in MatrixLists(Proj) do
    for I := 0 to M.Count - 1 do
      if IsWidgetsetOption(M[I], Mode) then
        Result := M[I].Value;
end;

{ The widgetset the next build uses. }
function EffectiveWidgetset: string;
begin
  Result := '$(LCLWidgetType)';
  if not Assigned(IDEMacros) or not IDEMacros.SubstituteMacros(Result) then
    Result := '';
end;

{ Sets the active build mode's widgetset, '' or 'default' to drop it.  Other
  build modes keep theirs.  Returns '' or why not. }
function SetWidgetset(Proj: TProject; AValue: string): string;
var
  P    : TLCLPlatform;
  M    : TBuildMatrixOptions;
  Opt  : TBuildMatrixOption;
  SL   : TStringList;
  I, J : Integer;
  Mode : string;
  Known: string;
  Found: Boolean;
begin
  Result := '';
  AValue := LowerCase(Trim(AValue));
  if AValue = 'default' then AValue := '';
  if AValue <> '' then
  begin
    Known := '';
    Found := False;
    for P := Low(TLCLPlatform) to High(TLCLPlatform) do
    begin
      Found := Found or (LCLPlatformDirNames[P] = AValue);
      Known := Known + IfThen(Known <> '', ', ') + LCLPlatformDirNames[P];
    end;
    if not Found then
      Exit('Unknown widgetset "' + AValue + '"; one of: ' + Known + ', or "default"');
  end;
  Mode := Proj.ActiveBuildMode.Identifier;
  { take this mode out of every option that sets it }
  SL := TStringList.Create;
  try
    for M in MatrixLists(Proj) do
      for I := M.Count - 1 downto 0 do
        if IsWidgetsetOption(M[I], Mode) then
        begin
          SL.Text := M[I].Modes;
          for J := SL.Count - 1 downto 0 do
            if SameText(Trim(SL[J]), Mode) then SL.Delete(J);
          if SL.Count = 0 then
            DeleteMatrixOption(M, I)
          else
            M[I].Modes := TrimRight(SL.Text);
        end;
  finally
    SL.Free;
  end;
  if AValue <> '' then
  begin
    Opt := Proj.BuildModes.SharedMatrixOptions.Add(bmotIDEMacro, '*');
    Opt.MacroName := 'LCLWidgetType';
    Opt.Value     := AValue;
    Opt.Modes     := Mode;
  end;
  Proj.Modified := True;
  IncreaseBuildMacroChangeStamp;
  LazarusIDE.PrepareBuildTarget(True);
end;

{ ── Build modes ──────────────────────────────────────────────────────────── }

{ The build mode named AName: exact first, then ignoring case; nil if none.  AKnown is
  the list of identifiers, for the refusal text. }
function FindBuildMode(Proj: TProject; const AName: string;
  out AKnown: string): TProjectBuildMode;
var
  I : Integer;
begin
  Result := nil;
  AKnown := '';
  for I := 0 to Proj.BuildModes.Count - 1 do
  begin
    AKnown := AKnown + IfThen(AKnown <> '', ', ') + Proj.BuildModes[I].Identifier;
    if Proj.BuildModes[I].Identifier = AName then
      Result := Proj.BuildModes[I];
  end;
  if Result = nil then
    for I := 0 to Proj.BuildModes.Count - 1 do
      if SameText(Proj.BuildModes[I].Identifier, AName) then
        Exit(Proj.BuildModes[I]);
end;

{ build_mode (the active one) and build_modes (all) of project_get/set_settings }
procedure AddBuildModes(AObj: TJSONObject; Proj: TProject);
var
  Arr : TJSONArray;
  I   : Integer;
begin
  Arr := TJSONArray.Create;
  for I := 0 to Proj.BuildModes.Count - 1 do
    Arr.Add(Proj.BuildModes[I].Identifier);
  AObj.Add('build_mode',  Proj.ActiveBuildMode.Identifier);
  AObj.Add('build_modes', Arr);
end;

{ Forward: the switches helper is declared further down. }
procedure AddSwitches(AObj: TJSONObject; AOpts: TLazCompilerOptions); forward;

{ mode_options of project_get_settings: every build mode with its own custom options and
  switches, so two modes can be compared without switching the active one back and forth.
  Read only: project_set_settings still writes the active mode. }
procedure AddModeOptions(AObj: TJSONObject; Proj: TProject);
var
  Arr : TJSONArray;
  M   : TJSONObject;
  I   : Integer;
  Mode: TProjectBuildMode;
begin
  Arr := TJSONArray.Create;
  for I := 0 to Proj.BuildModes.Count - 1 do
  begin
    Mode := Proj.BuildModes[I];
    M := TJSONObject.Create;
    M.Add('name',   Mode.Identifier);
    M.Add('active', Mode = Proj.ActiveBuildMode);
    if Assigned(Mode.LazCompilerOptions) then
    begin
      M.Add('custom_options', Mode.LazCompilerOptions.CustomOptions);
      AddSwitches(M, Mode.LazCompilerOptions);
    end;
    Arr.Add(M);
  end;
  AObj.Add('mode_options', Arr);
end;

{ ── Application icon and manifest ────────────────────────────────────────── }

const
  ICON_MAX_BYTES = 1024 * 1024;

{ The .ico file named by the icon parameter, '' when it is none/default/empty. }
function IconParamFile(Proj: TProject; const AValue: string): string;
var
  V : string;
begin
  V := LowerCase(Trim(AValue));
  if (V = '') or (V = 'none') or (V = 'default') then Exit('');
  Result := CleanAndExpandFilename(
    CreateAbsolutePath(Trim(AValue), ExtractFilePath(Proj.ProjectInfoFile)));
end;

{ '' when the icon parameter can be applied: none, default or a readable .ico of a sane
  size.  Called before anything changes. }
function CheckIconParam(Proj: TProject; const AValue: string): string;
var
  F   : string;
  S   : TFileStream;
  Hdr : array[0..3] of Byte = (0, 0, 0, 0);   { a file under 4 bytes is refused below }
begin
  Result := '';
  F := IconParamFile(Proj, AValue);
  if F = '' then Exit;
  if not FileExists(F) then Exit('icon: file not found: ' + F);
  try
    S := TFileStream.Create(F, fmOpenRead or fmShareDenyNone);
    try
      if S.Size > ICON_MAX_BYTES then Exit('icon: file is larger than 1 MB');
      if S.Size >= 4 then S.ReadBuffer(Hdr, 4);
      { ICONDIR: reserved 0, type 1 = icon }
      if (Hdr[0] <> 0) or (Hdr[1] <> 0) or (Hdr[2] <> 1) or (Hdr[3] <> 0) then
        Exit('icon: not a Windows .ico file (convert a PNG to .ico first): ' + F);
    finally
      S.Free;
    end;
  except
    on E: Exception do Result := 'icon: cannot read ' + F + ': ' + E.Message;
  end;
end;

procedure ApplyIconParam(Proj: TProject; const AValue: string);
var
  Icon : TProjectIcon;
  V, F : string;
  S    : TFileStream;
begin
  Icon := TProjectIcon(Proj.ProjResources[TProjectIcon]);
  V := LowerCase(Trim(AValue));
  F := IconParamFile(Proj, AValue);
  if F <> '' then
  begin
    S := TFileStream.Create(F, fmOpenRead or fmShareDenyNone);
    try
      Icon.SetStream(S);
    finally
      S.Free;
    end;
  end
  else if V = 'default' then
    Icon.LoadDefaultIcon
  else
    Icon.IsEmpty := True;
  Proj.Modified := True;
end;

{ icon_bytes (0 = no icon), icon_file and use_manifest of project_get/set_settings }
procedure AddResources(AObj: TJSONObject; Proj: TProject);
var
  Icon : TProjectIcon;
begin
  Icon := TProjectIcon(Proj.ProjResources[TProjectIcon]);
  AObj.Add('icon_bytes',   Length(Icon.IconData));
  AObj.Add('icon_file',    Icon.IcoFileName);
  AObj.Add('use_manifest', Proj.UseManifest);
end;

{ debug_info of project_get/set_settings: none, or the -g format }
function DebugInfoName(AOpts: TLazCompilerOptions): string;
begin
  if not AOpts.GenerateDebugInfo then Exit('none');
  case AOpts.DebugInfoType of
    dsStabs     : Result := 'stabs';
    dsDwarf2    : Result := 'dwarf2';
    dsDwarf2Set : Result := 'dwarf2set';
    dsDwarf3    : Result := 'dwarf3';
  else            Result := 'auto';
  end;
end;

function ParseDebugInfo(const S: string; out AGen: Boolean;
  out AType: TCompilerDbgSymbolType): Boolean;
begin
  Result := True;
  AGen   := True;
  AType  := dsAuto;
  case LowerCase(Trim(S)) of
    'none'      : AGen := False;
    'auto'      : AType := dsAuto;
    'stabs'     : AType := dsStabs;
    'dwarf2'    : AType := dsDwarf2;
    'dwarf2set' : AType := dsDwarf2Set;
    'dwarf3'    : AType := dsDwarf3;
  else
    Result := False;
  end;
end;

{ The on/off compiler switches of project_get/set_settings, by parameter name.  The
  debug-run ones (heaptrc, trash_variables, line_info, the checks) are what a leak or
  crash hunt needs; the IDE keeps them per build mode in the compiler options. }
const
  SWITCH_NAMES : array[0..9] of string = ('heaptrc', 'trash_variables', 'line_info',
    'io_checks', 'range_checks', 'overflow_checks', 'stack_checks', 'assertions',
    'smart_link', 'verify_method_calls');

function SwitchValue(AOpts: TLazCompilerOptions; AIndex: Integer): Boolean;
begin
  case AIndex of
    0: Result := AOpts.UseHeaptrc;
    1: Result := AOpts.TrashVariables;
    2: Result := AOpts.UseLineInfoUnit;
    3: Result := AOpts.IOChecks;
    4: Result := AOpts.RangeChecks;
    5: Result := AOpts.OverflowChecks;
    6: Result := AOpts.StackChecks;
    7: Result := AOpts.IncludeAssertionCode;
    8: Result := AOpts.SmartLinkUnit;
  else Result := AOpts.VerifyObjMethodCall;
  end;
end;

procedure SetSwitchValue(AOpts: TLazCompilerOptions; AIndex: Integer; AValue: Boolean);
begin
  case AIndex of
    0: AOpts.UseHeaptrc := AValue;
    1: AOpts.TrashVariables := AValue;
    2: AOpts.UseLineInfoUnit := AValue;
    3: AOpts.IOChecks := AValue;
    4: AOpts.RangeChecks := AValue;
    5: AOpts.OverflowChecks := AValue;
    6: AOpts.StackChecks := AValue;
    7: AOpts.IncludeAssertionCode := AValue;
    8: AOpts.SmartLinkUnit := AValue;
  else AOpts.VerifyObjMethodCall := AValue;
  end;
end;

{ '' when every switch given is a boolean and optimization is 0..3, else why not.
  Called before anything changes. }
function CheckSwitches(AParams: TJSONObject): string;
var
  SwitchName : string;
  D          : TJSONData;
begin
  Result := '';
  if AParams = nil then Exit;
  for SwitchName in SWITCH_NAMES do
  begin
    D := AParams.Find(SwitchName);
    if (D <> nil) and (D.JSONType <> jtBoolean) then
      Exit(SwitchName + ' must be true or false');
  end;
  D := AParams.Find('optimization');
  if D <> nil then
    if (D.JSONType <> jtNumber) or (D.AsInteger < 0) or (D.AsInteger > 3) or
       (D.AsFloat <> D.AsInteger) then
      Exit('optimization must be 0 (none), 1, 2 or 3');
end;

procedure ApplySwitches(AParams: TJSONObject; AOpts: TLazCompilerOptions);
var
  I : Integer;
  D : TJSONData;
begin
  if AParams = nil then Exit;
  for I := Low(SWITCH_NAMES) to High(SWITCH_NAMES) do
  begin
    D := AParams.Find(SWITCH_NAMES[I]);
    if D <> nil then SetSwitchValue(AOpts, I, D.AsBoolean);
  end;
  D := AParams.Find('optimization');
  if D <> nil then AOpts.OptimizationLevel := D.AsInteger;
end;

procedure AddSwitches(AObj: TJSONObject; AOpts: TLazCompilerOptions);
var
  I : Integer;
begin
  for I := Low(SWITCH_NAMES) to High(SWITCH_NAMES) do
    AObj.Add(SWITCH_NAMES[I], SwitchValue(AOpts, I));
  AObj.Add('optimization', AOpts.OptimizationLevel);
end;

const
  MacroNames : array[0..3] of string = ('CompPath', 'FPCVer', 'TargetOS', 'TargetCPU');
  MacroKeys  : array[0..3] of string =
    ('compiler', 'fpc_version', 'default_target_os', 'default_target_cpu');

function XmlAttr(const S: string): string;
begin
  Result := StringReplace(StringReplace(StringReplace(StringReplace(S,
    '&', '&amp;', [rfReplaceAll]), '<', '&lt;', [rfReplaceAll]),
    '>', '&gt;', [rfReplaceAll]), '"', '&quot;', [rfReplaceAll]);
end;

{ The .lpi the IDE's "create project for program" would write next to a
  program's .lpr (its own function needs a dialog and lives in the IDE
  executable, out of reach of a package).  Debug info on (DWARF 3), as
  project_create gives; LCL is required when the program uses Forms or
  Interfaces.  AUnitPaths: ';'-separated, relative to the .lpr. }
function WriteProgramProject(const ALpr, AUnitPaths: string): string;
var
  Src    : TStringList;
  Name   : string;
  Text   : string;
  NeedLcl: Boolean;
begin
  Result := ChangeFileExt(ALpr, '.lpi');
  Name   := ExtractFileNameOnly(ALpr);
  Src := TStringList.Create;
  try
    Src.LoadFromFile(ALpr);
    Text := LowerCase(Src.Text);
  finally
    Src.Free;
  end;
  NeedLcl := (Pos('interfaces', Text) > 0) or (Pos(' forms', Text) > 0) or
             (Pos(',forms', Text) > 0) or (Pos(', forms', Text) > 0);
  Text :=
    '<?xml version="1.0" encoding="UTF-8"?>' + LineEnding +
    '<CONFIG>' + LineEnding +
    '  <ProjectOptions>' + LineEnding +
    '    <Version Value="12"/>' + LineEnding +
    '    <General>' + LineEnding +
    '      <Flags>' + LineEnding +
    '        <MainUnitHasCreateFormStatements Value="False"/>' + LineEnding +
    '        <MainUnitHasTitleStatement Value="False"/>' + LineEnding +
    '        <MainUnitHasScaledStatement Value="False"/>' + LineEnding +
    '      </Flags>' + LineEnding +
    '      <SessionStorage Value="InIDEConfig"/>' + LineEnding +
    '      <Title Value="' + Name + '"/>' + LineEnding +
    '      <UseAppBundle Value="False"/>' + LineEnding +
    '    </General>' + LineEnding +
    '    <BuildModes>' + LineEnding +
    '      <Item Name="Default" Default="True"/>' + LineEnding +
    '    </BuildModes>' + LineEnding +
    '    <PublishOptions>' + LineEnding +
    '      <Version Value="2"/>' + LineEnding +
    '    </PublishOptions>' + LineEnding +
    '    <RunParams>' + LineEnding +
    '      <FormatVersion Value="2"/>' + LineEnding +
    '    </RunParams>' + LineEnding;
  if NeedLcl then
    Text := Text +
      '    <RequiredPackages>' + LineEnding +
      '      <Item>' + LineEnding +
      '        <PackageName Value="LCL"/>' + LineEnding +
      '      </Item>' + LineEnding +
      '    </RequiredPackages>' + LineEnding;
  Text := Text +
    '    <Units>' + LineEnding +
    '      <Unit>' + LineEnding +
    '        <Filename Value="' + ExtractFileName(ALpr) + '"/>' + LineEnding +
    '        <IsPartOfProject Value="True"/>' + LineEnding +
    '      </Unit>' + LineEnding +
    '    </Units>' + LineEnding +
    '  </ProjectOptions>' + LineEnding +
    '  <CompilerOptions>' + LineEnding +
    '    <Version Value="11"/>' + LineEnding +
    '    <Target>' + LineEnding +
    '      <Filename Value="' + Name + '"/>' + LineEnding +
    '    </Target>' + LineEnding +
    '    <SearchPaths>' + LineEnding;
  if AUnitPaths <> '' then
    Text := Text +
      '      <OtherUnitFiles Value="' + XmlAttr(AUnitPaths) + '"/>' + LineEnding;
  Text := Text +
    '      <UnitOutputDirectory Value="lib/$(TargetCPU)-$(TargetOS)"/>' + LineEnding +
    '    </SearchPaths>' + LineEnding +
    '    <Linking>' + LineEnding +
    '      <Debugging>' + LineEnding +
    '        <DebugInfoType Value="dsDwarf3"/>' + LineEnding +
    '      </Debugging>' + LineEnding +
    '    </Linking>' + LineEnding +
    '  </CompilerOptions>' + LineEnding +
    '</CONFIG>' + LineEnding;
  Src := TStringList.Create;
  try
    Src.Text := Text;
    Src.SaveToFile(Result);
  finally
    Src.Free;
  end;
end;

{ ── project_clean helper ─────────────────────────────────────────────────── }

{ Expands macros in a (possibly relative, possibly macro-laden) unit output
  directory and resolves it against BaseDir, the way the IDE's own build
  does -- so files genuinely inside it are never offered for deletion. }
function ResolveOutputDir(RawOutputDir, BaseDir: string): string;
begin
  Result := RawOutputDir;
  if Result = '' then Exit;
  if Assigned(IDEMacros) then
    IDEMacros.SubstituteMacros(Result);
  Result := TrimFilename(CreateAbsolutePath(Result, BaseDir));
end;

{ Stray .ppu/.o files left directly in a project's or package's own source
  directory (not its configured unit output directory) trip the IDE's
  "Ambiguous unit found" dialog on the next compile -- hit repeatedly while
  debugging a standalone fpc compile that wrote its output there by mistake
  (2026-10-24). dry_run (default true) only lists them. }
procedure DoProjectClean(var Ctx: TMcpToolCall);
var
  Item : string;
  Pkg        : TLazPackage;
  Err        : string;
  SrcDir     : string;
  OutDir     : string;
  DryRun     : Boolean;
  Found      : TStringList;
  Candidates : TJSONArray;
  Deleted    : TJSONArray;
  Failed     : TJSONArray;
  Obj        : TJSONObject;
  F          : string;
begin
  DryRun := True;
  if Assigned(Ctx.Params) then
    DryRun := Ctx.Params.Get('dry_run', True);

  if Assigned(Ctx.Params) and
     ((Ctx.Params.Find('package_name') <> nil) or (Ctx.Params.Find('lpk_path') <> nil)) then
  begin
    if not TargetPackage(Ctx.Params, Pkg, Err, False) then
    begin
      Ctx.Error := True; Ctx.Result := Err; Exit;
    end;
    SrcDir := ExtractFilePath(Pkg.Filename);
    if Assigned(Pkg.CompilerOptions) then
      OutDir := ResolveOutputDir(Pkg.CompilerOptions.UnitOutputDirectory, SrcDir);
  end
  else
  begin
    if not Assigned(LazarusIDE) or not Assigned(LazarusIDE.ActiveProject) or
       (LazarusIDE.ActiveProject.ProjectInfoFile = '') then
    begin
      Ctx.Error := True;
      Ctx.Result := 'No active (saved) project, and no package_name/lpk_path given';
      Exit;
    end;
    SrcDir := ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile);
    if Assigned(LazarusIDE.ActiveProject.LazCompilerOptions) then
      OutDir := ResolveOutputDir(
        LazarusIDE.ActiveProject.LazCompilerOptions.UnitOutputDirectory, SrcDir);
  end;

  Found := FindAllFiles(SrcDir, '*.ppu;*.o', True);
  try
    Candidates := TJSONArray.Create;
    Deleted    := TJSONArray.Create;
    Failed     := TJSONArray.Create;
    try
      for Item in Found do
      begin
        F := Item;
        { Inside the real output directory: that is where these belong. }
        if (OutDir <> '') and (CompareFilenames(ExtractFilePath(ExcludeTrailingPathDelimiter(F)),
             ExcludeTrailingPathDelimiter(OutDir)) = 0) then Continue;
        if (OutDir <> '') and AnsiStartsText(AppendPathDelim(OutDir), F) then Continue;
        Candidates.Add(F);
        if not DryRun then
        begin
          if DeleteFile(F) then
            Deleted.Add(F)
          else
            Failed.Add(F);
        end;
      end;

      Obj := TJSONObject.Create;
      try
        Obj.Add('directory', SrcDir);
        Obj.Add('output_dir', OutDir);
        Obj.Add('dry_run', DryRun);
        Obj.Add('candidates', Candidates.Clone as TJSONArray);
        if not DryRun then
        begin
          Obj.Add('deleted', Deleted.Clone as TJSONArray);
          Obj.Add('failed', Failed.Clone as TJSONArray);
        end;
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    finally
      Candidates.Free;
      Deleted.Free;
      Failed.Free;
    end;
  finally
    Found.Free;
  end;
end;

{ ── project_list_directory ───────────────────────────────────────────────── }

{ The entries of ABase + ASub, folders first, then files, each sorted by name; ASub is
  '' or ends with '/'.  Stops (AStop) once AEntries holds AMax of them. }
procedure ListDirectoryInto(const ABase, ASub: string; ADepth, AMax: Integer;
  AHidden: Boolean; AEntries: TJSONArray; var AStop: Boolean);
var
  SR      : TSearchRec;
  Names   : TStringList;
  Key     : string;
  Name    : string;
  IsDir   : Boolean;
  Entry   : TJSONObject;
begin
  Names := TStringList.Create;
  try
    Names.CaseSensitive := False;
    Names.Sorted := True;
    Names.Duplicates := dupAccept;
    if FindFirst(ABase + ASub + '*', faAnyFile, SR) = 0 then
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then Continue;
        if (not AHidden) and (SR.Name[1] = '.') then Continue;
        { '0' sorts the folders before the files ('1') }
        if (SR.Attr and faDirectory) <> 0 then Names.Add('0' + SR.Name)
        else Names.Add('1' + SR.Name);
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
    for Key in Names do
    begin
      if AEntries.Count >= AMax then
      begin
        AStop := True;
        Exit;
      end;
      IsDir := Key[1] = '0';
      Name := Copy(Key, 2, MaxInt);
      Entry := TJSONObject.Create;
      Entry.Add('path', ASub + Name);
      if IsDir then
        Entry.Add('type', 'dir')
      else
      begin
        Entry.Add('type', 'file');
        Entry.Add('size', FileSize(ABase + ASub + Name));
      end;
      AEntries.Add(Entry);
      if IsDir and (ADepth > 1) then
      begin
        ListDirectoryInto(ABase, ASub + Name + '/', ADepth - 1, AMax, AHidden, AEntries, AStop);
        if AStop then Exit;
      end;
    end;
  finally
    Names.Free;
  end;
end;

procedure DoListDirectory(var Ctx: TMcpToolCall);
var
  Dir     : string;
  Depth   : Integer = 1;
  MaxN    : Integer = 500;
  Hidden  : Boolean = False;
  Stopped : Boolean = False;
  Entries : TJSONArray;
  Obj     : TJSONObject;
begin
  Dir := '';
  if Assigned(Ctx.Params) then
  begin
    Dir    := Trim(Ctx.Params.Get('directory', ''));
    Depth  := Ctx.Params.Get('depth', 1);
    MaxN   := Ctx.Params.Get('max_entries', 500);
    Hidden := Ctx.Params.Get('include_hidden', False);
  end;
  if Depth < 1 then Depth := 1;
  if Depth > 5 then Depth := 5;
  if MaxN < 1 then MaxN := 1;
  if MaxN > 5000 then MaxN := 5000;
  { relative to the project's folder, which is also the default }
  if (Dir = '') or not FilenameIsAbsolute(Dir) then
  begin
    if not (Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
            (LazarusIDE.ActiveProject.ProjectInfoFile <> '')) then
    begin
      Ctx.Error := True;
      Ctx.Result := 'No saved project: give an absolute directory';
      Exit;
    end;
    Dir := ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile) + Dir;
  end;
  Dir := IncludeTrailingPathDelimiter(ExpandFileName(Dir));
  if not DirectoryExists(Dir) then
  begin
    Ctx.Error := True;
    Ctx.Result := 'Not a directory: ' + Dir;
    Exit;
  end;
  Entries := TJSONArray.Create;
  Obj := TJSONObject.Create;
  try
    ListDirectoryInto(Dir, '', Depth, MaxN, Hidden, Entries, Stopped);
    Obj.Add('directory', Dir);
    Obj.Add('count', Entries.Count);
    Obj.Add('truncated', Stopped);
    Obj.Add('entries', Entries);
    Entries := nil;
    Ctx.Result := Obj.AsJSON;
  finally
    Entries.Free;
    Obj.Free;
  end;
end;

{ ── ide_answer_dialog helper ─────────────────────────────────────────────── }

procedure DoAnswerDialog(var Ctx: TMcpToolCall);
var
  Item : string;
  Wanted, ExpectCaption, DialogCaption, AvailStr, NativeErr : string;
  Modal  : TCustomForm;
  Found  : TCustomButton;
  Avail  : TStringList;
  Obj    : TJSONObject;
begin
  Wanted := '';
  ExpectCaption := '';
  if Assigned(Ctx.Params) then
  begin
    Wanted := Trim(Ctx.Params.Get('button', ''));
    ExpectCaption := Ctx.Params.Get('caption', '');
  end;
  if Wanted = '' then
  begin
    Ctx.Error := True; Ctx.Result := 'button is required'; Exit;
  end;

  { Any currently-modal LCL form, found or bespoke (TDiskDiffsDlg included) --
    the same object Screen.OnActiveFormChanged already sees in
    McpIdeListeners.pas, just read on demand instead of matched by class. }
  Modal := Screen.GetCurrentModalForm;
  if not Assigned(Modal) then
  begin
    { Not an LCL form: on Windows, IDEMessageDialog/MessageDlg often raises a
      native TaskDialog instead (TWin32WidgetSet.PromptUser calling
      TaskDialogIndirect directly -- see McpNativeDialog.pas), which never
      creates a TCustomForm for Screen to find. Try answering that instead
      of just reporting it. }
    if TryAnswerNativeDialog(ExpectCaption, Wanted, DialogCaption, NativeErr) then
    begin
      Obj := TJSONObject.Create;
      try
        Obj.Add('answered', True);
        Obj.Add('dialog', DialogCaption);
        Obj.Add('button', Wanted);
        Obj.Add('native', True);
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
      Exit;
    end;
    Ctx.Error := True;
    Ctx.Result := 'No LCL dialog is currently modal. ' + NativeErr;
    Exit;
  end;

  { a dialog that asks the user for consent (install, clone, push ...) is the user's }
  if McpIsConsentDialog(Modal) then
  begin
    Ctx.Error := True;
    Ctx.Result := 'The open dialog "' + Modal.Caption + '" asks the user for consent: only ' +
      'the user can answer it, an assistant may not. Tell the user it is waiting; it ' +
      'answers "no" by itself after a few minutes. Do not look for another way.';
    Exit;
  end;

  DialogCaption := Modal.Caption;
  if (ExpectCaption <> '') and not SameText(Trim(DialogCaption), Trim(ExpectCaption)) then
  begin
    Ctx.Error := True;
    Ctx.Result := Format('The open dialog is "%s", not "%s" -- re-check with ' +
      'ide_get_open_dialogs before answering.', [DialogCaption, ExpectCaption]);
    Exit;
  end;

  Found := nil;
  Avail := TStringList.Create;
  try
    FindButtonByCaption(Modal, Wanted, Found, Avail);
    if not Assigned(Found) then
    begin
      AvailStr := '';
      for Item in Avail do
      begin
        if AvailStr <> '' then AvailStr := AvailStr + ', ';
        AvailStr := AvailStr + Item;
      end;
      Ctx.Error := True;
      Ctx.Result := Format('No button "%s" on "%s". Available: %s',
        [Wanted, DialogCaption, AvailStr]);
      Exit;
    end;
    { Same path a real click takes: sets the form's ModalResult, then fires
      OnClick, exactly as TCustomButton.Click does for a mouse click. }
    Found.Click;
  finally
    Avail.Free;
  end;

  Obj := TJSONObject.Create;
  try
    Obj.Add('answered', True);
    Obj.Add('dialog', DialogCaption);
    Obj.Add('button', Wanted);
    Ctx.Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
end;

{ ── Dispatch ─────────────────────────────────────────────────────────────── }

function DispatchProjectTool(const Name: string; var Ctx: TMcpToolCall): Boolean;
var
  Obj        : TJSONObject;
  Arr        : TJSONArray;
  DescObj    : TJSONObject;
  Proj       : TLazProject;
  PF         : TLazProjectFile;
  AlreadyIn  : Boolean;
  IDEPkg     : TIDEPackage;
  Logs       : TJSONObject;
  ReportOk   : Boolean;
  ReportPath, ReportErr : string;
  Descriptor : TProjectDescriptor;
  FilePath   : string;
  NewName    : string;
  Kind       : string;
  Desc       : TProjectFileDescriptor;
  ProjType   : string;
  VisibleOnly: Boolean;
  I, J       : Integer;
  OldSaveDialogClass : TIDESaveDialogClass;
  SaveRes    : TModalResult;
  Existing   : TStringList;
  MacroIdx   : Integer;
  Mode       : TProjectBuildMode;
  ModeList   : string;
  LprPath    : string;
  CreatedLpi : Boolean;
  MacroText  : string;
  DbgGen     : Boolean;
  DbgType    : TCompilerDbgSymbolType;
  InPkg      : Boolean;
  TargetPkg  : TLazPackage;
  PkgErr, PkgRes : string;
  NewFlags   : TNewFlags;
  AddParams  : TJSONObject;
begin
  Result := False;

  case Name of
    'project_open':
    begin
      { Opening closes the current project.  The IDE would ask about a running
        debugger or build and about unsaved changes, so those cases are refused
        here instead; ofRevert skips the last question, which then concerns
        session data only (cursor positions, open tabs), and discards it. }
      Result := True;
      FilePath := '';
      if Assigned(Ctx.Params) then
        FilePath := Ctx.Params.Get('file', '');
      if FilePath = '' then
      begin
        Ctx.Error := True; Ctx.Result := 'file required'; Exit;
      end;
      FilePath := CleanAndExpandFilename(FilePath);
      LprPath := '';
      if SameText(ExtractFileExt(FilePath), '.lpr') then
      begin
        { a program without a project: the .lpi is written next to it, as the
          IDE does when it is asked to open one }
        if not FileExists(FilePath) then
        begin
          Ctx.Error := True; Ctx.Result := 'File not found: ' + FilePath; Exit;
        end;
        LprPath  := FilePath;
        FilePath := ChangeFileExt(LprPath, '.lpi');
      end
      else if not SameText(ExtractFileExt(FilePath), '.lpi') then
      begin
        Ctx.Error := True;
        Ctx.Result := 'project_open takes a project .lpi (or a program .lpr, for which it ' +
          'writes the .lpi); parameter file; got: ' + FilePath;
        Exit;
      end;
      if (LprPath = '') and not FileExists(FilePath) then
      begin
        Ctx.Error := True; Ctx.Result := 'File not found: ' + FilePath; Exit;
      end;
      Proj := LazarusIDE.ActiveProject;
      NewName := '';
      if Assigned(Proj) then
      begin
        NewName := Proj.ProjectInfoFile;
        if CompareFilenames(NewName, FilePath) = 0 then
        begin
          DismissProjectWizard(FilePath);  { a wizard left over from before }
          Ctx.Result :='{"project_file":"' + StringToJSONString(FilePath) +
                        '","already_open":true}';
          Exit;
        end;
      end;
      Ctx.Result := ProjectCloseRefusal('opening another project');
      if Ctx.Result <> '' then
      begin
        Ctx.Error := True; Exit;
      end;
      CreatedLpi := False;
      if (LprPath <> '') and not FileExists(FilePath) then
      begin
        WriteProgramProject(LprPath, Ctx.Params.Get('unit_paths', ''));
        CreatedLpi := True;
      end;
      if LazarusIDE.DoOpenProjectFile(FilePath, [ofAddToRecent, ofRevert]) <> mrOK then
      begin
        Ctx.Error := True; Ctx.Result := 'Could not open ' + FilePath; Exit;
      end;
      { the Project Wizard (shown after Close Project) stays up otherwise }
      if Assigned(LazarusIDE.ActiveProject) then
        DismissProjectWizard(LazarusIDE.ActiveProject.ProjectInfoFile);
      Obj := TJSONObject.Create;
      try
        if Assigned(LazarusIDE.ActiveProject) then
          Obj.Add('project_file', LazarusIDE.ActiveProject.ProjectInfoFile)
        else
          Obj.Add('project_file', FilePath);
        Obj.Add('previous_project', NewName);
        if CreatedLpi then Obj.Add('created_project_file', True);
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_close':
    begin
      Result := True;
      Proj := LazarusIDE.ActiveProject;
      if Proj = nil then
      begin
        { unreachable through the server (no project: refused up front), but a
          direct caller should not dereference nil }
        Ctx.Error  := True;
        Ctx.Result := 'No project is open.';
        Exit;
      end;
      { the IDE would ask about a running debugger or build and about unsaved
        changes in a dialog; refuse those cases as project_open does }
      Ctx.Result := ProjectCloseRefusal('closing the project');
      if Ctx.Result <> '' then
      begin
        Ctx.Error := True; Exit;
      end;
      if GCloseProjectClick = nil then
        GCloseProjectClick := TMcpCloseProjectClick.Create;
      GCloseProjectClick.Item := FindMenuItemByName(mnuMain, 'itmProjectClose');
      if GCloseProjectClick.Item = nil then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'The IDE''s Close Project menu item was not found.';
        Exit;
      end;
      GCloseProjectClick.Arm;
      Obj := TJSONObject.Create;
      try
        Obj.Add('closing', True);
        Obj.Add('previous_project', Proj.ProjectInfoFile);
        Obj.Add('note', 'The IDE shows its Project Wizard now, as for File > Close ' +
                        'Project; project_create or project_open dismisses it.');
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'ide_ping':
    begin
      Result := True;
      Obj := TJSONObject.Create;
      try
        Obj.Add('status', 'ok');
        IDEPkg := PackageEditingInterface.FindPackageWithName('LazMcpAssistant');
        if Assigned(IDEPkg) then
          Obj.Add('version', IDEPkg.Version.AsString);
        { who the server thinks is calling: the session id the client sent
          back, or 'anonymous' (ADR-012) }
        if Ctx.ClientId <> '' then
          Obj.Add('client', Ctx.ClientId);
        { and which token it came with (ADR-021) }
        if McpSessionTokenName(Ctx.ClientId) <> '' then
          Obj.Add('token', McpSessionTokenName(Ctx.ClientId));
        { where to read when the IDE stops answering (ADR-022): known before it does }
        Logs := TJSONObject.Create;
        Logs.Add('sessions', McpSessionLogPath);
        Logs.Add('exceptions', ExtractFilePath(McpSessionLogPath) + 'mcp-exceptions.log');
        Logs.Add('tools', McpToolLogPath);
        Logs.Add('tools_enabled', McpToolLogEnabled);
        Obj.Add('logs', Logs);
        { limited mode (ADR-034): the client learns the limit here, not from its first refusal }
        if McpLimitedOn then
        begin
          Obj.Add('limited_mode', True);
          Obj.Add('allowed_folders', McpLimitFoldersText);
        end;
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'ide_report':
    begin
      Result := True;
      if not Assigned(McpReportWriter) then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'The report writer is not ready.';
      end
      else
      begin
        ReportOk := McpReportWriter(ReportPath, ReportErr);
        if not ReportOk then
        begin
          Ctx.Error  := True;
          Ctx.Result := 'Could not write the report: ' + ReportErr;
        end
        else
        begin
          Obj := TJSONObject.Create;
          try
            Obj.Add('path', ReportPath);
            Obj.Add('note', 'Markdown; read it before posting it anywhere: paths and error ' +
                            'texts can hold names (your home folder is shown as ~).');
            Ctx.Result := Obj.AsJSON;
          finally
            Obj.Free;
          end;
        end;
      end;
    end;

    'ide_get_open_dialogs':
    begin
      Result := True;
      Arr := McpOpenDialogs(True);
      Obj := TJSONObject.Create;
      try
        Obj.Add('count', Arr.Count);
        if Arr.Count > 0 then
          Obj.Add('summary', McpDescribeDialogs(Arr));
        Obj.Add('dialogs', Arr);  { ownership moves to Obj }
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_get_directory':
    begin
      Result := True;
      Obj := TJSONObject.Create;
      try
        if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) and
           (LazarusIDE.ActiveProject.ProjectInfoFile <> '') then
        begin
          Obj.Add('project_open', True);
          Obj.Add('directory', ExtractFilePath(LazarusIDE.ActiveProject.ProjectInfoFile));
        end
        else if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) then
        begin
          Obj.Add('project_open', True);
          Obj.Add('error', 'The open project is not saved yet, so it has no directory; ' +
            'save it in the IDE first (File > Save All)');
        end
        else
        begin
          Obj.Add('project_open', False);
          Obj.Add('error', 'No active project; project_open a .lpi first');
        end;
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_get_settings':
    begin
      Result := True;
      Obj := TJSONObject.Create;
      try
        if Assigned(LazarusIDE) and Assigned(LazarusIDE.ActiveProject) then
        begin
          Proj := LazarusIDE.ActiveProject;
          Obj.Add('project_file',  Proj.ProjectInfoFile);
          Obj.Add('target_os_cpu', LazarusIDE.GetFPCFrontEndOptions);
          if Assigned(Proj.LazCompilerOptions) then
          begin
            Obj.Add('custom_options', Proj.LazCompilerOptions.CustomOptions);
            Obj.Add('unit_search_path', Proj.LazCompilerOptions.OtherUnitFiles);
            Obj.Add('output_dir',     Proj.LazCompilerOptions.UnitOutputDirectory);
            Obj.Add('target_os',      Proj.LazCompilerOptions.TargetOS);
          end;
          Obj.Add('widgetset',          EffectiveWidgetset);
          Obj.Add('widgetset_override', WidgetsetOverride(TProject(Proj)));
          if Assigned(Proj.LazCompilerOptions) then
          begin
            Obj.Add('debug_info', DebugInfoName(Proj.LazCompilerOptions));
            AddSwitches(Obj, Proj.LazCompilerOptions);
          end;
          AddBuildModes(Obj, TProject(Proj));
          AddModeOptions(Obj, TProject(Proj));
          AddResources(Obj, TProject(Proj));
        end
        else
          Obj.Add('error', 'No active project');
        { the compiler the IDE builds with, whether or not a project is saved }
        for MacroIdx := 0 to 3 do
        begin
          MacroText := '$(' + MacroNames[MacroIdx] + ')';
          if IDEMacros.SubstituteMacros(MacroText) then
            Obj.Add(MacroKeys[MacroIdx], MacroText);
        end;
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_set_settings':
    begin
      Result := True;
      Proj := LazarusIDE.ActiveProject;
      if not Assigned(Proj) or not Assigned(Proj.LazCompilerOptions) then
      begin
        Ctx.Error := True; Ctx.Result := 'No active project'; Exit;
      end;
      if Assigned(Ctx.Params) and (Ctx.Params.Find('debug_info') <> nil) and
         not ParseDebugInfo(Ctx.Params.Get('debug_info', ''), DbgGen, DbgType) then
      begin
        Ctx.Error := True;
        Ctx.Result := 'debug_info must be none, dwarf3, dwarf2, dwarf2set, stabs or auto';
        Exit;
      end;
      Ctx.Result := CheckSwitches(Ctx.Params);
      if Ctx.Result <> '' then
      begin
        Ctx.Error := True; Exit;
      end;
      if Assigned(Ctx.Params) and (Ctx.Params.Find('use_manifest') <> nil) and
         (Ctx.Params.Find('use_manifest').JSONType <> jtBoolean) then
      begin
        Ctx.Error := True; Ctx.Result := 'use_manifest must be true or false'; Exit;
      end;
      if Assigned(Ctx.Params) and (Ctx.Params.Find('icon') <> nil) then
      begin
        Ctx.Result := CheckIconParam(TProject(Proj), Ctx.Params.Get('icon', ''));
        if Ctx.Result <> '' then
        begin
          Ctx.Error := True; Exit;
        end;
      end;
      { the build mode first: every other setting here applies to the active mode }
      if Assigned(Ctx.Params) and (Ctx.Params.Find('build_mode') <> nil) then
      begin
        Mode := FindBuildMode(TProject(Proj), Ctx.Params.Get('build_mode', ''), ModeList);
        if Mode = nil then
        begin
          Ctx.Error := True;
          Ctx.Result := 'Unknown build mode "' + Ctx.Params.Get('build_mode', '') +
                        '"; one of: ' + ModeList;
          Exit;
        end;
        if Mode <> TProject(Proj).ActiveBuildMode then
        begin
          TProject(Proj).ActiveBuildMode := Mode;
          Proj.Modified := True;
          LazarusIDE.PrepareBuildTarget(True);
        end;
      end;
      { first, so that an unknown widgetset changes nothing }
      if Assigned(Ctx.Params) and (Ctx.Params.Find('widgetset') <> nil) then
      begin
        Ctx.Result := SetWidgetset(TProject(Proj), Ctx.Params.Get('widgetset', ''));
        if Ctx.Result <> '' then
        begin
          Ctx.Error := True; Exit;
        end;
      end;
      if Assigned(Ctx.Params) then
      begin
        if Ctx.Params.Find('target_os')      <> nil then
          Proj.LazCompilerOptions.TargetOS            := Ctx.Params.Get('target_os',      '');
        if Ctx.Params.Find('target_cpu')     <> nil then
          Proj.LazCompilerOptions.TargetCPU           := Ctx.Params.Get('target_cpu',     '');
        if Ctx.Params.Find('output_dir')     <> nil then
          Proj.LazCompilerOptions.UnitOutputDirectory := Ctx.Params.Get('output_dir',     '');
        if Ctx.Params.Find('custom_options') <> nil then
          Proj.LazCompilerOptions.CustomOptions       := Ctx.Params.Get('custom_options', '');
        if Ctx.Params.Find('unit_search_path') <> nil then
          Proj.LazCompilerOptions.OtherUnitFiles      := Ctx.Params.Get('unit_search_path', '');
        if Ctx.Params.Find('debug_info') <> nil then
        begin
          Proj.LazCompilerOptions.GenerateDebugInfo := DbgGen;
          if DbgGen then Proj.LazCompilerOptions.DebugInfoType := DbgType;
        end;
        ApplySwitches(Ctx.Params, Proj.LazCompilerOptions);
        if Ctx.Params.Find('use_manifest') <> nil then
          TProject(Proj).UseManifest := Ctx.Params.Get('use_manifest', False);
        if Ctx.Params.Find('icon') <> nil then
          ApplyIconParam(TProject(Proj), Ctx.Params.Get('icon', ''));
      end;
      LazarusIDE.DoSaveProject([]);
      Obj := TJSONObject.Create;
      try
        Obj.Add('project_file',   Proj.ProjectInfoFile);
        Obj.Add('target_os',      Proj.LazCompilerOptions.TargetOS);
        Obj.Add('target_cpu',     Proj.LazCompilerOptions.TargetCPU);
        Obj.Add('output_dir',     Proj.LazCompilerOptions.UnitOutputDirectory);
        Obj.Add('custom_options', Proj.LazCompilerOptions.CustomOptions);
        Obj.Add('unit_search_path', Proj.LazCompilerOptions.OtherUnitFiles);
        Obj.Add('widgetset',          EffectiveWidgetset);
        Obj.Add('widgetset_override', WidgetsetOverride(TProject(Proj)));
        Obj.Add('debug_info', DebugInfoName(Proj.LazCompilerOptions));
        AddSwitches(Obj, Proj.LazCompilerOptions);
        AddBuildModes(Obj, TProject(Proj));
        AddResources(Obj, TProject(Proj));
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_add_file':
    begin
      Result := True;
      if not Assigned(Ctx.Params) or (Ctx.Params.Get('file', '') = '') then
      begin
        Ctx.Error := True; Ctx.Result := 'file required'; Exit;
      end;
      FilePath := CleanAndExpandFilename(Ctx.Params.Get('file', ''));
      if not FileExists(FilePath) then
      begin
        Ctx.Error := True; Ctx.Result := 'File not found: ' + FilePath; Exit;
      end;
      Proj := LazarusIDE.ActiveProject;
      if not Assigned(Proj) then
      begin
        Ctx.Error := True; Ctx.Result := 'No active project'; Exit;
      end;
      { The project also lists files only open in an editor.  TProject.AddFile
        only warns about a file listed already and adds it a second time, so a
        listed one is marked as part of the project instead, as the IDE's
        "Add editor file to project" does. }
      PF := nil;
      for I := 0 to Proj.FileCount - 1 do
        if SameFileName(Proj.Files[I].Filename, FilePath) then
        begin
          PF := Proj.Files[I]; Break;
        end;
      AlreadyIn := Assigned(PF) and PF.IsPartOfProject;
      if not AlreadyIn then
      begin
        if Assigned(PF) then
          PF.IsPartOfProject := True
        else
        begin
          PF := Proj.CreateProjectFile(FilePath);
          Proj.AddFile(PF, False);
          PF.IsPartOfProject := True;   { else it is listed but not part of the project }
        end;
        LazarusIDE.DoSaveProject([]);
      end;
      Obj := TJSONObject.Create;
      try
        Obj.Add('file',    FilePath);
        Obj.Add('project', Proj.ProjectInfoFile);
        if AlreadyIn then Obj.Add('already_in_project', True);
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_remove_file':
    begin
      Result := True;
      if not Assigned(Ctx.Params) or (Ctx.Params.Get('file', '') = '') then
      begin
        Ctx.Error := True; Ctx.Result := 'file required'; Exit;
      end;
      FilePath := CleanAndExpandFilename(Ctx.Params.Get('file', ''));
      Proj := LazarusIDE.ActiveProject;
      if not Assigned(Proj) then
      begin
        Ctx.Error := True; Ctx.Result := 'No active project'; Exit;
      end;
      J := -1;
      for I := 0 to Proj.FileCount - 1 do
        if SameFileName(Proj.Files[I].Filename, FilePath) then
        begin
          J := I;
          Break;
        end;
      { the list also has files only open in an editor }
      if (J < 0) or not Proj.Files[J].IsPartOfProject then
      begin
        Ctx.Error := True; Ctx.Result := 'File not in project: ' + FilePath; Exit;
      end;
      { RemoveUnit frees the file's unit info, which an open editor still uses }
      if Assigned(SourceEditorManagerIntf.SourceEditorIntfWithFilename(FilePath)) then
      begin
        Ctx.Error  := True;
        Ctx.Result := FilePath + ' is open in the editor: save or revert it, close it ' +
                      'with editor_close, then remove it.';
        Exit;
      end;
      Proj.RemoveUnit(J);
      LazarusIDE.DoSaveProject([]);
      Obj := TJSONObject.Create;
      try
        Obj.Add('removed', True);
        Obj.Add('file',    FilePath);
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'form_create':
    begin
      Result := True;
      if not Assigned(Ctx.Params) or (Ctx.Params.Get('unit_name', '') = '') then
      begin
        Ctx.Error := True; Ctx.Result := 'unit_name required'; Exit;
      end;
      NewName  := Ctx.Params.Get('unit_name', '');
      FilePath := Ctx.Params.Get('directory', '');
      InPkg := (Trim(Ctx.Params.Get('package_name', '')) <> '') or
               (Trim(Ctx.Params.Get('lpk_path', '')) <> '');
      if InPkg then
      begin
        if not TargetPackage(Ctx.Params, TargetPkg, PkgErr) then
        begin
          Ctx.Error := True; Ctx.Result := PkgErr; Exit;
        end;
        if FilePath = '' then FilePath := TargetPkg.Directory;
      end;
      if FilePath = '' then
      begin
        Proj := LazarusIDE.ActiveProject;
        if Assigned(Proj) then
          FilePath := ExtractFilePath(Proj.ProjectInfoFile)
        else
        begin
          Ctx.Error  := True;
          Ctx.Result := 'directory required when no project is open';
          Exit;
        end;
      end;
      FilePath := IncludeTrailingPathDelimiter(FilePath) + NewName + '.pas';
      if not McpCheckWritable(FilePath, PkgErr) then
      begin
        Ctx.Error := True; Ctx.Result := PkgErr; Exit;
      end;
      Kind := LowerCase(Ctx.Params.Get('kind', 'form'));
      case Kind of
        'form':       Desc := FileDescriptorForm;
        'datamodule': Desc := FileDescriptorDatamodule;
        'frame':      Desc := ProjectFileDescriptors.FindByName(FileDescNameFrame);
      else
        Desc := nil;
      end;
      if Desc = nil then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'kind must be form, datamodule or frame';
        Exit;
      end;
      { nfCreateDefaultSrc: without it NewFile leaves the unit empty and the
        designer root nameless (class "T") }
      if InPkg then NewFlags := [nfCreateDefaultSrc, nfOpenInEditor, nfSave]
      else NewFlags := [nfCreateDefaultSrc, nfIsPartOfProject, nfOpenInEditor, nfSave];
      if LazarusIDE.DoNewEditorFile(Desc, FilePath, '', NewFlags) <> mrOK then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'Could not create ' + FilePath;
        Exit;
      end;
      Obj := TJSONObject.Create;
      try
        Obj.Add('kind',      Kind);
        Obj.Add('unit_file', FilePath);
        Obj.Add('form_file', ChangeFileExt(FilePath, '.lfm'));
        if InPkg then
        begin
          { the unit is not part of the active project; register it in the package }
          AddParams := TJSONObject.Create;
          try
            AddParams.Add('file', FilePath);
            if Ctx.Params.Get('lpk_path', '') <> '' then
              AddParams.Add('lpk_path', Ctx.Params.Get('lpk_path', ''))
            else
              AddParams.Add('package_name', Ctx.Params.Get('package_name', ''));
            PkgRes := PackageAddFile(AddParams, PkgErr);
          finally
            AddParams.Free;
          end;
          if PkgErr <> '' then
            Obj.Add('package_error', PkgErr)
          else
            Obj.Add('package', GetJSON(PkgRes));
        end;
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_list_templates':
    begin
      Result := True;
      VisibleOnly := True;
      if Assigned(Ctx.Params) then
        VisibleOnly := Ctx.Params.Get('visible_only', True);
      Arr := TJSONArray.Create;
      try
        for I := 0 to ProjectDescriptors.Count - 1 do
        begin
          Descriptor := ProjectDescriptors.Items[I];
          if VisibleOnly and not Descriptor.VisibleInNewDialog then
            Continue;
          DescObj := TJSONObject.Create;
          DescObj.Add('name',           Descriptor.Name);
          DescObj.Add('localized_name', Descriptor.GetLocalizedName);
          DescObj.Add('description',    Descriptor.GetLocalizedDescription);
          DescObj.Add('interactive',    IsDescriptorInteractive(Descriptor));
          Arr.Add(DescObj);
        end;
        Ctx.Result := Arr.AsJSON;
      finally
        Arr.Free;
      end;
    end;

    'project_create':
    begin
      Result := True;
      if not Assigned(Ctx.Params) or (Ctx.Params.Get('project_dir', '') = '') then
      begin
        Ctx.Error := True; Ctx.Result := 'project_dir required'; Exit;
      end;
      if Ctx.Params.Get('project_name', '') = '' then
      begin
        Ctx.Error := True; Ctx.Result := 'project_name required'; Exit;
      end;
      FilePath := Ctx.Params.Get('project_dir',  '');
      NewName  := Ctx.Params.Get('project_name', '');
      ProjType := Ctx.Params.Get('project_type', 'Application');
      Descriptor := ProjectDescriptors.FindByName(ProjType);
      if not Assigned(Descriptor) then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'Unknown project_type "' + ProjType +
          '". Call project_list_templates to see valid names.';
        Exit;
      end;
      if IsDescriptorInteractive(Descriptor) then
      begin
        Ctx.Error  := True;
        Ctx.Result := 'Template "' + Descriptor.Name + '" requires user input ' +
          'before the project is created (its DoInitDescriptor shows a dialog). ' +
          'Use a template where interactive=false in project_list_templates.';
        Exit;
      end;
      if not IsValidIdent(NewName) then
      begin
        Ctx.Error := True;
        Ctx.Result := 'project_name must be a Pascal identifier: ' + NewName; Exit;
      end;
      { new files only: the IDE would ask before overwriting }
      FilePath := IncludeTrailingPathDelimiter(CleanAndExpandDirectory(FilePath));
      if DirectoryExists(FilePath) then
      begin
        Existing := FindAllFiles(FilePath, AllFilesMask, False);
        try
          if Existing.Count > 0 then
          begin
            Ctx.Error := True;
            Ctx.Result := 'project_dir is not empty: ' + FilePath; Exit;
          end;
        finally
          Existing.Free;
        end;
      end;
      { DoNewProject closes the current project first, asking about unsaved
        changes in a dialog that would block this call }
      Ctx.Result := ProjectCloseRefusal('creating a project');
      if Ctx.Result <> '' then
      begin
        Ctx.Error := True; Exit;
      end;
      ForceDirectories(FilePath);
      if LazarusIDE.DoNewProject(Descriptor) <> mrOK then
      begin
        Ctx.Error := True; Ctx.Result := 'DoNewProject failed or was cancelled'; Exit;
      end;
      Proj := LazarusIDE.ActiveProject;
      { A new project is unsaved (virtual).  If closing the old one was answered
        otherwise, it can still be active here, and saving it would save the
        user's project under the new name. }
      if (Proj = nil) or not Proj.IsVirtual then
      begin
        Ctx.Error := True;
        Ctx.Result := 'No new project was created; the current project is unchanged.';
        Exit;
      end;
      Proj.Title := NewName;
      { A new project's files are unsaved: saving asks for each name in a Save
        As dialog.  Answered here, through the IDE's dialog class, with
        project_dir and the names the IDE suggests (project_name for the .lpi). }
      GMcpSaveDir         := FilePath;
      GMcpSaveProjectName := NewName;
      OldSaveDialogClass  := IDESaveDialogClass;
      IDESaveDialogClass  := TMcpSaveDialog;
      try
        SaveRes := LazarusIDE.DoSaveProject([]);
      finally
        IDESaveDialogClass := OldSaveDialogClass;
      end;
      Proj := LazarusIDE.ActiveProject;
      if (SaveRes <> mrOK) or (Proj = nil) or Proj.IsVirtual then
      begin
        Ctx.Error := True;
        Ctx.Result := 'The project was created but not saved; it is open in the IDE as an ' +
                      'unsaved project.';
        Exit;
      end;
      DismissProjectWizard(Proj.ProjectInfoFile);
      Obj := TJSONObject.Create;
      try
        Obj.Add('project_file', Proj.ProjectInfoFile);
        Obj.Add('project_type', Descriptor.Name);
        Ctx.Result := Obj.AsJSON;
      finally
        Obj.Free;
      end;
    end;

    'project_clean':
    begin
      Result := True;
      DoProjectClean(Ctx);
    end;

    'project_list_directory':
    begin
      Result := True;
      DoListDirectory(Ctx);
    end;

    'ide_answer_dialog':
    begin
      Result := True;
      DoAnswerDialog(Ctx);
    end;
  end;
end;

{ ── Schema registration ──────────────────────────────────────────────────── }

procedure RegisterProjectSchemas(Tools: TJSONArray);
begin
  Tools.Add(MakeTool('ide_ping',
    'Returns {"status":"ok","version":"x.y","client":"<id>","logs":{...}} immediately: client ' +
    'is the identity the server sees for this caller (its session id, or ' +
    '"anonymous"); logs gives the paths of mcp-sessions.log, mcp-exceptions.log and ' +
    'mcp-tools.log (and whether the last is on), to read as files when the IDE stops ' +
    'answering. After ide_rebuild, wait with the returned poll_command; ' +
    'this then confirms the server is back.',
    SCHEMA_PING, MCP_ANN_RO));
  Tools.Add(MakeTool('ide_report',
    'Writes a bug-report bundle to a new Markdown file in the Lazarus config folder and ' +
    'returns {"path":...}: versions, plugin settings (token names only), the project''s ' +
    'settings and packages, and the last 200 lines of mcp-tools.log, mcp-sessions.log and ' +
    'mcp-exceptions.log. Works with the tool-call log off and with no project open. ' +
    'Nothing is sent anywhere; tell the user to read the file before posting it.',
    SCHEMA_REPORT, MCP_ANN_RO));
  Tools.Add(MakeTool('ide_get_open_dialogs',
    'List modal dialogs currently blocking the IDE''s main thread: caption, text and ' +
    'buttons for each (a short "summary" line too, when any are open). Message boxes, ' +
    'the IDE''s own modal forms ("Some files have changed on disk", this plugin''s consent ' +
    'dialogs; source "modal form") and, on Windows, native dialogs are listed. While one is ' +
    'open, no other tool call can make progress on the main thread -- ask the user to ' +
    'close or answer it; nothing here answers a dialog for you.',
    SCHEMA_GET_OPEN_DIALOGS, MCP_ANN_RO));
  Tools.Add(MakeTool('project_get_directory',
    'Return the root directory of the active project (directory containing the .lpi file).',
    SCHEMA_GET_PROJECT_DIRECTORY, MCP_ANN_RO));
  Tools.Add(MakeTool('project_get_settings',
    'Return active project compiler options: target OS/CPU, output directory, ' +
    'custom options, the widgetset the next build uses (widgetset_override: the ' +
    'active build mode''s own choice, "" = the default), and project file path. ' +
    'The other settings describe the active build mode; mode_options lists every mode ' +
    'with its own custom_options and switches (read only).',
    SCHEMA_GET_PROJECT_SETTINGS, MCP_ANN_RO));
  Tools.Add(MakeTool('project_set_settings',
    'Write compiler options to the active project. All parameters are optional; ' +
    'only supplied keys are changed. Returns the new settings in the same shape ' +
    'as project_get_settings. custom_options REPLACES the existing string.',
    SCHEMA_SET_PROJECT_SETTINGS, MCP_ANN_WRITE_IDEM));
  Tools.Add(MakeTool('project_add_file',
    'Add an existing source file to the active project (.lpi). ' +
    'Saves the project afterwards.',
    SCHEMA_ADD_FILE_TO_PROJECT, MCP_ANN_WRITE_IDEM));
  Tools.Add(MakeTool('project_remove_file',
    'Remove a source file from the active project without deleting it from disk. ' +
    'Saves the project afterwards.',
    SCHEMA_REMOVE_FILE_FROM_PROJECT, MCP_ANN_DEST_IDEM));
  Tools.Add(MakeTool('project_clean',
    'Find (and, unless dry_run, delete) stray .ppu/.o files left directly in a ' +
    'project''s or package''s own source directory outside its configured unit ' +
    'output directory -- the files that trip the IDE''s "Ambiguous unit found" dialog ' +
    'on the next compile, typically left by a standalone fpc compile run with its ' +
    'output pointed at the wrong directory. Defaults to the active project; pass ' +
    'package_name or lpk_path to target a package instead. dry_run defaults to true.',
    SCHEMA_CLEAN_PROJECT, MCP_ANN_DEST_IDEM));
  Tools.Add(MakeTool('project_list_directory',
    'List the files and folders of a directory on disk, not only the project''s own files ' +
    '(project_list_files): docs, tests, tools and the like. Folders first, then files, ' +
    'each sorted by name; paths are relative to the listed directory, with forward slashes; ' +
    'files carry their size. depth goes down at most 5 levels; a result stops at ' +
    'max_entries and says truncated.',
    SCHEMA_LIST_DIRECTORY, MCP_ANN_RO));
  Tools.Add(MakeTool('ide_answer_dialog',
    'Click a button on the dialog currently blocking the IDE''s main thread ' +
    '(see ide_get_open_dialogs for what''s open and its button captions). An LCL dialog is ' +
    'answered through its form; on Windows a native dialog (a TaskDialog, no form) is answered ' +
    'by clicking its button, and several of them need caption to pick one. A dialog that asks ' +
    'the user for consent (install, clone ...) is never answered. Pass caption too to guard ' +
    'against answering a different dialog than the one you saw. The list can show an answered ' +
    'dialog for a few seconds more, until the call that opened it returns.',
    SCHEMA_ANSWER_DIALOG, MCP_ANN_DEST));
  Tools.Add(MakeTool('form_create',
    'Create a new form, data module or frame: a .pas unit and paired .lfm file, ' +
    'both added to the active project and opened in the editor. With package_name ' +
    'or lpk_path the unit goes into that package instead (created in the package ' +
    'directory, added and the .lpk saved). The IDE names ' +
    'it (Form2, DataModule1, Frame1); rename it with form_set_properties Name.',
    SCHEMA_CREATE_FORM, MCP_ANN_WRITE));
  Tools.Add(MakeTool('project_open',
    'Open a project (.lpi), closing the current one. Given a program''s .lpr ' +
    'with no .lpi, writes one next to it first (the IDE otherwise has only an unsaved ' +
    'default project open), so build, run and debug work on it. Refused while ' +
    'debugging or building, or with unsaved changes. Clears the Messages window. ' +
    'Not limited to any folder, and the project''s folder then becomes one the write tools may change.',
    SCHEMA_OPEN_PROJECT, MCP_ANN_WRITE_IDEM));
  Tools.Add(MakeTool('project_close',
    'Close the current project, like File > Close Project: the IDE is left with no ' +
    'project and shows its Project Wizard, which project_create or project_open ' +
    'dismisses. Refused while debugging or building, or with unsaved changes. Returns ' +
    'at once; the close happens right after.',
    SCHEMA_CLOSE_PROJECT, MCP_ANN_WRITE_IDEM));
  Tools.Add(MakeTool('project_list_templates',
    'List all registered Lazarus project templates (descriptors). Returns an array ' +
    'of {name, localized_name, description}. Pass the name to project_create as ' +
    'project_type.',
    SCHEMA_LIST_PROJECT_TEMPLATES, MCP_ANN_RO));
  Tools.Add(MakeTool('project_create',
    'Create a new Lazarus project from a template. Call project_list_templates to ' +
    'discover available templates. Returns ' +
    '{"project_file":"<path>","project_type":"<name>"}. Not limited to any folder (a new ' +
    'project has none to be inside), and its folder then becomes one the write tools may change.',
    SCHEMA_CREATE_PROJECT, MCP_ANN_WRITE));
end;

initialization
  RegisterMcpGroup(@DispatchProjectTool);
  RegisterMcpSchemas(@RegisterProjectSchemas);
  RegisterMcpResource(
    'lazarus-ide://reference',
    'Lazarus IDE Reference',
    'Lazarus/FPC component library reference: available packages, install ' +
    'instructions, and key API gotchas. Read this before answering questions ' +
    'about LCL controls, package installation, or component libraries.',
    'text/plain',
    @GetKnowledgeText);
  RegisterMcpResource(
    'lazarus-ide://system-prompt',
    'MCP Assistant System Prompt',
    'Behavioral instructions sent to every client as the server''s instructions. ' +
    'Describes available tools, recommended workflows, and common gotchas.',
    'text/plain',
    @GetSystemPromptText);

finalization
  FreeAndNil(GCloseProjectClick);

end.

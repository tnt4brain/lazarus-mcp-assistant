{ This file was automatically created by Lazarus. Do not edit!
  This source is only used to compile and install the package.
 }

unit LazMcpAssistant;

{$warn 5023 off : no warning about unused units}
interface

uses
  McpIdeListeners, McpIdeState, McpLayoutPanel, McpIdeServer, McpToolContext, 
  McpToolHelpers, McpToolsPackages, McpToolsEditor, McpToolsBuild, 
  McpToolsCodeTools, McpToolsForms, McpToolsProject, McpToolsGit, 
  McpToolsDebugger, McpDebugGuard, McpDebugLease, McpConsent, McpLauncher, 
  McpOptions, McpSettingsFile, McpRefKeeper, McpExceptionLog, McpLineDiff, 
  McpToolsFormat, McpToolsWindows, McpToolsPkgManage, McpDialogWatch, 
  McpSessionLog, McpRunProgram, McpTokens, McpTokensOptions, McpToolLog, 
  McpMessages, McpReport, McpLoggingOptions, McpMarkdown, McpImageInfo, 
  McpMarkdownView, McpToolsMarkdown, McpReviewView, McpDiff, McpReviewFlow, 
  McpReviewPaths, McpReviewGutter, McpToolsCodeNav, McpStatements, 
  McpStatementEdit, McpHeapReport, McpTestHooks, McpNativeDialog, McpGitRun, 
  McpToolsGitRemote, McpToolsGitHistory, McpConflictFiles, McpGitConflicts, 
  McpMarkdownHighlight, McpLimitedMode, McpToolScope, McpFoldersOptions, 
  McpToolsStatus, McpGitServe, McpToolsGitServe, McpProcess, 
  McpToolsIdeWindows, McpPrompts, McpProgress, McpChmHelp, McpToolsHelp, 
  LazarusPackageIntf;

implementation

procedure Register;
begin
  RegisterUnit('McpLayoutPanel', @McpLayoutPanel.Register);
end;

initialization
  RegisterPackage('LazMcpAssistant', @Register);
end.

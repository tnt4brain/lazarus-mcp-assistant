{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpToolsHelp;

{ help_list, help_find and help_read (ADR-037): the CHM help files of Lazarus and FPC.

  Read-only.  The client never gives a path: it names a book that help_list returned, and the
  folders are the docs/chm folder of Lazarus and the ones the user listed in the options. }

{$mode objfpc}{$H+}

interface

implementation

uses
  Classes, SysUtils, fpjson, MacroIntf, LazFileUtils,
  McpToolContext, McpIdeState, McpChmHelp;

const
  SCHEMA_HELP_LIST = '{"type":"object","properties":{}}';

  SCHEMA_HELP_FIND =
    '{"type":"object","properties":{' +
    '"query":{"type":"string","description":"What to look for: a name (TStringList, Application, ' +
    'TStringList.Sorted) or several words that all occur on a page (duplicates sorted stringlist)"},' +
    '"book":{"type":"string","description":"Only this book (a name from help_list, e.g. rtl, lcl, fcl); ' +
    'default: all books"},' +
    '"limit":{"type":"integer","description":"Most results, 1-50 (default 10)"}},' +
    '"required":["query"]}';

  SCHEMA_HELP_READ =
    '{"type":"object","properties":{' +
    '"book":{"type":"string","description":"A name from help_list"},' +
    '"page":{"type":"string","description":"A page from help_find, from a table of contents entry or ' +
    'from the links of a page. Without it: the table of contents"},' +
    '"under":{"type":"string","description":"Without page: the page or the title of a table of ' +
    'contents entry, whose children are listed. Default: the top level"},' +
    '"offset":{"type":"integer","description":"With page: where to continue, as next_offset of the ' +
    'previous answer (default 0)"},' +
    '"max_chars":{"type":"integer","description":"With page: most characters of text, at most 50000 ' +
    '(default 12000)"}},' +
    '"required":["book"]}';

procedure Fail(var Ctx: TMcpToolCall; const AMsg: string);
begin
  Ctx.Error := True;
  Ctx.Result := AMsg;
end;

{ docs/chm of Lazarus, then the folders of the option, each once. }
procedure HelpFolders(out AFolders: TStringArray);
var
  Dir: string;
  Extra: TStringList;
  i: Integer;
begin
  SetLength(AFolders, 0);
  Dir := '$(LazarusDir)';
  if Assigned(IDEMacros) and IDEMacros.SubstituteMacros(Dir) and (Dir <> '') then
  begin
    SetLength(AFolders, 1);
    AFolders[0] := AppendPathDelim(Dir) + 'docs' + PathDelim + 'chm';
  end;
  if not Assigned(McpSettings) or (Trim(McpSettings.HelpFolders) = '') then Exit;
  Extra := TStringList.Create;
  try
    Extra.Delimiter := ';';
    Extra.StrictDelimiter := True;
    Extra.DelimitedText := McpSettings.HelpFolders;
    for i := 0 to Extra.Count - 1 do
      if Trim(Extra[i]) <> '' then
      begin
        SetLength(AFolders, Length(AFolders) + 1);
        AFolders[High(AFolders)] := Trim(Extra[i]);
      end;
  finally
    Extra.Free;
  end;
end;

function Books(out ABooks: TMcpHelpBooks): Boolean;
var
  Dirs: TStringArray;
begin
  HelpFolders(Dirs);
  McpHelpScan(Dirs, ABooks);
  Result := Length(ABooks) > 0;
end;

procedure NoBooks(var Ctx: TMcpToolCall);
begin
  Fail(Ctx, 'no help books found: Lazarus has no docs/chm folder with .chm files here; ' +
            'name folders on Tools > Options > MCP Assistant (Folders with help files)');
end;

procedure DoList(var Ctx: TMcpToolCall);
var
  B: TMcpHelpBooks;
  Obj, E: TJSONObject;
  Arr: TJSONArray;
  i: Integer;
begin
  if not Books(B) then
  begin
    NoBooks(Ctx);
    Exit;
  end;
  Arr := TJSONArray.Create;
  for i := 0 to High(B) do
  begin
    E := TJSONObject.Create;
    E.Add('book', B[i].Name);
    E.Add('title', B[i].Title);
    E.Add('size', B[i].Size);
    E.Add('toc', B[i].HasToc);
    E.Add('index', B[i].HasIndex);
    E.Add('search', B[i].HasSearch);
    Arr.Add(E);
  end;
  Obj := TJSONObject.Create;
  try
    Obj.Add('books', Arr);
    Ctx.Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
end;

procedure DoFind(var Ctx: TMcpToolCall);
var
  B: TMcpHelpBooks;
  R: TJSONArray;
  Obj: TJSONObject;
  Err: string;
begin
  if (Ctx.Params = nil) or (Trim(Ctx.Params.Get('query', '')) = '') then
  begin
    Fail(Ctx, 'query is required');
    Exit;
  end;
  if not Books(B) then
  begin
    NoBooks(Ctx);
    Exit;
  end;
  R := McpHelpFind(B, Trim(Ctx.Params.Get('book', '')), Ctx.Params.Get('query', ''),
    Ctx.Params.Get('limit', 10), Err);
  if R = nil then
  begin
    Fail(Ctx, Err);
    Exit;
  end;
  Obj := TJSONObject.Create;
  try
    Obj.Add('results', R);
    Obj.Add('count', R.Count);
    Ctx.Result := Obj.AsJSON;
  finally
    Obj.Free;
  end;
end;

procedure DoRead(var Ctx: TMcpToolCall);
var
  B: TMcpHelpBooks;
  R: TJSONObject;
  Err: string;
begin
  if (Ctx.Params = nil) or (Trim(Ctx.Params.Get('book', '')) = '') then
  begin
    Fail(Ctx, 'book is required: a name from help_list');
    Exit;
  end;
  if not Books(B) then
  begin
    NoBooks(Ctx);
    Exit;
  end;
  R := McpHelpRead(B, Trim(Ctx.Params.Get('book', '')), Ctx.Params.Get('page', ''),
    Ctx.Params.Get('under', ''), Ctx.Params.Get('offset', 0), Ctx.Params.Get('max_chars', 0), Err);
  if R = nil then
  begin
    Fail(Ctx, Err);
    Exit;
  end;
  try
    Ctx.Result := R.AsJSON;
  finally
    R.Free;
  end;
end;

function DispatchHelpTool(const Name: string; var Ctx: TMcpToolCall): Boolean;
begin
  Result := True;
  if Name = 'help_list' then DoList(Ctx)
  else if Name = 'help_find' then DoFind(Ctx)
  else if Name = 'help_read' then DoRead(Ctx)
  else Result := False;
end;

procedure RegisterHelpSchemas(Tools: TJSONArray);
begin
  Tools.Add(MakeTool('help_list',
    'The CHM help books installed with Lazarus and FPC (rtl, fcl, lcl, lazutils, ref, prog, user, ...) ' +
    'and any the user named in the options: book (the name for the other help_ tools), title, size, ' +
    'and whether it has a table of contents, a keyword index and a full-text index.',
    SCHEMA_HELP_LIST, MCP_ANN_RO));
  Tools.Add(MakeTool('help_find',
    'Search the help books for a name or for words: the answer to "what does TStringList.Sorted do" ' +
    'or "which unit has Application" is in the books, not in memory. Keyword hits first (the class, ' +
    'procedure or property of that name, kind keyword), then pages holding every word (kind text, ' +
    'best first). Each result has book, title and page; pass them to help_read. At most limit results ' +
    '(default 10).',
    SCHEMA_HELP_FIND, MCP_ANN_RO));
  Tools.Add(MakeTool('help_read',
    'Read a help page as plain text (headings with #, code in fences, lists, table cells joined by |), ' +
    'with the pages it links to. Long pages come in pieces: next_offset continues. Without page: the ' +
    'table of contents of the book, one level at a time (under = a page or title, to go down).',
    SCHEMA_HELP_READ, MCP_ANN_RO));
end;

initialization
  RegisterMcpGroup(@DispatchHelpTool);
  RegisterMcpSchemas(@RegisterHelpSchemas);

end.

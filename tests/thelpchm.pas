{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit THelpChm;

{ TTestHelpChm — McpChmHelp (ADR-037): a page as text, links, the books of a folder, keyword and
  full-text search, the table of contents a level at a time.  The unit uses no IDE, so these need
  neither the IDE nor its server.

  The tests on real books need the CHM files of a Lazarus installation (its docs/chm folder): set
  MCP_TEST_CHM_DIR to that folder (the matrix runner passes CHM_DIR of matrix.conf); without it they
  are ignored. No folder is guessed. }

{$mode objfpc}{$H+}

interface

uses
  fpcunit, testregistry, McpChmHelp;

type
  TTestHelpChm = class(TTestCase)
  private
    function ChmDir: string;
    function Books(out ABooks: TMcpHelpBooks): Boolean;
  published
    procedure TestHtmlToTextParagraphsAndEntities;
    procedure TestHtmlToTextDropsScriptStyleHeadAndComments;
    procedure TestHtmlToTextListsHeadingsAndPre;
    procedure TestHtmlToTextCollectsLinks;
    procedure TestHtmlToTextTokenizerCases;
    procedure TestHtmlToTextNumericEntityAndBadUtf8;
    procedure TestNormPageStripsAnchorAndDecodes;
    procedure TestScanSkipsMissingFoldersAndNonChm;
    procedure TestListRealBooks;
    procedure TestFindKeywordRanksExactFirst;
    procedure TestFindFullTextNeedsEveryWord;
    procedure TestFindInOneBookAndUnknownBook;
    procedure TestReadPageAsText;
    procedure TestReadPageInPieces;
    procedure TestReadMissingPageIsAnError;
    procedure TestReadTocOneLevel;
    procedure TestBookWithoutIndexAnswersNoKeywords;
  end;

implementation

uses
  Classes, SysUtils, fpjson;

{ Only the variable: no folder of anybody's machine is guessed. }
function TTestHelpChm.ChmDir: string;
begin
  Result := GetEnvironmentVariable('MCP_TEST_CHM_DIR');
  if (Result <> '') and not FileExists(IncludeTrailingPathDelimiter(Result) + 'rtl.chm') then
    Result := '';
end;

function TTestHelpChm.Books(out ABooks: TMcpHelpBooks): Boolean;
var
  Dir: string;
begin
  Dir := ChmDir;
  Result := Dir <> '';
  if Result then McpHelpScan([Dir], ABooks)
  else Ignore('no Lazarus docs/chm folder (set MCP_TEST_CHM_DIR)');
end;

{ ---- the text of a page ---- }

procedure TTestHelpChm.TestHtmlToTextParagraphsAndEntities;
begin
  AssertEquals('one blank line between paragraphs, entities decoded, white space collapsed',
    'Hello <world> & "you"'#10#10'Second one.',
    McpHtmlToText('<html><body><p>Hello   &lt;world&gt;'#13#10' &amp; &quot;you&quot;</p>' +
                  '<p>Second&nbsp;one.</p></body></html>', nil));
end;

procedure TTestHelpChm.TestHtmlToTextDropsScriptStyleHeadAndComments;
var
  T: string;
begin
  T := McpHtmlToText('<html><head><title>T</title></head><body><style>p{}</style>' +
    '<script>alert(1)</script><!-- note --><p>Text</p><header>H</header></body></html>', nil);
  AssertEquals('only the body text stays ("header" is not "head")', 'Text'#10#10'H', T);
end;

procedure TTestHelpChm.TestHtmlToTextListsHeadingsAndPre;
var
  T: string;
begin
  T := McpHtmlToText('<h1>Title</h1><ul><li>one</li><li>two</li></ul>' +
    '<pre>a := 1;'#10'  b := 2;</pre><p>end</p>', nil);
  AssertEquals('headings, items and a fence that keeps the indentation',
    '# Title'#10#10'- one'#10'- two'#10#10'```'#10'a := 1;'#10'  b := 2;'#10'```'#10#10'end', T);
end;

procedure TTestHelpChm.TestHtmlToTextCollectsLinks;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    McpHtmlToText('<p>See <a href="x/y.html#top">the <b>other</b> page</a> and ' +
                  '<a href=''z.html''>z</a>.</p>', L);
    AssertEquals('two links', 2, L.Count);
    AssertEquals('text and href', 'the other page'#9'x/y.html#top', L[0]);
    AssertEquals('single quotes', 'z'#9'z.html', L[1]);
  finally
    L.Free;
  end;
end;

procedure TTestHelpChm.TestHtmlToTextTokenizerCases;
var
  L: TStringList;
  Title, T: string;
begin
  L := TStringList.Create;
  try
    T := McpHtmlPage('<HTML><HEAD><TITLE>The  title</TITLE></HEAD><BODY>' +
      '<P>One<BR/>two <A title="x > y" HREF="a/b.html">link > text</A></P>' +
      'tail after the last tag', L, Title);
    AssertEquals('title, upper case tags, <br/>, a > in an attribute, text after the last tag',
      'One'#10'two link > text'#10#10'tail after the last tag', T);
    AssertEquals('the title', 'The  title', Title);
    AssertEquals('the link', 1, L.Count);
    AssertEquals('the href after an attribute holding a >', 'link > text'#9'a/b.html', L[0]);
  finally
    L.Free;
  end;
  AssertEquals('empty page', '', McpHtmlToText('', nil));
end;

procedure TTestHelpChm.TestHtmlToTextNumericEntityAndBadUtf8;
var
  T: string;
begin
  T := McpHtmlToText('<p>&#8364; &#x41; ' + #$FF + ' ok</p>', nil);
  AssertEquals('euro as UTF-8, hex entity, a bad byte becomes ?', #$E2#$82#$AC' A ? ok', T);
end;

procedure TTestHelpChm.TestNormPageStripsAnchorAndDecodes;
begin
  AssertEquals('/a/b c.html', McpHelpNormPage('a/b%20c.html#frag'));
  AssertEquals('/x.html', McpHelpNormPage('/x.html'));
  AssertEquals('', McpHelpNormPage('  '));
end;

{ ---- books ---- }

procedure TTestHelpChm.TestScanSkipsMissingFoldersAndNonChm;
var
  B: TMcpHelpBooks;
  Dir, F: string;
  S: TStringList;
begin
  Dir := IncludeTrailingPathDelimiter(GetTempDir) + 'mcp_help_' + IntToStr(GetProcessID);
  ForceDirectories(Dir);
  F := Dir + PathDelim + 'fake.chm';
  S := TStringList.Create;
  try
    S.Text := 'not a chm';
    S.SaveToFile(F);
    McpHelpScan([Dir + '_missing', Dir], B);
    AssertEquals('a file chmreader rejects is no book', 0, Length(B));
  finally
    S.Free;
    DeleteFile(F);
    RemoveDir(Dir);
  end;
end;

procedure TTestHelpChm.TestListRealBooks;
var
  B: TMcpHelpBooks;
  i: Integer;
  Found: Boolean;
begin
  if not Books(B) then Exit;
  Found := False;
  for i := 0 to High(B) do
    if B[i].Name = 'rtl' then
    begin
      Found := True;
      AssertTrue('title', Pos('RTL', B[i].Title) > 0);
      AssertFalse('no quotes around the title', Pos('"', B[i].Title) > 0);
      AssertTrue('toc', B[i].HasToc);
      AssertTrue('index', B[i].HasIndex);
      AssertTrue('search', B[i].HasSearch);
      AssertTrue('size', B[i].Size > 100000);
    end;
  AssertTrue('rtl is listed', Found);
end;

procedure TTestHelpChm.TestFindKeywordRanksExactFirst;
var
  B: TMcpHelpBooks;
  R: TJSONArray;
  Err: string;
begin
  if not Books(B) then Exit;
  R := McpHelpFind(B, 'rtl', 'TStringList', 10, Err);
  try
    AssertTrue(Err, R <> nil);
    AssertTrue('some results', R.Count > 0);
    AssertEquals('the class page is the first answer', 'keyword', R.Objects[0].Get('kind', ''));
    AssertEquals('rtl', R.Objects[0].Get('book', ''));
    AssertTrue('a page name', Pos('tstringlist', LowerCase(R.Objects[0].Get('page', ''))) > 0);
    AssertTrue('no leading slash', Copy(R.Objects[0].Get('page', ''), 1, 1) <> '/');
  finally
    R.Free;
  end;
end;

procedure TTestHelpChm.TestFindFullTextNeedsEveryWord;
var
  B: TMcpHelpBooks;
  R, R2: TJSONArray;
  Err: string;
  i: Integer;
  Text: Boolean;
begin
  if not Books(B) then Exit;
  R := McpHelpFind(B, 'rtl', 'duplicates sorted stringlist', 20, Err);
  try
    AssertTrue(Err, R <> nil);
    AssertTrue('hits', R.Count > 0);
    Text := False;
    for i := 0 to R.Count - 1 do
      if R.Objects[i].Get('kind', '') = 'text' then Text := True;
    AssertTrue('full-text hits are there', Text);
  finally
    R.Free;
  end;
  R2 := McpHelpFind(B, 'rtl', 'duplicates sorted stringlist zzzqqqxxx', 20, Err);
  try
    AssertTrue(Err, R2 <> nil);
    AssertEquals('a word that no page has empties the answer', 0, R2.Count);
  finally
    R2.Free;
  end;
end;

procedure TTestHelpChm.TestFindInOneBookAndUnknownBook;
var
  B: TMcpHelpBooks;
  R: TJSONArray;
  Err: string;
  i: Integer;
begin
  if not Books(B) then Exit;
  R := McpHelpFind(B, 'lcl', 'TButton', 10, Err);
  try
    AssertTrue(Err, R <> nil);
    AssertTrue('hits', R.Count > 0);
    for i := 0 to R.Count - 1 do AssertEquals('only lcl', 'lcl', R.Objects[i].Get('book', ''));
  finally
    R.Free;
  end;
  R := McpHelpFind(B, 'nosuchbook', 'x', 10, Err);
  AssertTrue('unknown book', R = nil);
  AssertTrue('the error names help_list', Pos('help_list', Err) > 0);
  R := McpHelpFind(B, '', '   ', 10, Err);
  AssertTrue('empty query', R = nil);
end;

procedure TTestHelpChm.TestReadPageAsText;
var
  B: TMcpHelpBooks;
  R: TJSONObject;
  Err, Text: string;
begin
  if not Books(B) then Exit;
  R := McpHelpRead(B, 'rtl', 'classes/tstringlist.html', '', 0, 0, Err);
  try
    AssertTrue(Err, R <> nil);
    Text := R.Get('text', '');
    AssertTrue('the page names the class', Pos('TStringList', Text) > 0);
    AssertEquals('no tags left', 0, Pos('<p>', Text));
    AssertTrue('a title', R.Get('title', '') <> '');
    AssertTrue('links', R.Arrays['links'].Count > 0);
  finally
    R.Free;
  end;
end;

procedure TTestHelpChm.TestReadPageInPieces;
var
  B: TMcpHelpBooks;
  R: TJSONObject;
  Err, All, Piece: string;
  Off, Total, Guard: Integer;
begin
  if not Books(B) then Exit;
  All := '';
  Off := 0;
  Guard := 0;
  repeat
    R := McpHelpRead(B, 'rtl', '/classes/tstringlist.html#top', '', Off, 1000, Err);
    AssertTrue(Err, R <> nil);
    try
      Piece := R.Get('text', '');
      AssertTrue('a piece is at most 1000 bytes (plus a UTF-8 tail)', Length(Piece) <= 1003);
      All := All + Piece;
      Total := R.Get('total_chars', 0);
      if R.Get('truncated', False) then Off := R.Get('next_offset', 0) else Off := -1;
    finally
      R.Free;
    end;
    Inc(Guard);
  until (Off < 0) or (Guard > 100);
  AssertTrue('the pieces end', Guard <= 100);
  AssertEquals('the pieces make the whole text', Total, Length(All));
end;

procedure TTestHelpChm.TestReadMissingPageIsAnError;
var
  B: TMcpHelpBooks;
  R: TJSONObject;
  Err: string;
begin
  if not Books(B) then Exit;
  R := McpHelpRead(B, 'rtl', 'no/such/page.html', '', 0, 0, Err);
  AssertTrue('nil', R = nil);
  AssertTrue('the error names the page', Pos('no/such/page.html', Err) > 0);
end;

procedure TTestHelpChm.TestReadTocOneLevel;
var
  B: TMcpHelpBooks;
  R, R2: TJSONObject;
  Err, Title: string;
  i: Integer;
begin
  if not Books(B) then Exit;
  R := McpHelpRead(B, 'rtl', '', '', 0, 0, Err);
  try
    AssertTrue(Err, R <> nil);
    AssertTrue('top level entries', R.Arrays['entries'].Count > 0);
    AssertTrue('and not all 5000 of them', R.Arrays['entries'].Count <= 300);
    Title := '';
    for i := 0 to R.Arrays['entries'].Count - 1 do
      if R.Arrays['entries'].Objects[i].Get('children', 0) > 0 then
      begin
        Title := R.Arrays['entries'].Objects[i].Get('title', '');
        Break;
      end;
    AssertTrue('an entry with children', Title <> '');
  finally
    R.Free;
  end;
  R2 := McpHelpRead(B, 'rtl', '', Title, 0, 0, Err);
  try
    AssertTrue(Err, R2 <> nil);
    AssertTrue('the children of it', R2.Arrays['entries'].Count > 0);
  finally
    R2.Free;
  end;
  R2 := McpHelpRead(B, 'rtl', '', 'no such entry anywhere', 0, 0, Err);
  AssertTrue('unknown under', R2 = nil);
end;

procedure TTestHelpChm.TestBookWithoutIndexAnswersNoKeywords;
var
  B: TMcpHelpBooks;
  R: TJSONArray;
  Err: string;
  i: Integer;
  Name: string;
begin
  if not Books(B) then Exit;
  Name := '';
  for i := 0 to High(B) do
    if not B[i].HasIndex then Name := B[i].Name;
  if Name = '' then
  begin
    Ignore('every book here has an index');
    Exit;
  end;
  R := McpHelpFind(B, Name, 'unit', 5, Err);    { GetIndexSitemap answers nil for such a book }
  try
    AssertTrue(Err, R <> nil);
  finally
    R.Free;
  end;
end;

initialization
  RegisterTest(TTestHelpChm);

end.

{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit McpChmHelp;

{ Reading CHM help files for help_list, help_find and help_read (ADR-037).

  FPC's chmreader does the container work; this unit adds what a client needs: the books of some
  folders, a ranked search (index keywords, then the full-text index), a page as plain text and the
  table of contents a level at a time.  No IDE unit, so the test program links it.

  One lock for everything: a reader keeps one stream position and one entry cache, so two calls
  at once would read each other's data, and help calls are short.  The readers and their keyword
  lists of the four books used last stay open. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpjson;

type
  TMcpHelpBook = record
    Name      : string;    { file name without .chm, lower case: what the client passes as book }
    Title     : string;
    FileName  : string;
    Size      : Int64;
    HasToc    : Boolean;
    HasIndex  : Boolean;
    HasSearch : Boolean;
  end;
  TMcpHelpBooks = array of TMcpHelpBook;

const
  MCP_HELP_MAX_BOOKS   = 4;        { readers kept open }
  MCP_HELP_DEFAULT_CHARS = 12000;  { help_read: characters of text per call }
  MCP_HELP_MAX_CHARS   = 50000;
  MCP_HELP_MAX_ENTRIES = 300;      { help_read: table of contents entries per call }
  MCP_HELP_MAX_LINKS   = 40;

{ The .chm files of the folders (a folder that does not exist is skipped), by name; a name found
  in an earlier folder wins.  Only files chmreader accepts are listed. }
procedure McpHelpScan(const ADirs: array of string; out ABooks: TMcpHelpBooks);

{ A JSON array of objects with book, title, page and kind; kind is "keyword" or "text".  ABook = '' searches all
  books.  nil with AErr set on a bad book or an empty query.  The caller frees the array. }
function McpHelpFind(const ABooks: TMcpHelpBooks; const ABook, AQuery: string;
  ALimit: Integer; out AErr: string): TJSONArray;

{ A page as text (APage), or one level of the table of contents (APage = ''; AUnder = a page or a
  title of the table of contents, '' = the top).  nil with AErr set on a bad book or page.  The
  caller frees the object. }
function McpHelpRead(const ABooks: TMcpHelpBooks; const ABook, APage, AUnder: string;
  AOffset, AMaxChars: Integer; out AErr: string): TJSONObject;

{ Drops the open readers (a test, or a changed folder list). }
procedure McpHelpCloseAll;

{ For the tests. }
function McpHtmlToText(const AHtml: string; ALinks: TStrings): string;
function McpHtmlPage(const AHtml: string; ALinks: TStrings; out ATitle: string): string;
function McpHelpNormPage(const APage: string): string;

implementation

uses
  contnrs, StrUtils, LazUTF8, fasthtmlparser, htmlutil, chmreader, chmsitemap, chmfiftimain;

type
  TBookCache = class
  public
    FileName : string;
    Reader   : TChmReader;
    Names    : TStringList;    { index rows: the keyword as written, and lower case }
    NamesLC  : TStringList;
    Pages    : TStringList;    { the page of each row }
    IndexRead: Boolean;
    SearchTried: Boolean;
    destructor Destroy; override;
  end;

  TCandidate = record
    Rank  : Integer;
    Score : Integer;
    Book  : string;
    Title : string;
    Page  : string;
    Kind  : string;
  end;

var
  GLock  : TRTLCriticalSection;
  GCache : TObjectList;     { of TBookCache, the newest last }

destructor TBookCache.Destroy;
begin
  Names.Free;
  NamesLC.Free;
  Pages.Free;
  Reader.Free;
  inherited Destroy;
end;

{ ---- text helpers ---- }

function PercentDecode(const S: string): string;
var
  i, v: Integer;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    if (S[i] = '%') and (i + 2 <= Length(S)) and TryStrToInt('$' + Copy(S, i + 1, 2), v) then
    begin
      Result := Result + Chr(v);
      Inc(i, 3);
    end
    else
    begin
      Result := Result + S[i];
      Inc(i);
    end;
  end;
end;

{ chmreader wants a leading slash and takes neither a #fragment nor %20. }
function McpHelpNormPage(const APage: string): string;
var
  p: Integer;
begin
  Result := Trim(APage);
  p := Pos('#', Result);
  if p > 0 then SetLength(Result, p - 1);
  Result := PercentDecode(Result);
  if (Result <> '') and (Result[1] <> '/') then Result := '/' + Result;
end;

{ The form given back to clients: no leading slash, as the index of a book writes it. }
function ClientPage(const APage: string): string;
begin
  Result := APage;
  if (Result <> '') and (Result[1] = '/') then Delete(Result, 1, 1);
end;

{ An invalid byte becomes '?': JSON must carry UTF-8. }
function CleanUtf8(const S: string): string;
var
  p: PtrInt;
begin
  Result := S;
  while Result <> '' do
  begin
    p := FindInvalidUTF8Codepoint(PChar(Result), Length(Result), True);
    if p < 0 then Break;
    Result[p + 1] := '?';
  end;
end;

{ href of an a tag, resolved against the page it is on; '' for a link we do not follow. }
function ResolveLink(const ABasePage, AHref: string): string;
var
  H, Dir: string;
  Parts : TStringList;
  i: Integer;
begin
  Result := '';
  H := Trim(AHref);
  if (H = '') or (H[1] = '#') or (Pos('://', H) > 0) or (Pos(':', Copy(H, 1, 12)) > 0) then Exit;
  i := Pos('#', H);
  if i > 0 then SetLength(H, i - 1);
  if H = '' then Exit;
  H := PercentDecode(H);
  if H[1] <> '/' then
  begin
    Dir := ExtractFilePath(StringReplace(ABasePage, '\', '/', [rfReplaceAll]));
    Dir := StringReplace(Dir, '\', '/', [rfReplaceAll]);
    H := Dir + H;
  end;
  Parts := TStringList.Create;
  try
    Parts.Delimiter := '/';
    Parts.StrictDelimiter := True;
    Parts.DelimitedText := H;
    for i := Parts.Count - 1 downto 0 do
      if (Parts[i] = '') or (Parts[i] = '.') then Parts.Delete(i);
    i := 0;
    while i < Parts.Count do
      if Parts[i] = '..' then
      begin
        Parts.Delete(i);
        if i > 0 then
        begin
          Dec(i);
          Parts.Delete(i);
        end;
      end
      else Inc(i);
    Result := '';
    for i := 0 to Parts.Count - 1 do
      if Result = '' then Result := Parts[i] else Result := Result + '/' + Parts[i];
  finally
    Parts.Free;
  end;
end;

{ ---- HTML to text ---- }

type
  { Turns the events of FPC's HTML tokenizer (fasthtmlparser, the one chmsitemap reads .hhk files
    with) into text: blocks separated by blank lines, white space collapsed, <pre> as a fence,
    list items as "- ", table cells joined with " | ", headings with #. }
  THtmlText = class
  private
    FBuf      : string;
    FLen      : Integer;
    FPrefix   : string;
    FLinkHref : string;
    FLinkStart: Integer;
    FSkipTag  : string;     { script, style or head: nothing counts until its end tag }
    FInTitle  : Boolean;
    FInPre    : Boolean;
    FPendSpace: Boolean;
    FCellSep  : Boolean;
    FPendBreak: Integer;
    procedure Put(const S: string);
    function LastIsLf: Boolean;
    procedure WantBreak(ACount: Integer);
    procedure Flush;
    procedure Text(const S: string);
    procedure Entity(const AName: string);
  public
    Title : string;
    Links : TStrings;
    constructor Create;
    procedure FoundTag(NoCaseTag, ActualTag: string);
    procedure FoundText(AText: string);
    function Finish: string;
  end;

constructor THtmlText.Create;
begin
  inherited Create;
  SetLength(FBuf, 4096);
end;

procedure THtmlText.Put(const S: string);
begin
  if FLen + Length(S) > Length(FBuf) then SetLength(FBuf, (FLen + Length(S)) * 2);
  Move(S[1], FBuf[FLen + 1], Length(S));
  Inc(FLen, Length(S));
end;

function THtmlText.LastIsLf: Boolean;
begin
  Result := (FLen = 0) or (FBuf[FLen] = #10);
end;

procedure THtmlText.WantBreak(ACount: Integer);
begin
  if ACount > FPendBreak then FPendBreak := ACount;
end;

{ What waits (line breaks, a space, a list marker, a cell separator) goes out before the next text. }
procedure THtmlText.Flush;
var
  Have, k: Integer;
begin
  if FPendBreak > 0 then
  begin
    if FLen > 0 then
    begin
      Have := 0;
      k := FLen;
      while (k > 0) and (FBuf[k] = #10) and (Have < 2) do
      begin
        Inc(Have);
        Dec(k);
      end;
      while Have < FPendBreak do
      begin
        Put(#10);
        Inc(Have);
      end;
    end;
    FPendBreak := 0;
    FCellSep := False;
  end
  else if FCellSep then
  begin
    if not LastIsLf then Put(' | ');
    FCellSep := False;
  end
  else if FPendSpace and not LastIsLf then Put(' ');
  FPendSpace := False;
  if FPrefix <> '' then
  begin
    Put(FPrefix);
    FPrefix := '';
  end;
end;

procedure THtmlText.Text(const S: string);
var
  k: Integer;
begin
  for k := 1 to Length(S) do
    if FInPre then
    begin
      if S[k] <> #13 then
      begin
        Flush;
        Put(S[k]);
      end;
    end
    else if S[k] in [#9, #10, #13, ' '] then FPendSpace := True
    else
    begin
      Flush;
      Put(S[k]);
    end;
end;

procedure THtmlText.Entity(const AName: string);
var
  cp: Integer;
begin
  if AName = 'lt' then Text('<')
  else if AName = 'gt' then Text('>')
  else if AName = 'amp' then Text('&')
  else if AName = 'quot' then Text('"')
  else if AName = 'apos' then Text('''')
  else if AName = 'nbsp' then Text(' ')
  else if AName = 'copy' then Text(#$C2#$A9)
  else if AName = 'mdash' then Text(#$E2#$80#$94)
  else if AName = 'ndash' then Text(#$E2#$80#$93)
  else if (Length(AName) > 1) and (AName[1] = '#') then
  begin
    if AName[2] in ['x', 'X'] then cp := StrToIntDef('$' + Copy(AName, 3, 8), -1)
    else cp := StrToIntDef(Copy(AName, 2, 8), -1);
    if (cp > 0) and (cp < $110000) then Text(UnicodeToUTF8(cp)) else Text('&' + AName + ';');
  end
  else Text('&' + AName + ';');
end;

procedure THtmlText.FoundText(AText: string);
var
  i, j: Integer;
begin
  if FInTitle then
  begin
    Title := Title + AText;
    Exit;
  end;
  if FSkipTag <> '' then Exit;
  i := 1;
  while i <= Length(AText) do
  begin
    j := PosEx('&', AText, i);
    if j = 0 then
    begin
      Text(Copy(AText, i, MaxInt));
      Break;
    end;
    Text(Copy(AText, i, j - i));
    i := PosEx(';', AText, j + 1);
    if (i = 0) or (i - j > 10) then
    begin
      Text('&');         { a bare & }
      i := j + 1;
    end
    else
    begin
      Entity(Copy(AText, j + 1, i - j - 1));
      Inc(i);
    end;
  end;
end;

procedure THtmlText.FoundTag(NoCaseTag, ActualTag: string);
var
  Name, LinkText: string;
  Closing: Boolean;
begin
  Name := LowerCase(GetTagName(ActualTag));
  Closing := (Name <> '') and (Name[1] = '/');
  if Closing then Delete(Name, 1, 1);
  if (Name <> '') and (Name[Length(Name)] = '/') then SetLength(Name, Length(Name) - 1);   { <br/> }
  if (Name = '') or (Name[1] = '!') then Exit;                                              { comment, doctype }
  if (Name = 'title') and ((FSkipTag = '') or (FSkipTag = 'head')) then
  begin
    FInTitle := not Closing;
    Exit;
  end;
  if FSkipTag <> '' then
  begin
    if Closing and (Name = FSkipTag) then FSkipTag := '';
    Exit;
  end;
  if (not Closing) and ((Name = 'script') or (Name = 'style') or (Name = 'head')) then
  begin
    FSkipTag := Name;
    Exit;
  end;
  if (Name = 'p') or (Name = 'ul') or (Name = 'ol') or (Name = 'table') or (Name = 'dl') or
     (Name = 'blockquote') then WantBreak(2)
  else if (Name = 'br') or (Name = 'div') or (Name = 'tr') or (Name = 'dt') or (Name = 'dd') then
    WantBreak(1)
  else if Name = 'li' then
  begin
    WantBreak(1);
    if not Closing then FPrefix := '- ';
  end
  else if (Length(Name) = 2) and (Name[1] = 'h') and (Name[2] in ['1'..'6']) then
  begin
    WantBreak(2);
    if not Closing then FPrefix := StringOfChar('#', Ord(Name[2]) - Ord('0')) + ' ';
  end
  else if (Name = 'td') or (Name = 'th') then
  begin
    if not Closing then FCellSep := True;
  end
  else if Name = 'pre' then
  begin
    if not Closing then
    begin
      WantBreak(2);
      Flush;
      Put('```');
      FPendBreak := 1;
      FInPre := True;
    end
    else
    begin
      FInPre := False;
      if not LastIsLf then Put(#10);
      Put('```');
      FPendBreak := 2;
    end;
  end
  else if Name = 'a' then
  begin
    if not Closing then
    begin
      FLinkHref := GetVal(ActualTag, 'href');
      FLinkStart := FLen;
    end
    else
    begin
      if (FLinkHref <> '') and (Links <> nil) and (Links.Count < MCP_HELP_MAX_LINKS) then
      begin
        LinkText := Trim(StringReplace(Copy(FBuf, FLinkStart + 1, FLen - FLinkStart), #10, ' ', [rfReplaceAll]));
        if LinkText <> '' then Links.Add(Copy(LinkText, 1, 60) + #9 + FLinkHref);
      end;
      FLinkHref := '';
    end;
  end;
end;

function THtmlText.Finish: string;
begin
  if FInPre then
  begin
    if not LastIsLf then Put(#10);
    Put('```');
  end;
  Result := CleanUtf8(Trim(Copy(FBuf, 1, FLen)));
end;

{ The text of a page, its title, and its links as "text<TAB>href" lines (ALinks may be nil).
  Not for markup that is broken: the documentation CHMs carry fpdoc's HTML. }
function McpHtmlPage(const AHtml: string; ALinks: TStrings; out ATitle: string): string;
var
  T: THtmlText;
  P: THTMLParser;
  Html: string;
begin
  Result := '';
  ATitle := '';
  if AHtml = '' then Exit;
  { the tokenizer drops the text after the last tag: end with one }
  Html := AHtml + '<br>';
  T := THtmlText.Create;
  P := THTMLParser.Create(PChar(Html));
  try
    T.Links := ALinks;
    P.OnFoundTag := @T.FoundTag;
    P.OnFoundText := @T.FoundText;
    P.Exec;
    Result := T.Finish;
    ATitle := CleanUtf8(Trim(StringReplace(StringReplace(T.Title, #10, ' ', [rfReplaceAll]), #13, '', [rfReplaceAll])));
  finally
    P.Free;
    T.Free;
  end;
end;

function McpHtmlToText(const AHtml: string; ALinks: TStrings): string;
var
  Title: string;
begin
  Result := McpHtmlPage(AHtml, ALinks, Title);
end;

{ ---- books ---- }

function OpenReader(const AFile: string): TChmReader;
var
  FS: TFileStream;
begin
  Result := nil;
  try
    FS := TFileStream.Create(AFile, fmOpenRead or fmShareDenyNone);
  except
    Exit;
  end;
  try
    Result := TChmReader.Create(FS, True);
  except
    FS.Free;
    Exit;
  end;
  if not Result.IsValidFile then FreeAndNil(Result);
end;

function BookTitle(R: TChmReader; const AName: string): string;
begin
  Result := Trim(StringReplace(R.Title, '"', '', [rfReplaceAll]));
  if Result = '' then Result := AName;
end;

procedure McpHelpScan(const ADirs: array of string; out ABooks: TMcpHelpBooks);
var
  d, k: Integer;
  SR: TSearchRec;
  Dir, FN, BName: string;
  R: TChmReader;
  Known: Boolean;
begin
  ABooks := nil;
  EnterCriticalSection(GLock);
  try
    for d := Low(ADirs) to High(ADirs) do
    begin
      Dir := Trim(ADirs[d]);
      if (Dir = '') or not DirectoryExists(Dir) then Continue;
      Dir := IncludeTrailingPathDelimiter(Dir);
      if FindFirst(Dir + '*.chm', faAnyFile and not faDirectory, SR) <> 0 then Continue;
      try
        repeat
          FN := Dir + SR.Name;
          BName := LowerCase(ChangeFileExt(SR.Name, ''));
          Known := False;
          for k := 0 to High(ABooks) do
            if ABooks[k].Name = BName then Known := True;
          if Known then Continue;
          R := OpenReader(FN);
          if R = nil then Continue;
          try
            SetLength(ABooks, Length(ABooks) + 1);
            with ABooks[High(ABooks)] do
            begin
              Name := BName;
              Title := CleanUtf8(BookTitle(R, BName));
              FileName := FN;
              Size := SR.Size;
              HasToc := R.TOCFile <> '';
              HasIndex := R.IndexFile <> '';
              HasSearch := R.ObjectExists('/$FIftiMain') > 0;
            end;
          finally
            R.Free;
          end;
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    end;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

procedure McpHelpCloseAll;
begin
  EnterCriticalSection(GLock);
  try
    GCache.Clear;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

{ The open reader of a book (call with the lock held). }
function Acquire(const AFile: string): TBookCache;
var
  i: Integer;
begin
  for i := 0 to GCache.Count - 1 do
    if TBookCache(GCache[i]).FileName = AFile then
    begin
      Result := TBookCache(GCache[i]);
      GCache.Move(i, GCache.Count - 1);    { the newest last }
      Exit;
    end;
  Result := TBookCache.Create;
  Result.FileName := AFile;
  Result.Reader := OpenReader(AFile);
  if Result.Reader = nil then
  begin
    FreeAndNil(Result);
    Exit;
  end;
  Result.Names := TStringList.Create;
  Result.NamesLC := TStringList.Create;
  Result.Pages := TStringList.Create;
  GCache.Add(Result);
  while GCache.Count > MCP_HELP_MAX_BOOKS do GCache.Delete(0);
end;

function FindBook(const ABooks: TMcpHelpBooks; const AName: string; out ABook: TMcpHelpBook): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(ABooks) do
    if SameText(ABooks[i].Name, Trim(AName)) then
    begin
      ABook := ABooks[i];
      Exit(True);
    end;
end;

{ ---- the keyword index ---- }

procedure AddIndexItems(AItems: TChmSiteMapItems; const APrefix: string; B: TBookCache; ADepth: Integer);
var
  i, j: Integer;
  It: TChmSiteMapItem;
  N, U, Seen: string;
begin
  if AItems = nil then Exit;
  for i := 0 to AItems.Count - 1 do
  begin
    It := AItems.Item[i];
    N := Trim(It.Name);
    if APrefix <> '' then N := APrefix + '.' + N;
    Seen := #10;
    { Item.Local is the first sub item only; the pages of the others count too }
    for j := 0 to It.SubItemCount - 1 do
    begin
      U := ClientPage(McpHelpNormPage(It.SubItem[j].Local));
      if (U <> '') and (Pos(#10 + U + #10, Seen) = 0) then
      begin
        Seen := Seen + U + #10;
        B.Names.Add(N);
        B.NamesLC.Add(LowerCase(N));
        B.Pages.Add(U);
      end;
    end;
    if ADepth < 3 then AddIndexItems(It.Children, N, B, ADepth + 1);
  end;
end;

procedure ReadIndex(B: TBookCache);
var
  M: TChmSiteMap;
begin
  if B.IndexRead then Exit;
  B.IndexRead := True;
  if B.Reader.IndexFile = '' then Exit;     { GetIndexSitemap answers nil without an index }
  M := B.Reader.GetIndexSitemap(False);
  if M = nil then Exit;
  try
    AddIndexItems(M.Items, '', B, 0);
  finally
    M.Free;
  end;
end;

{ ---- search ---- }

function PrepareSearch(B: TBookCache): Boolean;
var
  MS: TMemoryStream;
begin
  if (B.Reader.SearchReader = nil) and not B.SearchTried then
  begin
    B.SearchTried := True;
    MS := B.Reader.GetObject('/$FIftiMain');
    if MS <> nil then B.Reader.SearchReader := TChmSearchReader.Create(MS, True);
  end;
  Result := B.Reader.SearchReader <> nil;
end;

{ topic -> score of one word (body hits, a title hit counts 5) }
procedure WordTopics(B: TBookCache; const AWord: string; ATopics: TStringList);
var
  Body, Title: TChmWLCTopicArray;
  i, k: Integer;
begin
  Body := B.Reader.SearchReader.LookupWord(AWord, Title, True);
  for i := 0 to High(Body) do
  begin
    k := ATopics.IndexOf(IntToStr(Body[i].TopicIndex));
    if k < 0 then k := ATopics.AddObject(IntToStr(Body[i].TopicIndex), TObject(PtrInt(0)));
    ATopics.Objects[k] := TObject(PtrInt(ATopics.Objects[k]) + Length(Body[i].LocationCodes));
  end;
  for i := 0 to High(Title) do
  begin
    k := ATopics.IndexOf(IntToStr(Title[i].TopicIndex));
    if k < 0 then k := ATopics.AddObject(IntToStr(Title[i].TopicIndex), TObject(PtrInt(0)));
    ATopics.Objects[k] := TObject(PtrInt(ATopics.Objects[k]) + 5);
  end;
end;

procedure AddCandidate(var AList: array of TCandidate; var ACount: Integer; const AC: TCandidate);
begin
  if ACount > High(AList) then Exit;
  AList[ACount] := AC;
  Inc(ACount);
end;

procedure FindInBook(const ABook: TMcpHelpBook; const AQuery, AQueryLC: string;
  var AList: array of TCandidate; var ACount: Integer);
var
  B: TBookCache;
  i, r, k, Score: Integer;
  C: TCandidate;
  Words, All, Cur: TStringList;
  Title, Url: string;
  Topic: LongInt;
begin
  B := Acquire(ABook.FileName);
  if B = nil then Exit;
  ReadIndex(B);
  for i := 0 to B.NamesLC.Count - 1 do
  begin
    if B.NamesLC[i] = AQueryLC then r := 0
    else if Pos(AQueryLC + ' ', B.NamesLC[i]) = 1 then r := 1      { "abs  procedure" }
    else if Pos(AQueryLC, B.NamesLC[i]) = 1 then r := 2
    else Continue;
    C.Rank := r;
    C.Score := 0;
    C.Book := ABook.Name;
    C.Title := CleanUtf8(B.Names[i]);
    C.Page := B.Pages[i];
    C.Kind := 'keyword';
    AddCandidate(AList, ACount, C);
  end;
  if not PrepareSearch(B) then Exit;
  Words := TStringList.Create;
  All := TStringList.Create;
  try
    Words.Delimiter := ' ';
    Words.StrictDelimiter := True;
    Words.DelimitedText := AQueryLC;
    for i := Words.Count - 1 downto 0 do
      if Words[i] = '' then Words.Delete(i);
    if Words.Count = 0 then Exit;
    All.Sorted := False;
    WordTopics(B, Words[0], All);
    for i := 1 to Words.Count - 1 do
    begin
      Cur := TStringList.Create;
      try
        WordTopics(B, Words[i], Cur);
        for k := All.Count - 1 downto 0 do
          if Cur.IndexOf(All[k]) < 0 then All.Delete(k)
          else All.Objects[k] := TObject(PtrInt(All.Objects[k]) + PtrInt(Cur.Objects[Cur.IndexOf(All[k])]));
      finally
        Cur.Free;
      end;
    end;
    { the best topics first; only as many as can matter }
    for i := 0 to All.Count - 1 do
      All[i] := Format('%.9d', [999999999 - PtrInt(All.Objects[i])]) + ' ' + All[i];
    All.Sort;
    for i := 0 to All.Count - 1 do
    begin
      if ACount > High(AList) then Break;
      Score := 999999999 - StrToIntDef(Copy(All[i], 1, 9), 0);
      Topic := StrToIntDef(Copy(All[i], 11, 20), -1);
      if Topic < 0 then Continue;
      Url := B.Reader.LookupTopicByID(Topic, Title);
      if Url = '' then Continue;
      C.Rank := 3;
      C.Score := Score;
      C.Book := ABook.Name;
      C.Title := CleanUtf8(Trim(Title));
      C.Page := ClientPage(McpHelpNormPage(Url));
      C.Kind := 'text';
      AddCandidate(AList, ACount, C);
      if i >= 60 then Break;
    end;
  finally
    Words.Free;
    All.Free;
  end;
end;

function McpHelpFind(const ABooks: TMcpHelpBooks; const ABook, AQuery: string;
  ALimit: Integer; out AErr: string): TJSONArray;
var
  Book: TMcpHelpBook;
  List: array of TCandidate;
  Count, i, k: Integer;
  Order: TStringList;
  Q, QLC: string;
  O: TJSONObject;
  Seen: string;
begin
  Result := nil;
  AErr := '';
  Q := Trim(AQuery);
  if Q = '' then
  begin
    AErr := 'query is empty';
    Exit;
  end;
  if (ABook <> '') and not FindBook(ABooks, ABook, Book) then
  begin
    AErr := 'unknown book "' + ABook + '": help_list names the books';
    Exit;
  end;
  if ALimit < 1 then ALimit := 10;
  if ALimit > 50 then ALimit := 50;
  QLC := LowerCase(Q);
  SetLength(List, 2000);
  Count := 0;
  EnterCriticalSection(GLock);
  try
    for i := 0 to High(ABooks) do
      if (ABook = '') or SameText(ABooks[i].Name, Book.Name) then
        FindInBook(ABooks[i], Q, QLC, List, Count);
  finally
    LeaveCriticalSection(GLock);
  end;
  Order := TStringList.Create;
  try
    for i := 0 to Count - 1 do
      Order.AddObject(Format('%d %.9d %.6d', [List[i].Rank, 999999999 - List[i].Score, i]), TObject(PtrInt(i)));
    Order.Sort;
    Result := TJSONArray.Create;
    Seen := #10;
    for i := 0 to Order.Count - 1 do
    begin
      k := PtrInt(Order.Objects[i]);
      if Pos(#10 + List[k].Book + '/' + List[k].Page + #10, Seen) > 0 then Continue;
      Seen := Seen + List[k].Book + '/' + List[k].Page + #10;
      O := TJSONObject.Create;
      O.Add('book', List[k].Book);
      O.Add('title', List[k].Title);
      O.Add('page', List[k].Page);
      O.Add('kind', List[k].Kind);
      Result.Add(O);
      if Result.Count >= ALimit then Break;
    end;
  finally
    Order.Free;
  end;
end;

{ ---- reading ---- }

function ItemPage(It: TChmSiteMapItem): string;
var
  j: Integer;
begin
  Result := '';
  for j := 0 to It.SubItemCount - 1 do
    if Result = '' then Result := ClientPage(McpHelpNormPage(It.SubItem[j].Local));
end;

{ The children of the item whose page or title is AUnder (nil: not found). }
function FindUnder(AItems: TChmSiteMapItems; const AUnder: string): TChmSiteMapItems;
var
  i: Integer;
  It: TChmSiteMapItem;
  Page: string;
begin
  Result := nil;
  if AItems = nil then Exit;
  Page := ClientPage(McpHelpNormPage(AUnder));
  for i := 0 to AItems.Count - 1 do
  begin
    It := AItems.Item[i];
    if ((Page <> '') and SameText(ItemPage(It), Page)) or SameText(Trim(It.Name), Trim(AUnder)) then
      Exit(It.Children);
    Result := FindUnder(It.Children, AUnder);
    if Result <> nil then Exit;
  end;
end;

function ReadToc(B: TBookCache; const ABook, AUnder: string; out AErr: string): TJSONObject;
var
  M: TChmSiteMap;
  Items: TChmSiteMapItems;
  Arr: TJSONArray;
  E: TJSONObject;
  i: Integer;
  Page: string;
begin
  Result := nil;
  AErr := '';
  if B.Reader.TOCFile = '' then
  begin
    AErr := 'book "' + ABook + '" has no table of contents: use help_find';
    Exit;
  end;
  M := B.Reader.GetTOCSitemap(False);
  if M = nil then
  begin
    AErr := 'the table of contents of "' + ABook + '" could not be read';
    Exit;
  end;
  try
    if Trim(AUnder) = '' then Items := M.Items
    else
    begin
      Items := FindUnder(M.Items, AUnder);
      if Items = nil then
      begin
        AErr := 'nothing under "' + AUnder + '" in the table of contents of "' + ABook + '"';
        Exit;
      end;
    end;
    Result := TJSONObject.Create;
    Result.Add('book', ABook);
    Result.Add('under', Trim(AUnder));
    Arr := TJSONArray.Create;
    for i := 0 to Items.Count - 1 do
    begin
      if i >= MCP_HELP_MAX_ENTRIES then
      begin
        Result.Add('truncated', True);
        Break;
      end;
      E := TJSONObject.Create;
      E.Add('title', CleanUtf8(Trim(Items.Item[i].Name)));
      Page := ItemPage(Items.Item[i]);
      if Page <> '' then E.Add('page', Page);
      E.Add('children', Items.Item[i].Children.Count);
      Arr.Add(E);
    end;
    Result.Add('entries', Arr);
    Result.Add('total', Items.Count);
  finally
    M.Free;
  end;
end;

function ReadPage(B: TBookCache; const ABook, APage: string; AOffset, AMaxChars: Integer;
  out AErr: string): TJSONObject;
var
  Name, Html, Text, Slice, PageTitle: string;
  MS: TMemoryStream;
  Links: TStringList;
  Arr: TJSONArray;
  L: TJSONObject;
  i, p, Last: Integer;
  Href, Target: string;
begin
  Result := nil;
  AErr := '';
  Name := McpHelpNormPage(APage);
  MS := B.Reader.GetObject(Name);
  if MS = nil then
  begin
    AErr := 'no page "' + APage + '" in book "' + ABook + '": take a page from help_find or from the table of contents';
    Exit;
  end;
  try
    SetLength(Html, MS.Size);
    if MS.Size > 0 then MS.ReadBuffer(Html[1], MS.Size);
  finally
    MS.Free;
  end;
  Links := TStringList.Create;
  try
    Text := McpHtmlPage(Html, Links, PageTitle);
    if AOffset < 0 then AOffset := 0;
    if AMaxChars < 1 then AMaxChars := MCP_HELP_DEFAULT_CHARS;
    if AMaxChars > MCP_HELP_MAX_CHARS then AMaxChars := MCP_HELP_MAX_CHARS;
    { a cut must not fall inside a UTF-8 sequence }
    p := AOffset;
    while (p > 0) and (p < Length(Text)) and ((Ord(Text[p + 1]) and $C0) = $80) do Inc(p);
    Last := p + AMaxChars;
    if Last < Length(Text) then
      while (Last < Length(Text)) and ((Ord(Text[Last + 1]) and $C0) = $80) do Inc(Last)
    else Last := Length(Text);
    Slice := Copy(Text, p + 1, Last - p);
    Result := TJSONObject.Create;
    Result.Add('book', ABook);
    Result.Add('page', ClientPage(Name));
    Result.Add('title', PageTitle);
    Result.Add('text', Slice);
    Result.Add('offset', p);
    Result.Add('total_chars', Length(Text));
    if Last < Length(Text) then
    begin
      Result.Add('truncated', True);
      Result.Add('next_offset', Last);
    end;
    Arr := TJSONArray.Create;
    for i := 0 to Links.Count - 1 do
    begin
      p := Pos(#9, Links[i]);
      Href := Copy(Links[i], p + 1, MaxInt);
      Target := ResolveLink(Name, Href);
      if Target = '' then Continue;
      if B.Reader.ObjectExists('/' + Target) = 0 then Continue;
      L := TJSONObject.Create;
      L.Add('text', CleanUtf8(Copy(Links[i], 1, p - 1)));
      L.Add('page', Target);
      Arr.Add(L);
    end;
    Result.Add('links', Arr);
  finally
    Links.Free;
  end;
end;

function McpHelpRead(const ABooks: TMcpHelpBooks; const ABook, APage, AUnder: string;
  AOffset, AMaxChars: Integer; out AErr: string): TJSONObject;
var
  Book: TMcpHelpBook;
  B: TBookCache;
begin
  Result := nil;
  AErr := '';
  if not FindBook(ABooks, ABook, Book) then
  begin
    AErr := 'unknown book "' + ABook + '": help_list names the books';
    Exit;
  end;
  EnterCriticalSection(GLock);
  try
    B := Acquire(Book.FileName);
    if B = nil then
    begin
      AErr := 'book "' + Book.Name + '" could not be opened';
      Exit;
    end;
    if Trim(APage) = '' then Result := ReadToc(B, Book.Name, AUnder, AErr)
    else Result := ReadPage(B, Book.Name, APage, AOffset, AMaxChars, AErr);
  finally
    LeaveCriticalSection(GLock);
  end;
end;

initialization
  InitCriticalSection(GLock);
  GCache := TObjectList.Create(True);

finalization
  GCache.Free;
  DoneCriticalSection(GLock);

end.

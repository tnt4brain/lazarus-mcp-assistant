{ Copyright (c) 2026, Sergei Pechenko. BSD 3-Clause License; see the LICENSE file. }
unit TMarkdown;

{ TTestMarkdown — McpMarkdown (ADR-024): the HTML it emits for each construct, and what it
  does with hostile input.  Pure string code. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, McpMarkdown;

type
  TTestMarkdown = class(TTestCase)
  private
    function H(const AMd: string; AImages: TStrings = nil): string;
    procedure Has(const AHtml, ANeedle: string);
    procedure HasNot(const AHtml, ANeedle: string);
  published
    procedure TestEmpty;
    procedure TestHeadings;
    procedure TestHeadingClosingHashes;
    procedure TestParagraphsAndBreaks;
    procedure TestEmphasis;
    procedure TestUnderscoreInWord;
    procedure TestInlineCode;
    procedure TestFence;
    procedure TestFenceUnterminated;
    procedure TestIndentedCode;
    procedure TestList;
    procedure TestOrderedListStart;
    procedure TestNestedList;
    procedure TestListItemWithFence;
    procedure TestQuote;
    procedure TestTable;
    procedure TestTableAlign;
    procedure TestHr;
    procedure TestLinkHttp;
    procedure TestLinkJavascript;
    procedure TestAutolink;
    procedure TestRawHtmlEscaped;
    procedure TestImageLocal;
    procedure TestImageDriveLetter;
    procedure TestImageHttp;
    procedure TestImageUnc;
    procedure TestImageOtherScheme;
    procedure TestImageDataUri;
    procedure TestImageDataUriBad;
    procedure TestImageDataUriWithoutList;
    procedure TestImageLiteralMcpImg;
    procedure TestImageLimit;
    procedure TestDeepNesting;
    procedure TestHugeLine;
    procedure TestControlCharacters;
    procedure TestScheme;
    procedure TestTextSize;
    procedure TestTaskList;
    procedure TestSetextHeading;
    procedure TestReferenceLinks;
    procedure TestLineBreakTag;
    procedure TestAlert;
    procedure TestMultilineQuote;
    procedure TestEntities;
    procedure TestLinkTitle;
    procedure TestReferenceImage;
    procedure TestBareUrl;
    procedure TestPairedTags;
    procedure TestFootnotes;
    procedure TestDescriptionList;
    procedure TestInlineDiff;
    procedure TestFrontMatter;
    procedure TestToc;
    procedure TestHeadingAnchors;
    procedure TestComments;
    procedure TestDetails;
    procedure TestDetailsToggle;
    procedure TestFileLinks;
    procedure TestHeadingScale;
    procedure TestImageSize;
    procedure TestEmoji;
    procedure TestPalette;
    procedure TestNewSyntaxIsLinear;
  end;

  TTestMarkdownHighlight = class(TTestCase)
  private
    FSaved : TMdHighlightFunc;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestRunsBecomeFont;
    procedure TestTextIsEscaped;
    procedure TestBoldItalicAndBadColour;
    procedure TestBadRunsAreSkipped;
    procedure TestUnknownLanguageStaysPlain;
    procedure TestFailingHookStaysPlain;
    procedure TestLanguageSpellings;
    procedure TestBigBlockStaysPlain;
  end;

  TTestImageInfo = class(TTestCase)
  published
    procedure TestPng;
    procedure TestGif;
    procedure TestBmp;
    procedure TestJpeg;
    procedure TestJpegWithoutFrame;
    procedure TestNotPictures;
    procedure TestDeclaredKind;
    procedure TestTooManyPixels;
    procedure TestImpossibleSizes;
  end;

implementation

uses
  McpImageInfo;

function Be32(V: LongWord): string;
begin
  Result := Chr(V shr 24) + Chr((V shr 16) and 255) + Chr((V shr 8) and 255) + Chr(V and 255);
end;

function Le16(V: Integer): string;
begin
  Result := Chr(V and 255) + Chr((V shr 8) and 255);
end;

function Le32(V: LongWord): string;
begin
  Result := Chr(V and 255) + Chr((V shr 8) and 255) + Chr((V shr 16) and 255) + Chr(V shr 24);
end;

function PngOf(W, H: LongWord): string;
begin
  Result := #$89'PNG'#13#10#26#10 + Be32(13) + 'IHDR' + Be32(W) + Be32(H) + #8#6#0#0#0;
end;

function JpegOf(W, H: Integer): string;
begin
  { SOI, an APP0 segment of 16 bytes, then SOF0: length 17, precision, height, width }
  Result := #$FF#$D8 + #$FF#$E0 + #0#16 + StringOfChar('J', 14) +
            #$FF#$C0 + #0#17#8 + Chr(H shr 8) + Chr(H and 255) + Chr(W shr 8) + Chr(W and 255) +
            #3#1#$22#0#2#$11#1#3#$11#1;
end;

function TTestMarkdown.H(const AMd: string; AImages: TStrings): string;
var
  C : TMarkdownHtml;
begin
  C := TMarkdownHtml.Create;
  try
    Result := C.ToHtml(AMd, AImages);
  finally
    C.Free;
  end;
end;

procedure TTestMarkdown.Has(const AHtml, ANeedle: string);
begin
  AssertTrue('expected "' + ANeedle + '" in: ' + AHtml, Pos(ANeedle, AHtml) > 0);
end;

procedure TTestMarkdown.HasNot(const AHtml, ANeedle: string);
begin
  AssertTrue('did not expect "' + ANeedle + '" in: ' + AHtml, Pos(ANeedle, AHtml) = 0);
end;

procedure TTestMarkdown.TestEmpty;
var
  R : string;
begin
  R := H('');
  Has(R, '<body>' + #10 + '</body></html>');
  Has(R, '<style');                    { the margins }
end;

procedure TTestMarkdown.TestHeadings;
var
  R : string;
begin
  R := H('# One' + #10 + '### Three' + #10 + '####### seven');
  Has(R, '<h1>One</h1>');
  Has(R, '<h3>Three</h3>');
  HasNot(R, '<h7>');
  Has(R, '<p>####### seven</p>');
  Has(H('#nospace'), '<p>#nospace</p>');
end;

procedure TTestMarkdown.TestHeadingClosingHashes;
begin
  Has(H('## Title ##'), '<h2>Title</h2>');
  Has(H('## C#'), '<h2>C#</h2>');
end;

procedure TTestMarkdown.TestParagraphsAndBreaks;
var
  R : string;
begin
  R := H('one' + #10 + 'two' + #10#10 + 'three');
  Has(R, '<p>one two</p>');
  Has(R, '<p>three</p>');
  Has(H('a  ' + #10 + 'b'), '<p>a<br>b</p>');
  Has(H('a\' + #10 + 'b'), '<p>a<br>b</p>');
  Has(H('a' + #13#10 + 'b'), '<p>a b</p>');
end;

procedure TTestMarkdown.TestEmphasis;
var
  R : string;
begin
  R := H('**bold** *em* _em2_ ~~gone~~ ***both***');
  Has(R, '<strong>bold</strong>');
  Has(R, '<em>em</em>');
  Has(R, '<em>em2</em>');
  Has(R, '<del>gone</del>');
  Has(R, '<strong><em>both</em></strong>');
  Has(H('x ___both___ y'), '<strong><em>both</em></strong>');
  Has(H('***open'), '***open');
  Has(H('a * b * c'), 'a * b * c');
  Has(H('**open'), '**open');
  Has(H('\*not\*'), '*not*');
end;

procedure TTestMarkdown.TestUnderscoreInWord;
begin
  Has(H('snake_case_name'), 'snake_case_name');
  HasNot(H('snake_case_name'), '<em>');
end;

procedure TTestMarkdown.TestInlineCode;
var
  R : string;
begin
  R := H('use `a<b` and ``x ` y``');
  Has(R, '<tt>a&lt;b</tt>');
  Has(R, '<tt>x&nbsp;`&nbsp;y</tt>');
  Has(H('lone ` tick'), 'lone ` tick');
  HasNot(H('`**x**`'), '<strong>');
end;

procedure TTestMarkdown.TestFence;
var
  R : string;
begin
  R := H('```pascal' + #10 + 'if a < b then' + #10 + '  x := 1;' + #10#10 + 'end;' + #10 + '```' + #10 + 'after');
  Has(R, 'bgcolor="#F8F9FA"');
  Has(R, '<tt>if&nbsp;a&nbsp;&lt;&nbsp;b&nbsp;then</tt><br>');
  Has(R, '<tt>&nbsp;&nbsp;x&nbsp;:=&nbsp;1;</tt><br>');
  Has(R, '<tt>&nbsp;</tt><br>');
  Has(R, '<p>after</p>');
  HasNot(R, '<pre>');
  HasNot(R, '```');
end;

procedure TTestMarkdown.TestFenceUnterminated;
var
  R : string;
begin
  R := H('~~~' + #10 + 'a' + #10 + 'b');
  Has(R, '<tt>a</tt><br>');
  Has(R, '<tt>b</tt><br>');
end;

procedure TTestMarkdown.TestIndentedCode;
var
  R : string;
begin
  R := H('text' + #10#10 + '    code <x>' + #10 + '    more');
  Has(R, '<tt>code&nbsp;&lt;x&gt;</tt>');
  Has(R, '<tt>more</tt>');
end;

procedure TTestMarkdown.TestList;
var
  R : string;
begin
  R := H('- a' + #10 + '- b' + #10 + '* c');
  Has(R, '<ul><li>a' + #10 + '</li><li>b' + #10 + '</li>');
  AssertEquals('two lists are one: markers differ only in char', 1, Length(R) - Length(StringReplace(R, '<ul>', '', [rfReplaceAll])) - 3);
end;

procedure TTestMarkdown.TestOrderedListStart;
begin
  Has(H('1. a' + #10 + '2. b'), '<ol><li>a');
  Has(H('3. a' + #10 + '4. b'), '<ol start="3">');
  { a number in the middle of a paragraph does not start a list }
  Has(H('in the year' + #10 + '2020. was it'), '<p>in the year 2020. was it</p>');
end;

procedure TTestMarkdown.TestNestedList;
var
  R : string;
begin
  R := H('- a' + #10 + '  - b' + #10 + '    - c' + #10 + '- d');
  Has(R, '<li>a' + #10 + '<ul><li>b' + #10 + '<ul><li>c');
  Has(R, '<li>d');
  R := H('1. a' + #10 + '   - b' + #10 + '2. c');
  Has(R, '<ol><li>a' + #10 + '<ul><li>b');
  Has(R, '<li>c');
end;

procedure TTestMarkdown.TestListItemWithFence;
var
  R : string;
begin
  R := H('- step' + #10 + '  ```' + #10 + '  run it' + #10 + '  ```' + #10 + '- next');
  Has(R, '<tt>run&nbsp;it</tt>');
  Has(R, '<li>next');
end;

procedure TTestMarkdown.TestQuote;
var
  R : string;
begin
  R := H('> quoted **text**' + #10 + '> - item' + #10 + 'lazy');
  Has(R, '<td width="5" bgcolor="#DEE2E6">');     { the stripe }
  Has(R, '<strong>text</strong>');
  Has(R, '<ul><li>item');
  Has(R, 'lazy');
  HasNot(R, '<blockquote');
end;

procedure TTestMarkdown.TestTable;
var
  R : string;
begin
  R := H('| a | b |' + #10 + '|---|---|' + #10 + '| 1 | `x|y` |' + #10 + '| 2 |' + #10 + 'after');
  Has(R, '<table class="md" border="1"');
  Has(R, '<th bgcolor="#F8F9FA">a</th><th bgcolor="#F8F9FA">b</th>');
  Has(R, '<td bgcolor="#FFFFFF">1</td>');
  Has(R, '<td bgcolor="#FFFFFF">2</td><td bgcolor="#FFFFFF">&nbsp;</td>');
  Has(R, '<p>after</p>');
  { an escaped pipe stays inside the cell }
  Has(H('| a |' + #10 + '|---|' + #10 + '| x \| y |'), '>x | y</td>');
end;

procedure TTestMarkdown.TestTableAlign;
var
  R : string;
begin
  R := H('a | b | c' + #10 + ':-- | :-: | --:' + #10 + '1 | 2 | 3');
  Has(R, '<th align="left" bgcolor="#F8F9FA">a</th>');
  Has(R, '<th align="center" bgcolor="#F8F9FA">b</th>');
  Has(R, '<th align="right" bgcolor="#F8F9FA">c</th>');
  Has(R, '<td align="right" bgcolor="#FFFFFF">3</td>');
end;

procedure TTestMarkdown.TestHr;
begin
  Has(H('a' + #10#10 + '---' + #10#10 + 'b'), '<hr>');
  Has(H('* * *'), '<hr>');
  HasNot(H('* * *'), '<ul>');
end;

procedure TTestMarkdown.TestLinkHttp;
var
  R : string;
begin
  R := H('see [the *docs*](https://example.com/a?b=1&c=2) now');
  Has(R, '<a href="https://example.com/a?b=1&amp;c=2">the <em>docs</em></a>');
  Has(H('[x](http://a.b "title")'), '<a href="http://a.b" title="title">x</a>');
  Has(H('[x](<https://a.b/c d>)'), 'x');
end;

procedure TTestMarkdown.TestLinkJavascript;
var
  R : string;
begin
  R := H('[click](javascript:alert(1)) [f](file:///C:/x) [m](mailto:a@b.c) [r](rel/path.md)');
  HasNot(R, '<a ');
  HasNot(R, 'href');
  Has(R, 'click');
  Has(H('[x](JaVaScRiPt:alert(1))'), 'x');
  HasNot(H('[x](JaVaScRiPt:alert(1))'), '<a ');
  { a control character ends the URL and never reaches the output }
  R := H('[x](http://a.b/' + #7 + 'c)');
  HasNot(R, #7);
  Has(R, 'href="http://a.b/"');
end;

procedure TTestMarkdown.TestAutolink;
begin
  Has(H('<https://example.com/x>'), '<a href="https://example.com/x">https://example.com/x</a>');
  HasNot(H('<javascript:alert(1)>'), '<a ');
  Has(H('<javascript:alert(1)>'), '&lt;javascript');
end;

procedure TTestMarkdown.TestRawHtmlEscaped;
var
  R : string;
begin
  R := H('<script>alert(1)</script> <img src=x onerror=y> & "q"');
  HasNot(R, '<script');
  HasNot(R, '<img');
  Has(R, '&lt;script&gt;');
  Has(R, '&amp; &quot;q&quot;');
  R := H('```' + #10 + '</td></tr></table><script>' + #10 + '```');
  HasNot(R, '<script');
  Has(R, '&lt;/td&gt;');
end;

procedure TTestMarkdown.TestImageLocal;
begin
  Has(H('![a pic](shots/a.png)'), '<img src="shots/a.png" alt="a pic">');
  Has(H('![](a.png)'), 'alt="image"');
  Has(H('![x"y](a".png)'), 'alt="x&quot;y"');
end;

procedure TTestMarkdown.TestImageDriveLetter;
begin
  Has(H('![d](C:\temp\a.png)'), '<img src="C:\temp\a.png" alt="d">');
  Has(H('![d](d:/a b.png)'), '<img');
end;

procedure TTestMarkdown.TestImageHttp;
var
  R : string;
begin
  R := H('![logo](https://example.com/l.png)');
  HasNot(R, '<img');
  Has(R, '<a href="https://example.com/l.png">[logo]</a>');
end;

procedure TTestMarkdown.TestImageUnc;
begin
  HasNot(H('![x](\\host\share\a.png)'), '<img');
  HasNot(H('![x](//host/share/a.png)'), '<img');
  Has(H('![x](\\host\share\a.png)'), '[x]');
end;

procedure TTestMarkdown.TestImageOtherScheme;
var
  R : string;
begin
  R := H('![a](ftp://h/a.png) ![b](file:///C:/a.png) ![c](javascript:x)');
  HasNot(R, '<img');
  HasNot(R, '<a ');
  Has(R, '[a] [b] [c]');
end;

procedure TTestMarkdown.TestImageDataUri;
var
  L : TStringList;
  R : string;
begin
  L := TStringList.Create;
  try
    R := H('x ![p](data:image/png;base64,iVBORw0KGgo=) y ![q](DATA:image/JPEG;base64,/9j/4AAQ)', L);
    AssertEquals(2, L.Count);
    AssertEquals('png:iVBORw0KGgo=', L[0]);
    AssertEquals('jpeg:/9j/4AAQ', L[1]);
    Has(R, '<img src="mcp-img:0" alt="p">');
    Has(R, '<img src="mcp-img:1" alt="q">');
    HasNot(R, 'iVBOR');
    { a second conversion starts the list again }
    H('![p](data:image/gif;base64,R0lGODlh)', L);
    AssertEquals(1, L.Count);
    AssertEquals('gif:R0lGODlh', L[0]);
  finally
    L.Free;
  end;
end;

procedure TTestMarkdown.TestImageDataUriBad;
var
  L : TStringList;
  R : string;
begin
  L := TStringList.Create;
  try
    R := H('![a](data:image/svg+xml;base64,PHN2Zz4=) ![b](data:text/html;base64,PGI+) ' +
           '![c](data:image/png;base64,) ![d](data:image/png;base64,ab"onerror=x) ' +
           '![e](data:image/png,raw) ![f](data:image/webp;base64,AAAA)', L);
    AssertEquals(0, L.Count);
    HasNot(R, '<img');
    Has(R, '[a] [b] [c] [d] [e] [f]');
  finally
    L.Free;
  end;
end;

procedure TTestMarkdown.TestImageDataUriWithoutList;
var
  R : string;
begin
  R := H('![p](data:image/png;base64,iVBORw0KGgo=)');
  HasNot(R, '<img');
  Has(R, '[p]');
end;

procedure TTestMarkdown.TestImageLiteralMcpImg;
var
  L : TStringList;
  R : string;
begin
  L := TStringList.Create;
  try
    R := H('![sneaky](mcp-img:0)', L);
    HasNot(R, '<img');
    Has(R, '[sneaky]');
  finally
    L.Free;
  end;
end;

procedure TTestMarkdown.TestImageLimit;
var
  L : TStringList;
  Md, R : string;
  I : Integer;
begin
  L := TStringList.Create;
  try
    Md := '';
    for I := 1 to MD_MAX_IMAGES + 5 do
      Md := Md + '![i](data:image/png;base64,AAAA) ';
    R := H(Md, L);
    AssertEquals(MD_MAX_IMAGES, L.Count);
    Has(R, 'mcp-img:' + IntToStr(MD_MAX_IMAGES - 1));
    HasNot(R, 'mcp-img:' + IntToStr(MD_MAX_IMAGES) + '"');
  finally
    L.Free;
  end;
end;

procedure TTestMarkdown.TestDeepNesting;
var
  Md, R : string;
  I : Integer;
begin
  Md := '';
  for I := 1 to 500 do Md := Md + '>';
  R := H(Md + ' deep');
  Has(R, 'deep');
  Md := '';
  for I := 1 to 300 do Md := Md + StringOfChar(' ', I * 2) + '- x' + #10;
  R := H(Md);
  Has(R, 'x');
  Md := '';
  for I := 1 to 300 do Md := Md + '*a ';
  Md := Md + 'z';
  R := H(Md);
  Has(R, 'z');
  Md := '';
  for I := 1 to 300 do Md := Md + '[';
  R := H(Md + 'x' + StringOfChar(']', 300) + '(http://a.b)');
  Has(R, 'x');
end;

procedure TTestMarkdown.TestHugeLine;
var
  Md, R : string;
begin
  Md := StringOfChar('a', 256 * 1024);
  R := H(Md);
  AssertTrue(Length(R) > 256 * 1024);
  { many short lines and many emphasis marks stay linear enough to finish }
  Md := StringOfChar('*', 20000) + 'x';
  R := H(Md);
  Has(R, 'x');
end;

procedure TTestMarkdown.TestControlCharacters;
var
  R : string;
begin
  R := H('a' + #0 + 'b' + #1 + 'c' + #9 + 'd');
  HasNot(R, #0);
  HasNot(R, #1);
  Has(R, 'a b');                       { NUL becomes a space }
  Has(R, 'bc');                        { the private break marker is dropped }
  Has(H('x' + #1 + 'y'), 'xy');
  AssertEquals(0, Pos(#1, H('line' + #1 + '  ' + #10 + 'next')));
end;

procedure TTestMarkdown.TestScheme;
begin
  AssertEquals('', MdUrlScheme('a.png'));
  AssertEquals('', MdUrlScheme('C:\x\a.png'));
  AssertEquals('', MdUrlScheme('c:/a.png'));
  AssertEquals('', MdUrlScheme('./a:b.png'));
  AssertEquals('http', MdUrlScheme('HTTP://x'));
  AssertEquals('mcp-img', MdUrlScheme('mcp-img:0'));
  AssertEquals('data', MdUrlScheme('data:image/png;base64,AA'));
  AssertEquals('javascript', MdUrlScheme('javascript:alert(1)'));
end;

procedure TTestMarkdown.TestTextSize;
var
  Pic : string;
begin
  AssertEquals(0, MdTextSize(''));
  AssertEquals(5, MdTextSize('hello'));
  Pic := StringOfChar('A', 5000);
  { the payload does not count, the rest of the line does }
  AssertEquals(Length('![p](data:image/png;base64,') + Length(') text'),
    MdTextSize('![p](data:image/png;base64,' + Pic + ') text'));
  { not an image URI: counted in full }
  AssertEquals(Length('data:text/plain;base64,' + Pic), MdTextSize('data:text/plain;base64,' + Pic));
  { no payload }
  AssertEquals(Length('x data:image/png;base64,'), MdTextSize('x data:image/png;base64,'));
  { two pictures }
  AssertEquals(2 * Length('![p](data:image/gif;base64,)'),
    MdTextSize('![p](data:image/gif;base64,' + Pic + ')![p](data:image/gif;base64,' + Pic + ')'));
end;

procedure TTestMarkdown.TestTaskList;
var
  R : string;
begin
  R := H('- [ ] open' + #10 + '- [x] done' + #10 + '- [X] big' + #10 + '- [y] other');
  Has(R, '<li>' + #$E2#$98#$90 + ' open');
  Has(R, '<li>' + #$E2#$98#$91 + ' done');
  Has(R, '<li>' + #$E2#$98#$91 + ' big');
  Has(R, '<li>[y] other');
end;

procedure TTestMarkdown.TestSetextHeading;
var
  R : string;
begin
  R := H('Title' + #10 + '=====' + #10#10 + 'Sub' + #10 + '---' + #10#10 + 'text');
  Has(R, '<h1>Title</h1>');
  Has(R, '<h2>Sub</h2>');
  Has(R, '<p>text</p>');
  HasNot(R, '<hr>');
  { more than one line }
  Has(H('a **b**' + #10 + 'c' + #10 + '==='), '<h1>a <strong>b</strong> c</h1>');
  { a rule after a blank line is still a rule }
  Has(H('a' + #10#10 + '---'), '<hr>');
end;

procedure TTestMarkdown.TestReferenceLinks;
var
  R : string;
begin
  R := H('see [docs][d], [d] and [x][] now' + #10#10 + '[d]: https://example.com "t"' + #10 +
         '[X]: <http://a.b>');
  Has(R, '<a href="https://example.com" title="t">docs</a>');
  Has(R, '<a href="https://example.com" title="t">d</a>');
  Has(R, '<a href="http://a.b">x</a>');
  HasNot(R, ']:');
  { an undefined label stays text }
  Has(H('[nope] and [a][b]'), '[nope] and [a][b]');
  { definitions inside a fence are code }
  Has(H('```' + #10 + '[a]: http://x' + #10 + '```'), '[a]:');
  { only http(s) is a live link, as for inline links }
  R := H('[t][j]' + #10#10 + '[j]: javascript:alert(1)');
  HasNot(R, '<a href');
  Has(R, 't');
  { a sentence that starts with a bracket is not a definition }
  Has(H('[1]: see below'), '[1]: see below');
end;

procedure TTestMarkdown.TestLineBreakTag;
begin
  Has(H('a<br>b'), 'a<br>b');
  Has(H('a<BR/>b'), 'a<br>b');
  Has(H('a<br />b'), 'a<br>b');
  Has(H('| a |' + #10 + '|---|' + #10 + '| x<br>y |'), '>x<br>y</td>');
  HasNot(H('a<br>b'), '&lt;br');
  { other tags stay escaped }
  Has(H('<b>x</b>'), '&lt;b&gt;');
end;

procedure TTestMarkdown.TestAlert;
var
  R : string;
begin
  R := H('> [!note]' + #10 + '> hello');
  Has(R, '<td width="5" bgcolor="#0D6EFD">');
  Has(R, '<strong><font color="#0D6EFD">Note</font></strong>');
  Has(R, 'hello');
  HasNot(R, '[!note]');
  R := H('> [!warning] Careful now' + #10 + '> x');
  Has(R, '#FD7E14');
  Has(R, 'Careful now');
  { an unknown kind is an ordinary quote }
  R := H('> [!bogus]' + #10 + '> x');
  Has(R, '<td width="5" bgcolor="#DEE2E6">');
  Has(R, '[!bogus]');
end;

procedure TTestMarkdown.TestMultilineQuote;
var
  R : string;
begin
  R := H('>>>' + #10 + 'line one' + #10#10 + 'line two' + #10 + '>>>' + #10 + 'after');
  Has(R, '<td width="5" bgcolor="#DEE2E6">');
  Has(R, 'line one');
  Has(R, 'line two');
  Has(R, '<p>after</p>');
  { not closed: up to the end }
  Has(H('>>>' + #10 + 'open'), 'open');
  HasNot(H('>>>' + #10 + 'open'), '&gt;');
end;

procedure TTestMarkdown.TestEntities;
begin
  Has(H('a &amp; b'), 'a &amp; b');
  Has(H('&copy; &#35; &#x41; &mdash;'), #$C2#$A9' # A '#$E2#$80#$94);
  { a decoded "<" is text, never a tag; and no markup from "&#42;" }
  Has(H('&lt;script&gt;'), '&lt;script&gt;');
  HasNot(H('&#42;a&#42;'), '<em>');
  { unknown, controls and a missing semicolon stay as typed }
  Has(H('&bogus; &#0; &#1; &copy'), '&amp;bogus; &amp;#0; &amp;#1; &amp;copy');
  { inside code nothing is decoded }
  Has(H('`&amp;`'), '&amp;amp;');
end;

procedure TTestMarkdown.TestLinkTitle;
begin
  Has(H('[x](http://a.b "the title")'), '<a href="http://a.b" title="the title">x</a>');
  Has(H('[x](http://a.b ''t'')'), 'title="t"');
  Has(H('[r]' + #10#10 + '[r]: http://a.b (hint)'), 'title="hint"');
  HasNot(H('[x](http://a.b)'), 'title=');
end;

procedure TTestMarkdown.TestReferenceImage;
begin
  Has(H('![pic][p]' + #10#10 + '[p]: images/a.png'), '<img src="images/a.png" alt="pic">');
end;

procedure TTestMarkdown.TestBareUrl;
begin
  Has(H('go to https://example.com/a_b?x=1&y=2.'), '<a href="https://example.com/a_b?x=1&amp;y=2">');
  { trailing dot and a closing parenthesis are not part of it }
  Has(H('(see http://a.b/c).'), '<a href="http://a.b/c">http://a.b/c</a>).');
  Has(H('http://a.b/x_(y)'), '<a href="http://a.b/x_(y)">');
  Has(H('**https://a.b**'), '<strong><a href="https://a.b">');
  { not in a word, not inside a link, not other schemes }
  HasNot(H('xhttp://a.b'), '<a ');
  Has(H('[see http://a.b](http://c.d)'), '<a href="http://c.d">see http://a.b</a>');
  HasNot(H('ftp://a.b/c'), '<a ');
  HasNot(H('http://'), '<a ');
end;

procedure TTestMarkdown.TestPairedTags;
begin
  Has(H('press <kbd>Ctrl</kbd>+<KBD>C</KBD>'), 'press <kbd>Ctrl</kbd>+<kbd>C</kbd>');
  Has(H('H<sub>2</sub>O and x<sup>2</sup>'), 'H<sub>2</sub>O and x<sup>2</sup>');
  { a tag without its closing one stays text }
  Has(H('a <sub>b'), 'a &lt;sub&gt;b');
  HasNot(H('a <sub>b'), '<sub>');
  { markup inside works; other tags stay escaped }
  Has(H('<kbd>**x**</kbd>'), '<kbd><strong>x</strong></kbd>');
  Has(H('<kbd><b>x</b></kbd>'), '<kbd>&lt;b&gt;x&lt;/b&gt;</kbd>');
end;

procedure TTestMarkdown.TestFootnotes;
var
  R : string;
begin
  R := H('One[^a] and two[^b] and one again[^a].' + #10#10 + '[^a]: First *note*.' + #10 +
         '[^b]: Second.');
  Has(R, 'One<sup>1</sup> and two<sup>2</sup> and one again<sup>1</sup>.');
  Has(R, '<hr><ol><li>First <em>note</em>.</li><li>Second.</li></ol>');
  HasNot(R, '[^a]:');
  { an undefined one stays text; an unused definition shows nothing }
  Has(H('x[^zz]'), 'x[^zz]');
  HasNot(H('[^a]: unused'), '<ol>');
  { a note that cites itself ends }
  Has(H('x[^a]' + #10#10 + '[^a]: me[^a]'), '<li>me<sup>1</sup></li>');
end;

procedure TTestMarkdown.TestDescriptionList;
var
  R : string;
begin
  R := H('Term' + #10 + ': first' + #10 + ': second' + #10#10 + 'Other' + #10 + ': third' +
         #10#10 + 'after');
  Has(R, '<dl><dt><strong>Term</strong></dt><dd>first</dd><dd>second</dd>');
  Has(R, '<dt><strong>Other</strong></dt><dd>third</dd></dl>');
  Has(R, '<p>after</p>');
  { a lone ": x" line is a paragraph }
  HasNot(H(': x'), '<dl>');
end;

procedure TTestMarkdown.TestInlineDiff;
begin
  Has(H('a {+ added +} b'), 'a <font color="#198754"><u>added</u></font> b');
  Has(H('a [- gone -] b'), 'a <font color="#DC3545"><del>gone</del></font> b');
  { not closed: text }
  Has(H('a {+ x'), 'a {+ x');
  { a task box is not a diff }
  Has(H('[+]'), '[+]');
end;

procedure TTestMarkdown.TestToc;
var
  R : string;
begin
  R := H('[[_TOC_]]' + #10#10 + '# One' + #10#10 + '## Two *a*' + #10#10 + '## Three' + #10#10 +
         '#### Deep' + #10#10 + '# Four' + #10#10 + 'Five' + #10 + '---');
  Has(R, '<ul><li><a href="#one">One</a><ul><li><a href="#two-a">Two <em>a</em></a></li>' +
         '<li><a href="#three">Three</a><ul><li><a href="#deep">Deep</a></li></ul></li></ul></li>' +
         '<li><a href="#four">Four</a><ul><li><a href="#five">Five</a></li></ul></li></ul>');
  { the headings carry the ids the list points at }
  Has(R, '<h1 id="one">One</h1>');
  Has(R, '<h2 id="two-a">Two <em>a</em></h2>');
  Has(R, '<h2 id="five">Five</h2>');
  { [TOC] works too, in any case; with no headings there is nothing }
  Has(H('[toc]' + #10#10 + '# A'), '<ul><li><a href="#a">A</a></li></ul>');
  HasNot(H('[TOC]'), '<ul>');
  { the marker never reaches the page, also when typed into the text }
  HasNot(R, #3);
  HasNot(H('a' + #3 + 'b' + #10#10 + '# A'), #3);
  { two of them list the same headings; a heading in a quote is not listed }
  R := H('[TOC]' + #10#10 + '[[_TOC_]]' + #10#10 + '# A' + #10#10 + '> # Q');
  AssertEquals(2, (Length(R) - Length(StringReplace(R, '<ul><li><a href="#a">A</a></li></ul>', '',
    [rfReplaceAll]))) div Length('<ul><li><a href="#a">A</a></li></ul>'));
  { in a code block it is code }
  Has(H('```' + #10 + '[TOC]' + #10 + '```' + #10#10 + '# A'), '<tt>[TOC]</tt>');
  { a link inside a heading is not repeated inside the entry }
  Has(H('[TOC]' + #10#10 + '# See [x](http://a.b)'),
    '<li><a href="#see-x">See x</a></li>');
end;

procedure TTestMarkdown.TestHeadingAnchors;
var
  R : string;
begin
  R := H('[go](#my-head) and [no](#a%20b)' + #10#10 + '# My Head!' + #10#10 + '# A' + #10#10 + '# A');
  Has(R, '<a href="#my-head">go</a>');
  Has(R, '<h1 id="my-head">My Head!</h1>');
  Has(R, '<h1 id="a">A</h1>');
  Has(R, '<h1 id="a-1">A</h1>');
  { a reference link may point at one too }
  Has(H('[x][h]' + #10#10 + '[h]: #t' + #10#10 + '# T'), '<a href="#t">x</a>');
  { nobody points at them: no ids }
  HasNot(H('# A'), ' id=');
  { a bad one is text }
  HasNot(H('[x](#a"b)'), '<a href="#a');
  { non-ASCII text keeps its letters }
  Has(H('[TOC]' + #10#10 + '# Привет мир'), 'id="Привет-мир"');
end;

procedure TTestMarkdown.TestDetails;
var
  R : string;
begin
  { shut unless the tag says "open": only the title, as a link }
  R := H('before' + #10 + '<details>' + #10 + '<summary>The **title**</summary>' + #10#10 +
         'Body *text*.' + #10#10 + '</details>' + #10 + 'after');
  Has(R, '<a href="mcp-details:0"><strong>[+] The <strong>title</strong></strong></a>');
  HasNot(R, 'Body');
  HasNot(R, '&lt;details');
  HasNot(R, '&lt;summary');
  HasNot(R, '&lt;/details');
  Has(R, 'before');
  Has(R, 'after');
  { open: "[-]", the text behind a stripe }
  R := H('<details open>' + #10 + '<summary>The title</summary>' + #10#10 + 'Body *text*.' + #10#10 + '</details>');
  Has(R, '<a href="mcp-details:0"><strong>[-] The title</strong></a>');
  Has(R, '<p>Body <em>text</em>.</p>');
  Has(R, '<td width="5" bgcolor="#DEE2E6">');
  { everything on one line, with capitals }
  R := H('<DETAILS OPEN><Summary>One</Summary>text</DETAILS>');
  Has(R, '[-] One');
  Has(R, 'text');
  HasNot(R, '&lt;');
  { no summary: a title is made up }
  Has(H('<details>' + #10#10 + 'x' + #10#10 + '</details>'), '[+] Details');
  { nested, both open }
  R := H('<details open><summary>Outer</summary>' + #10#10 + '<details open><summary>Inner</summary>' +
         #10#10 + 'deep' + #10#10 + '</details>' + #10#10 + 'tail' + #10#10 + '</details>' + #10#10 + 'out');
  Has(R, 'mcp-details:0');
  Has(R, 'mcp-details:1');
  Has(R, 'deep');
  Has(R, 'tail');
  HasNot(R, '&lt;');
  Has(R, '<p>out</p>');
  { not closed: up to the end }
  R := H('<details open><summary>Open</summary>' + #10#10 + 'rest');
  Has(R, 'rest');
  HasNot(R, '&lt;');
  { a closing tag inside fenced code does not close the block }
  R := H('<details open><summary>S</summary>' + #10#10 + '```' + #10 + '</details>' + #10 + '```' + #10#10 +
         'still in' + #10#10 + '</details>');
  Has(R, 'still in');
  { the text is untrusted: raw HTML in the title stays escaped }
  R := H('<details><summary><img src=x onerror=y></summary>' + #10#10 + 'b' + #10#10 + '</details>');
  HasNot(R, '<img');
  { a link in the title is not a second link inside the first }
  R := H('<details><summary>[x](http://a.b/)</summary>' + #10#10 + 'b' + #10#10 + '</details>');
  HasNot(R, 'http://a.b');
  { a tag that only starts like it is plain text }
  Has(H('<detailsx>'), '&lt;detailsx&gt;');
end;

procedure TTestMarkdown.TestDetailsToggle;
var
  C : TMarkdownHtml;
  T : TStringList;
  Md, R : string;
begin
  Md := '<details><summary>A</summary>' + #10#10 + 'inside A' + #10#10 +
        '<details><summary>B</summary>' + #10#10 + 'inside B' + #10#10 + '</details>' + #10#10 +
        '</details>' + #10#10 + '<details open><summary>C</summary>' + #10#10 + 'inside C' + #10#10 + '</details>';
  T := TStringList.Create;
  C := TMarkdownHtml.Create;
  try
    C.Toggled := T;
    { A is shut, C is open; C is number 2 although B is inside the shut A }
    R := C.ToHtml(Md);
    Has(R, '[+] A');
    HasNot(R, 'inside A');
    Has(R, 'href="mcp-details:2"><strong>[-] C');
    Has(R, 'inside C');
    { a click on A opens it: B is shut, C keeps its number }
    T.Add('0');
    R := C.ToHtml(Md);
    Has(R, '[-] A');
    Has(R, 'inside A');
    Has(R, 'href="mcp-details:1"><strong>[+] B');
    HasNot(R, 'inside B');
    Has(R, 'href="mcp-details:2"><strong>[-] C');
    { a click on C shuts it }
    T.Add('2');
    R := C.ToHtml(Md);
    Has(R, '[+] C');
    HasNot(R, 'inside C');
  finally
    C.Free;
    T.Free;
  end;
end;

procedure TTestMarkdown.TestHeadingScale;
var
  C : TMarkdownHtml;
  R : string;
begin
  { by default IPro's own heading sizes: no font-size rule }
  HasNot(H('# T'), 'font-size');
  C := TMarkdownHtml.Create;
  try
    C.HeadingScale := 100;
    HasNot(C.ToHtml('# T'), 'font-size');
    C.HeadingScale := 150;
    R := C.ToHtml('# T');
    Has(R, 'h1{font-size:36pt}');
    Has(R, 'h4{font-size:18pt}');
    Has(R, 'h6{font-size:12pt}');
    C.HeadingScale := 50;
    Has(C.ToHtml('# T'), 'h2{font-size:9pt}');
  finally
    C.Free;
  end;
end;

procedure TTestMarkdown.TestFileLinks;
var
  C : TMarkdownHtml;
  R : string;
begin
  { text an assistant sends: a relative link stays plain text }
  R := H('[a](docs/a.md)');
  HasNot(R, '<a ');
  Has(R, 'a');
  { text of a file: a relative link to a Markdown file is a link }
  C := TMarkdownHtml.Create;
  try
    C.FileLinks := True;
    R := C.ToHtml('[a](docs/a.md) [b](../b.MD#part) [c](x/y.markdown) [d](docs/a%20b.md)');
    Has(R, '<a href="docs/a.md">a</a>');
    Has(R, '<a href="../b.MD#part">b</a>');
    Has(R, '<a href="x/y.markdown">c</a>');
    Has(R, '<a href="docs/a%20b.md">d</a>');
    { not Markdown, absolute, a drive, a UNC name, a space, a URL scheme: text }
    R := C.ToHtml('[1](LICENSE) [2](docs/t.txt) [3](/etc/x.md) [4](C:/x.md) [5](\\host\s\x.md) ' +
                  '[6](a b.md) [7](file:///x.md) [8](javascript:x.md) [9](.md)');
    HasNot(R, '<a ');
    Has(R, '1');
    Has(R, '9');
    { the other links are as before }
    R := C.ToHtml('[h](http://a.b/) [s](#sec)');
    Has(R, 'href="http://a.b/"');
    Has(R, 'href="#sec"');
  finally
    C.Free;
  end;
end;

procedure TTestMarkdown.TestComments;
var
  R : string;
begin
  Has(H('a <!-- hidden --> b'), '<p>a  b</p>');
  HasNot(H('a <!-- hidden --> b'), 'hidden');
  { over several lines, and two on one line }
  R := H('before' + #10#10 + '<!--' + #10 + 'secret' + #10 + '-->' + #10#10 + 'after <!-- x --> and <!-- y -->.');
  HasNot(R, 'secret');
  Has(R, '<p>before</p>');
  Has(R, '<p>after  and .</p>');
  { not closed: to the end }
  R := H('a' + #10#10 + '<!-- never' + #10 + 'closed');
  HasNot(R, 'closed');
  Has(R, '<p>a</p>');
  { in code it is code }
  Has(H('`<!-- x -->`'), '&lt;!--&nbsp;x&nbsp;--&gt;');
  Has(H('```' + #10 + '<!-- x -->' + #10 + '```'), '&lt;!--&nbsp;x&nbsp;--&gt;');
end;

procedure TTestMarkdown.TestImageSize;
begin
  Has(H('![a](p.png){width=50%}'), '<img src="p.png" alt="a" width="50%">');
  Has(H('![a](p.png){width=100px height=20}'), '<img src="p.png" alt="a" width="100" height="20">');
  Has(H('![a](p.png){.float-left}'), '<img src="p.png" alt="a">');
  HasNot(H('![a](p.png){.float-left}'), 'float-left');
  { not a size: stays text; odd values are refused }
  Has(H('![a](p.png){note}'), '{note}');
  Has(H('![a](p.png){width=abc}'), '{width=abc}');
  Has(H('![a](p.png){width=150%}'), '{width=150%}');
  Has(H('![a](p.png){width=0}'), '{width=0}');
  { a placeholder takes none }
  HasNot(H('![a](http://x.y/p.png){width=50%}'), 'width=');
end;

procedure TTestMarkdown.TestEmoji;
begin
  Has(H(':smile: and :+1:'), #$F0#$9F#$98#$84' and '#$F0#$9F#$91#$8D);
  { a variation selector goes after the symbol }
  Has(H(':warning:'), #$E2#$9A#$A0#$EF#$B8#$8F);
  { unknown names, times and a lone colon stay as typed }
  Has(H(':nosuchemoji: 12:30:45 a:b: :'), ':nosuchemoji: 12:30:45 a:b: :');
  Has(H('`:smile:`'), ':smile:');
  Has(H('[:tada: yes](http://a.b)'), #$F0#$9F#$8E#$89' yes</a>');
  { upper case is not a shortcode }
  Has(H(':SMILE:'), ':SMILE:');
end;

procedure TTestMarkdown.TestNewSyntaxIsLinear;
var
  I : Integer;
  S : string;
  T : QWord;
begin
  { many unclosed tags, brackets, entities and addresses on one line must not be quadratic }
  S := '';
  for I := 1 to 20000 do
    S := S + '<sub>[^a]{+ &amp; [x][y] [[[ [x](u http://a.b ![i](';
  T := GetTickCount64;
  H(S);
  AssertTrue('took ' + IntToStr(GetTickCount64 - T) + ' ms', GetTickCount64 - T < 3000);
end;

procedure TTestMarkdown.TestFrontMatter;
var
  R : string;
begin
  R := H('---' + #10 + 'title: A doc' + #10 + 'tags: [x]' + #10 + '---' + #10#10 + '# Head');
  Has(R, '<tt>title:&nbsp;A&nbsp;doc</tt>');
  Has(R, '<h1>Head</h1>');
  HasNot(R, '<hr>');
  { without a key it is a rule and text }
  Has(H('---' + #10 + 'plain' + #10 + '---'), '<hr>');
  { only at the very top }
  HasNot(H('text' + #10 + '---' + #10 + 'a: b' + #10 + '---'), '<tt>a:');
end;

procedure TTestImageInfo.TestPng;
var
  K : string;
  W, H : Integer;
begin
  AssertTrue(McpImageHeader(PngOf(160, 80), K, W, H));
  AssertEquals('png', K);
  AssertEquals(160, W);
  AssertEquals(80, H);
end;

procedure TTestImageInfo.TestGif;
var
  K : string;
  W, H : Integer;
begin
  AssertTrue(McpImageHeader('GIF89a' + Le16(300) + Le16(200) + #0#0#0, K, W, H));
  AssertEquals('gif', K);
  AssertEquals(300, W);
  AssertEquals(200, H);
end;

procedure TTestImageInfo.TestBmp;
var
  K : string;
  W, H : Integer;
  Hdr : string;
begin
  Hdr := 'BM' + Le32(100) + Le32(0) + Le32(54) + Le32(40) + Le32(64) + Le32(48) + #1#0#24#0;
  AssertTrue(McpImageHeader(Hdr, K, W, H));
  AssertEquals('bmp', K);
  AssertEquals(64, W);
  AssertEquals(48, H);
  { top-down: the height is negative }
  Hdr := 'BM' + Le32(100) + Le32(0) + Le32(54) + Le32(40) + Le32(64) + Le32(LongWord(-48)) + #1#0#24#0;
  AssertTrue(McpImageHeader(Hdr, K, W, H));
  AssertEquals(48, H);
end;

procedure TTestImageInfo.TestJpeg;
var
  K : string;
  W, H : Integer;
begin
  AssertTrue(McpImageHeader(JpegOf(640, 480), K, W, H));
  AssertEquals('jpeg', K);
  AssertEquals(640, W);
  AssertEquals(480, H);
end;

procedure TTestImageInfo.TestJpegWithoutFrame;
var
  K : string;
  W, H : Integer;
begin
  { cut off before the frame header, and a segment length that points nowhere }
  AssertFalse(McpImageHeader(#$FF#$D8#$FF#$E0#0#16 + StringOfChar('J', 14), K, W, H));
  AssertFalse(McpImageHeader(#$FF#$D8#$FF#$E0#0#1 + StringOfChar('J', 14), K, W, H));
  AssertFalse(McpImageHeader(#$FF#$D8 + StringOfChar('x', 20), K, W, H));
end;

procedure TTestImageInfo.TestNotPictures;
var
  K : string;
  W, H : Integer;
begin
  AssertFalse(McpImageHeader('', K, W, H));
  AssertFalse(McpImageHeader('<svg xmlns="http://www.w3.org/2000/svg"/>', K, W, H));
  AssertFalse(McpImageHeader('MZ' + StringOfChar(#0, 40), K, W, H));
  AssertFalse(McpImageHeader(#$89'PNG'#13#10#26#10, K, W, H));
  { a PNG signature without an IHDR chunk }
  AssertFalse(McpImageHeader(#$89'PNG'#13#10#26#10 + Be32(13) + 'IDAT' + Be32(1) + Be32(1), K, W, H));
end;

procedure TTestImageInfo.TestDeclaredKind;
var
  K, Why : string;
begin
  AssertTrue(McpImageAcceptable(PngOf(10, 10), 'png', K, Why));
  AssertTrue(McpImageAcceptable(PngOf(10, 10), '', K, Why));
  AssertFalse(McpImageAcceptable(PngOf(10, 10), 'gif', K, Why));
  AssertTrue(Why <> '');
  AssertFalse(McpImageAcceptable('plain text, long enough', 'png', K, Why));
end;

procedure TTestImageInfo.TestTooManyPixels;
var
  K, Why : string;
begin
  AssertTrue(McpImageAcceptable(PngOf(4000, 4000), 'png', K, Why));      { 16 MP exactly }
  AssertFalse(McpImageAcceptable(PngOf(4001, 4000), 'png', K, Why));
  AssertFalse(McpImageAcceptable(PngOf(60000, 60000), 'png', K, Why));
end;

procedure TTestImageInfo.TestImpossibleSizes;
var
  K : string;
  W, H : Integer;
begin
  AssertFalse(McpImageHeader(PngOf(0, 10), K, W, H));
  AssertFalse(McpImageHeader(PngOf(10, 0), K, W, H));
  AssertFalse(McpImageHeader(PngOf($FFFFFFFF, 10), K, W, H));
  AssertFalse(McpImageHeader(PngOf(200000, 10), K, W, H));
end;

{ The colours come from MdPalette: the IDE's editor scheme in the window, Bootstrap's here. }
procedure TTestMarkdown.TestPalette;
var
  Saved, P : TMdPalette;
  R : string;
begin
  Saved := MdPalette;
  try
    { the default page names no background: the viewer paints its own }
    MdDefaultPalette(MdPalette);
    HasNot(H('x'), 'bgcolor');
    { a scheme: dark background, light text, its own accents }
    P := Saved;
    P.Back := '#1E1E1E'; P.Text := '#D4D4D4'; P.Link := '#569CD6';
    P.Border := '#444444'; P.Shade := '#2A2A2A'; P.Cell := '#1E1E1E';
    P.Code := '#CE9178'; P.Note := '#569CD6'; P.Tip := '#6A9955';
    P.Added := '#6A9955'; P.Removed := '#F44747';
    MdPalette := P;
    R := H('`c` and {+ in +} [- out -]' + #10#10 + '| a | b |' + #10 + '|---|---|' + #10 + '| 1 | 2 |');
    Has(R, '<body bgcolor="#1E1E1E" text="#D4D4D4" link="#569CD6" vlink="#569CD6">');
    Has(R, '<font color="#CE9178"><tt>c</tt></font>');
    Has(R, '<font color="#6A9955"><u>in</u></font>');
    Has(R, '<font color="#F44747"><del>out</del></font>');
    Has(R, '<th bgcolor="#2A2A2A">a</th>');
    Has(R, '<td bgcolor="#1E1E1E">1</td>');
    Has(R, 'border:1px solid #444444');
    Has(H('> [!NOTE]' + #10 + '> x'), '<td width="5" bgcolor="#569CD6">');
    { none of Bootstrap's colours is left }
    HasNot(R, '#F8F9FA');
    HasNot(R, '#DEE2E6');
    HasNot(R, '#FFFFFF');
  finally
    MdPalette := Saved;
  end;
end;

var
  GFakeLang  : string;
  GFakeRuns  : TMdRuns;
  GFakeCalls : Integer;
  GFakeRaise : Boolean;

{ the highlighter hook has a fixed signature; this fake does not read ACode }
{$PUSH}{$WARN 5024 OFF}
function FakeHighlighter(const ALang: string; ACode: TStrings; out ARuns: TMdRuns): Boolean;
begin
  Inc(GFakeCalls);
  GFakeLang := ALang;
  if GFakeRaise then raise Exception.Create('boom');
  ARuns := GFakeRuns;
  Result := ALang <> 'nolang';
end;
{$POP}

function MkRun(ALine, AStart, ALen: Integer; const AColor: string;
  ABold: Boolean = False; AItalic: Boolean = False): TMdRun;
begin
  Result.Line := ALine; Result.Start := AStart; Result.Len := ALen;
  Result.Color := AColor; Result.Bold := ABold; Result.Italic := AItalic;
end;

function Conv(const AMd: string): string;
var
  C : TMarkdownHtml;
begin
  C := TMarkdownHtml.Create;
  try
    Result := C.ToHtml(AMd);
  finally
    C.Free;
  end;
end;

procedure TTestMarkdownHighlight.SetUp;
begin
  FSaved := MdHighlighter;
  MdHighlighter := @FakeHighlighter;
  GFakeRuns := nil;
  GFakeCalls := 0;
  GFakeRaise := False;
  GFakeLang := '';
end;

procedure TTestMarkdownHighlight.TearDown;
begin
  MdHighlighter := FSaved;
end;

procedure TTestMarkdownHighlight.TestRunsBecomeFont;
var
  R : string;
begin
  SetLength(GFakeRuns, 2);
  GFakeRuns[0] := MkRun(0, 1, 5, '#0000FF');
  GFakeRuns[1] := MkRun(0, 7, 3, '#00AA00');
  R := Conv('```pascal' + #10 + 'begin end' + #10 + '```');
  AssertEquals('pascal', GFakeLang);
  AssertTrue(R, Pos('<tt><font color="#0000FF">begin</font>&nbsp;<font color="#00AA00">end</font></tt>', R) > 0);
end;

procedure TTestMarkdownHighlight.TestTextIsEscaped;
var
  R : string;
begin
  SetLength(GFakeRuns, 1);
  GFakeRuns[0] := MkRun(0, 1, 5, '#FF0000');
  R := Conv('```sql' + #10 + '<b>&x  y' + #10 + '```');
  AssertTrue(R, Pos('<font color="#FF0000">&lt;b&gt;&amp;x</font>&nbsp;&nbsp;y', R) > 0);
  AssertTrue(R, Pos('<b>&x', R) = 0);
end;

procedure TTestMarkdownHighlight.TestBoldItalicAndBadColour;
var
  R : string;
begin
  SetLength(GFakeRuns, 2);
  GFakeRuns[0] := MkRun(0, 1, 1, '#123456', True, True);
  GFakeRuns[1] := MkRun(0, 2, 1, '"><script>', True);
  R := Conv('```c' + #10 + 'ab' + #10 + '```');
  AssertTrue(R, Pos('<font color="#123456"><b><i>a</i></b></font>', R) > 0);
  AssertTrue(R, Pos('<b>b</b>', R) > 0);
  AssertTrue(R, Pos('script', R) = 0);
end;

procedure TTestMarkdownHighlight.TestBadRunsAreSkipped;
var
  R : string;
begin
  { overlapping, past the end, backwards, negative length: all dropped, the text stays whole }
  SetLength(GFakeRuns, 5);
  GFakeRuns[0] := MkRun(0, 1, 2, '#111111');
  GFakeRuns[1] := MkRun(0, 2, 2, '#222222');   { overlaps the first }
  GFakeRuns[2] := MkRun(0, 3, 99, '#333333');  { past the end }
  GFakeRuns[3] := MkRun(0, 3, 0, '#444444');   { empty }
  GFakeRuns[4] := MkRun(7, 1, 1, '#555555');   { a line that is not there }
  R := Conv('```c' + #10 + 'abcd' + #10 + '```');
  AssertTrue(R, Pos('<font color="#111111">ab</font>cd</tt>', R) > 0);
  AssertTrue(R, Pos('#222222', R) = 0);
  AssertTrue(R, Pos('#555555', R) = 0);
  { a run that would cut the two bytes of a multi-byte character }
  SetLength(GFakeRuns, 1);
  GFakeRuns[0] := MkRun(0, 2, 1, '#666666');
  R := Conv('```c' + #10 + #$C3#$A9 + 'x' + #10 + '```');
  AssertTrue(R, Pos('#666666', R) = 0);
end;

procedure TTestMarkdownHighlight.TestUnknownLanguageStaysPlain;
var
  R : string;
begin
  SetLength(GFakeRuns, 1);
  GFakeRuns[0] := MkRun(0, 1, 1, '#777777');
  R := Conv('```nolang' + #10 + 'ab' + #10 + '```');
  AssertTrue(R, Pos('#777777', R) = 0);
  AssertTrue(R, Pos('<tt>ab</tt>', R) > 0);
  GFakeCalls := 0;
  Conv('```' + #10 + 'ab' + #10 + '```');
  AssertEquals(0, GFakeCalls);
  Conv('    indented code');
  AssertEquals(0, GFakeCalls);
end;

procedure TTestMarkdownHighlight.TestFailingHookStaysPlain;
var
  R : string;
begin
  GFakeRaise := True;
  R := Conv('```pascal' + #10 + 'a<b' + #10 + '```');
  AssertTrue(R, Pos('<tt>a&lt;b</tt>', R) > 0);
end;

procedure TTestMarkdownHighlight.TestLanguageSpellings;
begin
  Conv('```Pascal title="x"' + #10 + 'a' + #10 + '```');
  AssertEquals('pascal', GFakeLang);
  Conv('~~~{.python .numberLines}' + #10 + 'a' + #10 + '~~~');
  AssertEquals('python', GFakeLang);
  Conv('```language-sql' + #10 + 'a' + #10 + '```');
  AssertEquals('sql', GFakeLang);
end;

procedure TTestMarkdownHighlight.TestBigBlockStaysPlain;
var
  S : string;
  I : Integer;
begin
  S := '```pascal' + #10;
  for I := 1 to MdHighlightMaxLines + 1 do S := S + 'x' + #10;
  S := S + '```';
  Conv(S);
  AssertEquals(0, GFakeCalls);
end;

initialization
  RegisterTest(TTestMarkdown);
  RegisterTest(TTestMarkdownHighlight);
  RegisterTest(TTestImageInfo);

end.

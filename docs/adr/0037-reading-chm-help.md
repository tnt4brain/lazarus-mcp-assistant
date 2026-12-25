# ADR-037 — Reading CHM help: `help_list`, `help_find`, `help_read`

**Status:** Accepted, built 2026-12-25 (user: three tools, and folders chosen by the user)
**Date:** 2026-12-24

## Context

The `lazarus-ide://reference` resource is a short hand-written summary. The real answers to "what does
`TStringList.Sorted` do with duplicates" or "which unit holds `Application`" sit in the CHM files that
ship with Lazarus (`rtl`, `fcl`, `lcl`, `lazutils`, `ref`, `prog`, `user`, ...). An assistant cannot open
a CHM: it is a compressed container, not a folder of HTML. Forum request, 2026-12-14: tools to list the
CHM files and query one.

## Prototype findings (2026-12-24, FPC 3.2.2, the ten files in `Lazarus\docs\chm`)

FPC's `chmreader` unit (package `chm`) does everything needed; no parser to write.

| Need | Call | Measured |
|---|---|---|
| open | `TChmReader.Create(TFileStream, True)`, `IsValidFile` | 0-15 ms, header only |
| title | `Title` (some have literal `"` around it: trim) | |
| TOC | `GetTOCSitemap` | 5306 entries in rtl, 14-17 ms; `fpdoc.chm` and `toc.chm` have none (empty map) |
| index | `GetIndexSitemap` | **nil** when the book has no index (4 of 10); lcl: 13903 entries, 96 ms, 45 MB of heap |
| page | `GetObject('/path.html')` (caller frees) | the leading `/` is required, a `#anchor` and `%20` are not handled: we strip and decode |
| full text | `GetObject('/$FIftiMain')` + `TChmSearchReader.LookupWord` | rtl "TStringList": 52 body topics, 22 title topics, 26 ms; words match by prefix; results are in topic order, unranked |

Pitfalls to build in: `Item.Local` of an index entry is often empty (take the first non-empty
`SubItem[j].Local`); index names carry a kind suffix (`Abs  procedure`); one keyword can name several
pages; whitespace in the converted text needs collapsing; sitemaps are built fresh on every call.

The right dependency is the FPC package `chm` (`<DependencyType Value="FPMake"/>`, as `LCLBase`
already does), not `lhelp`: that is the IDE's help viewer and pulls in the LCL.

## Decision

Three tools, all read-only, none takes a path.

1. **`help_list`**: the books found. Each has `book` (the file name without `.chm`), `title`, `size`, and
   `toc`, `index`, `search` (booleans). Folders scanned: `<Lazarus>/docs/chm` (`$(LazarusDir)`) and the
   ones listed in the option "Folders with help files" (`Tools/HelpFolders`, separated by `;`). Nothing else.
2. **`help_find`**: `query` (words), optional `book` (default: all). Answers a short ranked list of
   `{book, title, page, kind}`. Order: exact index keyword, then keyword prefix, then full-text hits,
   the latter ranked by hit count with title hits first; several words must all occur. At most `limit`
   (default 10, max 50) results.
3. **`help_read`**: `book`, and either `page` (a `page` value from `help_find` or the TOC) or nothing.
   With a page: the page as plain text, collapsed whitespace, code kept in fences, links listed at the
   end as `[text](page)`, paged by `offset` and `max_chars` (default 12000). Without a page: the table
   of contents, one level under `under` (a TOC page, default the top), so a 5000-entry TOC is walked
   in steps, not dumped.

`book` is accepted only as a name `help_list` returns, so no path comes from the client and
`McpToolScope.pas` needs no entry (the argument is not called `file`).

### Caching and threads

A reader is not thread-safe (one stream position, one entry cache). One mutex per book, taken for the
whole call. The index is read once into a flat list (`name`, `page`), the sitemap freed at once (lcl is
45 MB as a sitemap); readers and lists are kept for the 4 most recently used books.

## Left out (80/20)

- CHM files named by a path in a tool call (a path would need the write-scope tables and a decision
  about what a client may read), and finding the CHM files of third-party packages by themselves:
  the user lists their folders.
- HTML to Markdown: plain text, `<pre>` as a fence, tables as lines of cells.
- A page's section by anchor, a ranking better than hit count, merging several books of one topic.
- Writing or changing a CHM, and opening a CHM given by a path.

## Consequences

- One new package dependency (`chm`, already in every Lazarus install through `LCLBase`).
- Three tools more in `tools/list`, so the counts in the README and `docs/tools.md` change; a test
  walks the live list.
- Tests: a small CHM in `tests/data` is not needed, the suite uses `docs/chm/rtl.chm` and is ignored
  when it is missing (the matrix machines have it).

## Built (2026-12-25)

- `McpChmHelp.pas` (no IDE unit; `tests/thelpchm.pas`, 17 tests, run without the IDE), `McpToolsHelp.pas`.
- **Page text** comes from FPC's HTML tokenizer (`fasthtmlparser`, the unit `chmsitemap` reads `.hhk`
  files with), not from string searching: tags, quoted attributes and comments are its job. It is no
  full HTML parser: it drops the text after the last tag (we append one), and cuts a tag at a `>` in
  an attribute value that `htmlutil.GetVal` is asked for (`href="a>b"`; fpdoc writes none). The entities
  of the text are decoded by us (`lt gt amp quot apos nbsp copy mdash ndash`, numeric ones).
- **Search** on rtl.chm: "sorted duplicates" answers with `TStringList.Sorted` first, then
  `TFPSMap.Duplicates` and `TStringList.Duplicates`. A word needs no whole match: the full-text index
  matches by prefix.
- The option is `Tools/HelpFolders` in `mcpassistantoptions.xml`, one `TEdit` on the Tools group of
  the options page.
- A chmsitemap oddity found on the way (`AddLocal` overwrites a second `Local` of the same item) does
  not touch us: the index reader takes every non-empty `Local` of every sub item.

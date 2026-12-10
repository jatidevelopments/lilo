# Reports index contract

Use the existing Reports index in Application Support. Never create or migrate it.
The report ID is the Reports family key. Original paths are the index's row keys.
Read `docs(path,mtime,title,pages,shown,hash)`, `versions(path,hash,mtime,title,pages)`,
`state(path,opened,done)`, `comments(id,path,page,body,created)` and
`shares(family,id,key,hash,revoked,mode)`.

Document tabs save the family ID, original path and hash. Restore that hash from
a matching original, indexed copy or PDF snapshot. Resolve fallback snapshots
across the whole family, including history-only families. Snapshots live at
`versions/<first two hash characters>/<hash>.pdf`. Search and document headers
use the family's earliest indexed date per hash. Status compares family state
against the displayed version date. Show only the active share for that hash.
When a tab can no longer resolve its saved version or write to its approved
version, return `conflict` with the next step “Neue Fassung laden.”

Use an ephemeral WebKit store for HTML. Serve the page and the static HTML/CSS
reference graph under its directory. Reject symlinks out of that directory.
Count missing and unreadable requests once per path. Script-generated filenames
need a static reference to be served.

Write only `state(path,opened,done)` and `comments(id,path,page,body,created)`.
Status uses Unix seconds, preserving columns outside the requested action.
SQLite allocates comment row IDs. Lilo and `reports comment --operation-id` accept
negative signed 64-bit operation IDs. A NUL followed by `lilo-operation:<id>`
in the comment body records the ID in the same row and transaction. Reports.app
reads the visible prefix through its C-string reader. Lilo and the CLI select
the visible prefix. Retrying the same ID with the same path, page and body
succeeds without inserting a second row. Different payload under the same ID
returns `conflict`. Older negative row IDs are ambiguous and carry no operation
marker. Calls to the CLI without the option retain ordinary row allocation.

Lilo and Reports CLI open without CREATE and use a 750 ms SQLite busy timeout
and BEGIN IMMEDIATE for writes. Report success only after COMMIT. Failed
transactions roll back. Reports.app's Swift write paths still need R-R0
transaction and operation-ID handling.

| Code | Meaning |
| --- | --- |
| busy | SQLite BUSY or LOCKED. Retry the comment with the same operation ID. |
| not_found | Missing index or indexed report, or original and all snapshots missing on initial open. |
| conflict | Stale document version, reused operation ID with different content, invalid input or other SQLite failure. |

Search uses the existing FTS5 table. Quote each whitespace-separated word and
add a prefix wildcard, then request the first 300 paths ordered by FTS rank with
the CLI's 14-token snippet. Keep the first hit per visible family, then apply
the result limit. The tool includes the family ID alongside the CLI search fields.

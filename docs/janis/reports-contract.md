# Reports index contract

Use the existing Reports index in Application Support. Never create or migrate it.
The report ID is the Reports family key. Original paths are the index's row keys.
Read `docs(path,mtime,title,pages,shown,hash)`, `versions(path,hash,mtime,title,pages)`,
`state(path,opened,done)`, `comments(id,path,page,body,created)` and
`shares(family,id,key,hash,revoked,mode)`. Show an existing active share for the
displayed version only. The PDF snapshot path is `versions/<first two hash characters>/<hash>.pdf`.
HTML is served within its original directory. Existing Reports versions contain PDF snapshots.

Write only `state(path,opened,done)` and `comments(id,path,page,body,created)`.
Status uses Unix seconds, preserving columns outside the requested action.
A comment operation ID is a caller-generated negative signed 64-bit integer.
Lilo draws IDs from a negative range far below zero. SQLite may assign negative
legacy IDs after an explicit negative insert into an otherwise empty table. Retry with
the same ID and payload. The same ID and path, page and body is a successful
replay. A different payload under that ID is a conflict. The existing Reports
app and CLI can read these rows. Their legacy writes have no retry ID.

Open without CREATE, set SQLite busy_timeout to 750 ms, and write in BEGIN
IMMEDIATE transactions. Check prepare, bind, step and COMMIT. Roll back on
failure. Report success only after COMMIT.

| Code | Meaning |
| --- | --- |
| busy | SQLite BUSY or LOCKED. nextStep: Kommentar mit derselben Vorgangs-ID wiederholen. |
| not_found | Missing index or indexed report, or original and all snapshots missing. |
| conflict | Reused operation ID with different content, invalid input or other SQLite failure. |

Search uses the existing FTS5 table. Quote each whitespace-separated word and
add a prefix wildcard, then request the first 300 paths ordered by FTS rank with
the CLI's 14-token snippet. Drop paths outside the CLI's visible report families,
keep the first hit per family, then apply the result limit. The tool includes
the family ID alongside the CLI search fields.

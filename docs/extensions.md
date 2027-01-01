# Extensions

An extension is a Luau module at `.hx/ext/NAME.luau`. Its first line is a comment that says what it does, and
it returns a table of functions:

```lua
-- counts TODO comments per file
return {
	count = function(dir)
		return host.sh(("grep -rc TODO %s | grep -v ':0$'"):format(dir)).out
	end,
}
```

The model writes extensions with `write` and calls them from its code as `ext("NAME").count("src")`. An
extension can call the same functions the model's code can, and what it prints goes into the tool result with what
that code prints. A changed file is loaded again on its next use. Each
session starts with a list of the project's extensions in the system prompt. The tool itself never changes, so
prompt caching keeps working. Commit `.hx/ext/` and the harness grows with the project.

An extension whose name starts with `_` is a helper for other extensions: `ext()` loads it like any other, and
the system prompt does not list it. Built-in extensions use their bundled helpers even when a project defines
a helper with the same name. Project code still gets its own helper through `ext()`.

An extension that needs a service with a key gets it through an endpoint the user names at startup, so the key
never reaches Luau: `hx --endpoint tickets=https://tickets.example/api/search` with `TICKETS_API_KEY` set lets
`.hx/ext/tickets.luau` call `host.post("tickets", json.encode({ query = q }))`. The built-in `web` and
`exa` extensions are written the same way, over endpoints hx has from the start.

## DeepSeek tools

Export `DEEPSEEK_API_KEY` before starting hx. The four built-ins and their endpoints are available
with any session provider, including in scripts. Without a key hx omits them from the extension
catalog, `host.extensions` and `host.endpoints`. Calls send the query, URL or file to DeepSeek.

| Call | Result |
|---|---|
| `ext("ds_search").search("Luau site:luau.org", 3, false)` | Array of results with title, URL, snippet and summary. Count is optional (1–50). Set the third argument to true to request page content. |
| `ext("ds_fetch").fetch("https://luau.org")` | A table with `title` and Markdown `content` |
| `ext("ds_ocr").recognize("report.pdf")` | OCR response including `pages`. Each page has `index`, `text` and `finish_reason`. Pass `"rich_layout_recognition"` as the second argument for layout. The default is `"text_recognition"`. |
| `ext("ds_vision").describe("chart.png", "Which line rose fastest?")` | Flash's answer as text. The question is optional. |

[Search and fetch](https://api-docs.deepseek.com/guides/search/) use the web APIs.
They make up to three attempts on transient failures, with delays of 2 and 4 seconds.
A longer server `Retry-After` increases the delay up to 120 seconds. OCR and vision send files once.
[OCR](https://api-docs.deepseek.com/guides/ocr/) accepts images, PDFs, Word and PowerPoint files
up to the 64 MiB hx read limit. [Vision](https://api-docs.deepseek.com/guides/vision/) accepts
local JPEG, PNG, GIF and WebP files up to 32 MiB. It uses Flash with high thinking effort.
When the session already uses Flash, `see(path)` can show it an image directly.

## Other built-ins

`bytes`, `text`, `path`, `csv`, `data`, `search` and `http` need no key and are
always listed. `bytes` does in Luau what a model would otherwise reach for Python's standard library to do with binary
data:

| Call | Returns |
|---|---|
| `ext("bytes").hex(data)`, `.unhex(text)` | lower-case hex; and back, taking upper case, a `0x` and spaces |
| `ext("bytes").base64(data)`, `.unbase64(text)` | standard base64 with padding; and back, taking the URL-safe alphabet, missing padding and line breaks |
| `ext("bytes").sha256(data)` | the 32-byte digest, raw: `hex(sha256(data))` reads as `sha256sum` prints it |
| `ext("bytes").sha512(data)`, `.sha1(data)`, `.md5(data)` | the 64-, 20- and 16-byte digests, raw, as `sha512sum`, `sha1sum` and `md5sum` print them in hex |
| `ext("bytes").hmac(algo, key, data)` | the HMAC of `data` under `key`, raw, with `algo` one of `"sha256"`, `"sha512"`, `"sha1"` and `"md5"` |

`text` and `path` are string work that Luau's patterns make easy to get wrong:

| Call | Returns |
|---|---|
| `ext("text").escape(s)` | `s` with every pattern character escaped, to put literal text inside a pattern |
| `ext("text").replace(s, old, new, n?)` | `s` with `old` replaced by `new`, at most `n` times, and the count; neither has any pattern meaning, so a `.` or a `%` is itself |
| `ext("text").trim(s)`, `.starts(s, prefix)`, `.ends(s, suffix)` | `s` without whitespace at either end; whether `s` begins or ends with the text |
| `ext("text").lines(s)` | the lines of `s`, each without its `\n` or `\r\n`; a final line break adds no empty line |
| `ext("path").join(a, ...)`, `.dirname(p)`, `.basename(p)`, `.ext(p)`, `.normalize(p)` | as Python's `posixpath` has `join`, `dirname`, `basename`, the extension of `splitext` (`".gz"` of `a.tar.gz`, `""` of `.bashrc`) and `normpath` |
| `ext("path").relative(p, from?)` | `p` relative to `from`, by default the working directory, as `posixpath.relpath`; the file system is not read |

`csv` and `data` handle structured files and in-memory tables so the model can load a file once into a persistent global and inspect or transform it without dumping raw rows into context:

| Call | Returns |
|---|---|
| `ext("csv").load(path, {headers?, delimiter?, numbers?})` | returns read-only rows and headers from a CSV/TSV file, cached by `host.stat(path).revision` so repeated calls are O(1) and any write to the file automatically reloads |
| `ext("csv").parse(text, {headers?, delimiter?, numbers?})` | RFC 4180 CSV/TSV parser (strips UTF-8 BOM, handles quotes, escaped `""`, embedded newlines, CRLF). With `headers = true` (default), returns `{records}, header_names` and rejects duplicate headers or wider rows; with `headers = false`, returns an array of arrays. `numbers = true` coerces finite decimal strings to numbers |
| `ext("csv").encode(rows, {headers?, delimiter?})` | formats an array of records or arrays as CSV/TSV, quoting fields as needed; when `headers` is omitted for records, uses the sorted union of keys. `nil` and `json.null` are empty cells. A table or function as a cell, rows of mixed shape, and a `headers` name that no row has raise |
| `ext("data").load(path, parser?)` | returns read-only data from `.json`, `.jsonl`/`.ndjson`, `.csv`, `.tsv`, or any file with a custom `parser(text)` function, cached by `host.stat(path).revision` so writes invalidate the cache automatically |
| `ext("data").summary(rows, n?)` | `{count, columns, sample}` with a compact text form showing row count, per-column types and non-empty counts, and the first `n` (default 3) sample rows |
| `ext("data").filter(rows, fn_or_match)` | elements matching predicate `fn(row, i)` or exact key-value table `{col = val}` |
| `ext("data").map(rows, fn_or_keys)` | maps with `fn(row, i)`, plucks a single key string, or projects a list of keys |
| `ext("data").reduce(rows, fn, init)` | folds `rows` with `fn(acc, row, i)` starting from `init` |
| `ext("data").group_by(rows, key)` | `{[k] = {rows...}}` grouped by field name or `key(row, i)` |
| `ext("data").count_by(rows, key?)` | `{[k] = count}` counted by value, field name, or `key(row, i)` |
| `ext("data").sort_by(rows, key?, desc?)` | new array sorted stably by value, field name, or `key(row, i)` (`nil` sorts last) |
| `ext("data").unique(rows, key?)` | first-seen deduplicated array by value, field name, or `key(row, i)` |
| `ext("data").stats(rows, key?)` | `{count, sum, min, max, mean}` over finite numbers or numeric strings; missing and empty values are skipped, and any other value raises with its row |

Both loaders freeze cached tables recursively, including tables returned by a custom parser. Return fresh
tables from a parser. To sort in place, clone the outer array with `table.clone(rows)`. To edit a record,
clone that record too. For mutable CSV rows and headers use `csv.parse(assert(host.read(path)))`.

A field name that no row has raises, with the names row 1 does have; a key function is not checked this way. The
options tables of the built-in extensions raise on a name they do not take.

`data` treats NaN, `nil` and `json.null` as missing keys. Counts and groups skip them, `unique` keeps
the first missing row, and both sort directions put them last in their original order.

`search` finds files and text in the project and returns them as data, so that a search needs no shell quoting and
no parsing of a command's output. Text search needs an `awk` that supports NUL record separators and ignores
the user's ripgrep configuration so that its output format stays fixed:

| Call | Returns |
|---|---|
| `ext("search").files(glob?, dir?)` | the files under `dir`, by default the project, sorted: what git lists there, tracked or new and not ignored, without those deleted from the working tree. Outside a git repository, every file `host.walk` finds. `glob` is as `"**/*.luau"` |
| `ext("search").grep(pattern, {dir?, glob?, fixed?, ignore_case?, limit=1000})` | the matching lines, `{path, line, text}`, by path and line; printed or returned from `lua`, the list shows as `path:line: text` lines. `pattern` is a regex, or literal text with `fixed = true`. It runs ripgrep, which skips what `.gitignore` names and searches hidden directories other than `.git`; without ripgrep it runs `grep -E` over what `files` lists, so `.gitignore` holds there too; a `glob` with no `/` matches at any depth, as in ripgrep. A file it cannot read is passed over: the matches elsewhere still come back. With `awk`, lines are cut to 500 bytes before capture and only enough matches are collected to detect `more = true` past `limit`. If the bounded output still exceeds the shell capture limit, the search raises instead of returning partial results |

`http` makes a request with curl and returns it as data:

| Call | Returns |
|---|---|
| `ext("http").request(url, {method?, headers?, body?, json?, timeout=60})` | `{status, headers, body}`: the status of the last response after redirects, its headers by lower-case name (one named twice is joined with `, `), and its body (up to 64 MiB; `http` and `https` only). Any status is returned, a 404 with the body it came with; only a request that gets no response raises, with curl's message. `json` is a value sent encoded, with `Content-Type: application/json` unless `headers` names one; `body` is sent as it is, and the two do not go together. The method is `GET`, or `POST` with a body |

Progress and request errors omit URL credentials, query strings and fragments. When a URL needs redaction,
curl failures report the exit status, signal or timeout because curl's diagnostic can repeat the URL.
The path stays visible.

The other two, `web` and `exa`, call [Exa](https://exa.ai/docs) with `EXA_API_KEY`, and the system prompt lists
them only when that key is set. A project's own `.hx/ext/web.luau` takes the place of the built-in one. `web`
searches with Exa's [Search](https://exa.ai/docs/reference/search) and reads a page with its
[Contents](https://exa.ai/docs/contents/quickstart):

| Call | Returns |
|---|---|
| `ext("web").search(query, {count?, content?})` | results, best first: `{title, url, date?, author?, highlights, content?}`. Printed or returned from `lua`, they read as a numbered list. `count` is 1 to 50 (default 10); `content = true` asks for each page's text, up to `content_limit` (20,000) characters, beside its highlights |
| `ext("web").fetch(url)` | the page as Markdown, its title first as a heading when the page does not show it. A page Exa cannot read raises with Exa's reason, `CRAWL_NOT_FOUND` say |

Requests that fail with 408, 429 or 5xx, or get no answer, are tried three times. The retry loop, the
reading of error bodies and the argument checks are written once, in the helper `_http`, which both load. Built-in
extensions always use the bundled `_http`; project code calling `ext("_http")` gets `.hx/ext/_http.luau` if present.

A file on disk needs no extension: `see(path)` gives a PDF, Word, PowerPoint, Excel or OpenDocument file to the
model itself, which reads its text, tables and pictures (see [The loop](loop.md)).

`exa` calls Exa's [Deep Search](https://exa.ai/docs/search/deep-search). Deep Search plans several searches, reads what they find, searches again where the
evidence is thin, and writes a grounded answer. It is for questions that take research; a single lookup is quicker
and cheaper through `web`.

| Call | Returns |
|---|---|
| `ext("exa").deep(query, objective, {queries?, schema?, count?})` | `{answer, grounding, results, notices, cost}`: `answer` is text, or a table when `schema` is given; `grounding` lists the citations behind each field; `results` are the sources, best first, `{title, url, date?, author?, highlights}`. Printed or returned from `lua`, it reads as the answer and a numbered list of sources. `objective` says which documents should rank first, which to leave out and what facts to pull; `queries` is up to 10 further starting searches; `schema` is an Exa output schema of type `"object"` (at most 10 properties, 2 levels deep); `count` is 1 to 100 sources (default 10). The search type is always `deep` |

Every request asks for highlights, Exa's excerpts of each page that answer the query, not the whole page. Exa's
notices go to the model with the answer; its warnings go to stderr. Deep Search costs $12 per 1,000 requests up to
10 results, and takes 4 to 15 seconds.

# Changelog

All notable changes to Zrawl. The reasons for them are in `docs/DECISIONS.md`.

## 0.1.1 (2026-12-28)

### Fetching
- HTTP requests name the Linux machine they run on, not macOS, and their Client
  Hints say `Linux` too, so HTTP, Chrome and the script step agree.
- A headless Chrome draws WebGL on the real GPU when `/dev/dri` is available,
  and keeps SwiftShader when it is not.
- HTTP requests, Chrome and the page scripts that run without a browser now ask
  for the same languages: `en-US,en;q=0.9,ja;q=0.8`. Before, the script step
  said Japanese first while HTTP said English. An `Accept-Language` that you pass
  with `--header` still replaces the one that HTTP sends.
- The script step now shows pages the values of a desktop Chrome: its PDF
  plugins and MIME types, 16 cores, 8 GB of memory, and a WebGL context that
  names a GPU. It cannot draw, and a 2D canvas context is `null`.
- Chrome and the script step report the same screen on every machine: a
  2560x1440 screen, a 1920x1080 window and a device pixel ratio of 1.
- `--alternate` tries up to two other versions of a page that refuses, asks for a
  login or answers with an HTTP error: its AMP page, a copy in archive.ph or
  Google Translate, or its print view. A page with too little text is tried only
  if it names an AMP page. It is off by default. For public host names it sends
  the URL to archive.ph and Google Translate, unless you use `--header` or
  `--cookie`.

### Output
- `--json` and `--fields` have `paywalled`. It is `true` when the JSON-LD of the
  page says `isAccessibleForFree: false`, also when the fetch fails.

## 0.1.0 (2026-12-28)

The first version of Zrawl, written from scratch in Zig. The measured results
are in `docs/STATUS.md`, and the known limits are in `README.md`.

### Fetching
- `zrawl auto` fetches one URL, or a list with `--stdin`, and returns Markdown,
  plain text or JSON. It tries public APIs, HTTP, the page's own scripts in an
  embedded QuickJS-NG, headless Chrome and headed Chrome in that order, and
  stops at the first one that returns the whole body.
- A page that cannot be read is a typed failure, such as `blocked`, `thin` or
  `timeout`.
- A site that refuses is asked again as Firefox and as Safari on an iPhone before
  Chrome starts. The answer that worked is remembered for each host for 7 days.
- `--by-hand` opens a Chrome window and waits while you pass a check yourself.
- X posts, articles, replies and profiles, Reddit posts, listings, users and
  wikis, Stack Exchange questions, Bluesky and YouTube are read without Chrome
  and without a login. X search, X lists and Reddit search return a typed
  failure at once, because they need a login.
- A long Reddit thread or X conversation ends with a line that says how many
  comments or replies it holds and why the rest is missing.
- PDF, DOCX, XLSX and PPTX files are read without external programs. PDF files
  that open with an empty password are decrypted, and tables are rebuilt from
  coordinates.
- A list page whose HTML holds no body is read from the Atom or RSS feed that
  it declares under its own address.
- `zrawl map` lists the URLs of a site without a browser.

- Well-formed pages are read without lexbor, and whole pages are searched 16
  bytes at a time. Text is weighed once, and equal texts are found
  without hashing them. The largest saved batch takes over 75% less CPU time.
- A list of goods is found when the page calls it related goods or hides it, and
  sections such as "People who viewed this item" are left out of shop pages.
- A price or a count that is the only one in the JSON-LD of a page is no longer
  lost in the release build.
- Laws in the e-Gov search and npm packages are read from their public APIs.
- `--archive-fallback` reads a page that is gone or that refuses from the Wayback
  Machine and says so, with the date of the copy. For a paper it looks for the
  open full text first.
- The next page of a batch is fetched while the last ones are being read. The
  number of requests at once stays within `--concurrency`.
- Figures in tables and the list on the page of a section are no longer lost to a
  short piece of prose beside them.
- The picture of a card is left out when the title below it leads to the same place.
- The later sections of a short page are no longer lost to its introduction, and a
  list of goods that calls itself a product is read as a list.
- Several URLs, local files and POST requests work, and a batch can be resumed
  with `--checkpoint`.
- Login pages, consent walls and congestion notices are typed failures, and the
  exit code tells them apart.
- `--token-file` sends an API token to one host without showing it.
- A refused PDF is reported as `blocked`.

- A page that ships only the frame of a list, such as a tag page on note, goes
  on to the browser instead of returning the heading alone.

### Output
- The files and cited works listed at the end of an article stay in the body.
- `--query` picks paragraphs, list items and table rows instead of whole
  sections, and returns at most 3,000 characters unless told otherwise.
- `--section` takes several numbers or the text of a heading. `--tables`,
  `--token-budget`, `--fields`, `--out`, `--wrap-untrusted` and `--format html`
  choose what comes back.
- `--outline`, `--section`, `--query`, `--select`, `--links` and `--max-chars`
  return part of a page.
- `--json` adds metadata, such as the author, the dates and the page type.
- Text that is not Markdown, such as source code, a log or an API reply, comes
  back unchanged with `--text` too. Its `page_type` is `text`.
- Scripts and settings that a server labels `application/x-sh` or
  `application/octet-stream` are read as text when their bytes are text.

### Sessions and network
- `--proxy` with failover, `--header`, `--cookie` and `--state-file`, which
  uses the format of Playwright's `storageState`.
- `--public-only` refuses connections to addresses that are not public, in
  every step. It returns a cached page only if that page was fetched with the
  option too.
- A busy site (HTTP 429) is retried after the time it asks for. `--stdin`
  leaves at least one second between requests to the same host, across
  processes.

### Speed and memory
- A warm Chrome is shared between commands. `zrawl daemon status` shows it and
  `zrawl daemon stop` ends it. It is replaced when it uses more than 384 MiB.
- The cookies of a passed bot check, and the public JSON that a page read in
  Chrome, are used to read the page over HTTP the next time.
- `--stdin` fetches up to four URLs at once, opens one page at a time in its
  Chrome, and returns freed memory to the system while it runs.
- A script that writes more than 1,000 records to IndexedDB in one go is
  stopped, because the browser is thrown away after the page.

### Distribution
- There are binaries for Linux x86_64 (glibc 2.17 or later), macOS 13 or later
  (Apple silicon and Intel) and Windows x86_64. SQLite is compiled in, and no
  GPL or LGPL code is linked.
- On macOS and Windows there is no shared background Chrome, and the headed step
  uses the headless mode of Chrome with the GPU on.

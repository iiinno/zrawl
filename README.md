# Zrawl

![Zrawl: Give it a URL, get the text back](docs/assets/zrawl-readme-en.png)

[日本語](README.ja.md) · [Website](https://iiinno.github.io/zrawl/en/) · [Film (31 seconds)](https://iiinno.github.io/zrawl/film/film-en.mp4)

Zrawl is a Zig command-line tool that turns URLs into Markdown, plain text, or JSON on Linux, macOS, and Windows. Most pages are fetched without a browser using only a few megabytes of memory.

> [ZigXNG](https://github.com/iiinno/zigxng) finds the pages. Zrawl reads them.

## What it does

- **Reads what you give it.** Web pages, PDF, Word, Excel, and PowerPoint files, X and Bluesky posts, Reddit threads, YouTube, and Stack Exchange pages work without a login, an API key, or external tools.
- **Starts Chrome only when needed.** In our 40-page test, Chrome ran for 3 pages. The median page took 0.47 seconds and 5.2 MiB.
- **Never reports a failure as a success.** A challenge page or an empty body returns a typed failure such as `blocked` or `thin`.
- **Returns only what you need.** `--query`, `--outline`, `--section`, and `--select` trim a page down before it reaches a person or an AI agent.

## Install

Download the archive for your platform from the [releases page](https://github.com/iiinno/zrawl/releases/latest).

| Platform | Archive |
|---|---|
| Linux x86_64, glibc 2.17 or later | `zrawl-v0.1.1-linux-x86_64.tar.gz` |
| macOS 13 or later, Apple silicon | `zrawl-v0.1.1-macos-arm64.tar.gz` |
| macOS 13 or later, Intel | `zrawl-v0.1.1-macos-x86_64.tar.gz` |
| Windows 10 or later, x86_64 | `zrawl-v0.1.1-windows-x86_64.zip` |

On Linux and macOS:

```sh
tar xzf zrawl-v0.1.1-linux-x86_64.tar.gz
./zrawl-v0.1.1-linux-x86_64/zrawl auto https://example.com/
```

On Windows, unpack the zip and keep `zrawl.exe` and `libcurl-impersonate.dll` in the same folder. Checksums are listed in `SHA256SUMS` on the releases page.

The binaries are not signed. If macOS blocks a binary downloaded in a browser, run `xattr -d com.apple.quarantine zrawl`. Windows may show a prompt on first run.

Pages that require a browser use whichever of Chrome, Chromium, Brave, or Edge is installed. All other pages need nothing else.

### Build from source

On Linux x86_64, you need:

- Zig 0.17.1 at `~/.local/bin/zig`, or its path in `ZIG_BIN`
- `git`, `curl`, `cmake`, `make`, `cc`, `ninja`, `perl`, `patch`, `unzip`, `bzip2`, `openssl`, `flock`, `nm`, and `objcopy`

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build -Doptimize=ReleaseFast
./zig-out/bin/zrawl auto https://example.com/
```

The first command builds the pinned C libraries into `~/.cache/zrawl-zig-deps`. Keep `--build-no-idn2` for any binary you distribute; without it, the script downloads an archive containing libidn2 and libunistring, which are LGPL/GPL.

`scripts/zig-safe` runs one build at a time with a 4 GB memory limit. Release binaries run on glibc 2.17 or later, with SQLite compiled in.

On macOS and Windows, `./scripts/fetch-zig-deps.sh` and `zig build -Doptimize=ReleaseFast` are enough. They require Zig 0.17.1, `git`, `curl`, and `openssl`, plus Xcode Command Line Tools on macOS and Git Bash on Windows.

## Usage

```sh
zrawl auto https://example.com/                       # Markdown
zrawl auto https://example.com/ --json                # one JSON object with metadata
zrawl auto https://example.com/report.pdf             # a PDF or Office file as Markdown
zrawl auto --stdin --public-only < urls.txt           # many URLs, one JSON object per line

zrawl auto https://example.com/ --outline             # numbered headings with sizes
zrawl auto https://example.com/ --query "pricing"     # only the related paragraphs
zrawl auto https://example.com/ --select "main table" # only the matching elements
zrawl auto https://example.com/ --links               # the links of the page
zrawl auto https://example.com/ --section 2,4-6       # by number, or by the text of a heading
zrawl auto https://example.com/ --tables              # only the tables
zrawl auto saved.html notes.pdf                       # local files, or several URLs
zrawl auto --stdin --checkpoint done.txt < urls.txt   # stop and resume a long list
zrawl auto https://example.com/gone --archive-fallback

zrawl map https://example.com/ --limit 500            # URLs of the site, without a browser
zrawl auto https://example.com/ --proxy socks5h://127.0.0.1:1080
zrawl auto https://example.com/me --state-file s.json # keep a session between runs
zrawl daemon status                                   # the shared background Chrome
zrawl daemon stop
```

| Exit code | Meaning |
|---|---|
| 0 | Success |
| 1 | The page does not exist or cannot be read. In a batch, at least one page failed |
| 2 | Wrong arguments or a bad URL |
| 3 | Timeout, congestion, or a network error. Try again later |
| 4 | Refused by a bot check, a consent wall, or the site |
| 5 | The page needs a login |
| 6 | Little or no text, or nothing matched `--section`, `--tables`, or `--select` |

A failure in `--json` also includes `retryable` and `body_excerpt` (the first 300 characters of the site's response).

To search the web first, pipe results from [ZigXNG](https://github.com/iiinno/zigxng):

```sh
zigxng search "sqlite wal checkpoint" --max-results 4 --urls-only \
  | zrawl auto --stdin --public-only --query "checkpoint"
```

### Options

| Option | Effect |
|---|---|
| `--format md\|json\|text\|html` | Output format. `--md`, `--json`, and `--text` also work |
| `--fields NAME,NAME` | JSON with only these fields |
| `--out PATH` | Write the result to a file and print one line of JSON about it |
| `--wrap-untrusted` | Wrap the body between two marker lines with a random ID so an AI agent can distinguish it from instructions |
| `--tier auto\|http\|browser\|headed` | Fetch strategy. The default is `auto` |
| `--stdin` | Read one URL per line. Lines starting with `#` are skipped. Results arrive as they finish |
| `--concurrency N` | Number of pages to fetch at once in a batch, 1 to 16. The default is 4 |
| `--checkpoint PATH` | Record completed batch URLs in this file and skip them on the next run |
| `--outline`, `--section LIST`, `--query TEXT` | Return part of the page. `LIST` takes numbers and ranges such as `2,4-6`, or heading text |
| `--tables` | Return only the tables. With `--text`, they are tab-separated |
| `--select CSS` | Return only elements matching a CSS selector. Fails with `select_no_match` if nothing matches. Disables the cache |
| `--links` | List the links on the page. With `--json`, they appear alongside the body in `links`. Disables the cache |
| `--keep-title` | Prepend the page title to the body as a heading |
| `--max-chars N`, `--token-budget N` | Limit body length in characters or estimated tokens |
| `--prefer-markdown` | Ask the site for Markdown when it offers it |
| `--max-age-hours N` | Omitted: use the cache. Positive: only if that fresh. `0`: fetch again. `-1`: cache only |
| `--timeout-ms N` | Per-page timeout. The default is 30000 |
| `--cache-dir PATH`, `--no-cache` | Move the cache, or disable reading and writing it |
| `--public-only` | Refuse connections to non-public addresses and cached pages fetched without this check. Cannot be combined with a proxy |
| `--allow-private` | Cancel `--public-only`, for example to use a proxy |
| `--proxy URL` | Route through an `http`, `https`, `socks5`, or `socks5h` proxy. Repeat to rotate. A proxy that refuses, fails, or does not answer is skipped for 60 seconds. Defaults to comma-separated `ZRAWL_PROXIES` |
| `--header "Name: value"`, `--cookie "a=1; b=2"` | Send extra headers or cookies. Both disable the cache |
| `--token-file HOST=PATH` | Send the token in this file to this host only as `Authorization: Bearer`. A file containing `Name: value` sends that header instead |
| `--method POST`, `--data BODY\|@PATH` | Send a POST request. JSON is detected automatically; anything else is sent as a form |
| `--archive-fallback` | If the page is gone, unreachable, or refused, read the latest copy in the Wayback Machine. For a paper, look for the open full text first. `source` is `archive` or `open_copy`, and the output notes the date or source. Sends the URL to archive.org, and for papers its identifier to openalex.org and crossref.org |
| `--alternate` | Off by default. If the page refuses all three user agents, asks for a login, or returns an HTTP error, try up to two alternate versions: its AMP page, the copy in archive.ph, the page through Google Translate, then its print view. A page with too little text is tried only if it declares an AMP page. `final_url` shows which address was read. Sends the URL to archive.ph and Google Translate only when neither `--header` nor `--cookie` is set and the host is a dotted name without a port (not an IP address). An internal name such as `wiki.corp.example` passes that check, and `--state-file` and `--public-only` do not stop it. Ignored with `--tier`, `--select`, `--links`, `--wait-for`, `--format html`, or POST |
| `--by-hand` | Open a Chrome window and wait up to 180 seconds while you pass the check yourself, then read the page. Requires a desktop and a single URL |
| `--state-file PATH` | Read cookies from this file and write them back after each page, using Playwright's `storageState` format. Disables the cache and cannot be combined with `--cookie` |
| `--no-js` | Skip running page scripts without a browser |
| `--no-daemon` | Do not use the shared background Chrome |
| `--wait-for SELECTOR` | Start in the browser and wait for a CSS selector. Fails with `timeout` if nothing matches. Disables the cache |

`zrawl auto --help` prints the full list in Japanese. `zrawl map` collects URLs from page links and sitemaps without starting a browser.

`--json` also reports description, author, dates, canonical URL, language, site name, and page type when declared by the page. `paywalled` is `true` when the page's JSON-LD sets `isAccessibleForFree: false`; `false` only means the page does not state so. Failures include their type in `error_kind`.

### Safety

- **Untrusted URLs.** Use `--public-only` whenever URLs come from search results, web pages, or an AI agent. It blocks connections to your local network and never serves a cached page fetched without the option; instead it refetches or fails if the address is internal.
- **Secrets on the command line.** Other local users can see command-line arguments. Put proxy passwords in `ZRAWL_PROXIES` instead of `--proxy`, and API tokens in a file for `--token-file`.
- **Batches.** With `--stdin`, `--header` and `--cookie` are sent to every site in the list.
- **State files.** A state file holds login cookies. Zrawl writes it with mode 0600, replaces it atomically, and refuses symbolic links. Do not run two commands writing the same file concurrently, as the last write wins.

[SECURITY.md](SECURITY.md) describes what Zrawl protects and how to report a vulnerability.

## How it works

Zrawl tries five steps in order and stops at the first one that returns the full body.

| Step | What it does | Chrome |
|---|---|---|
| 1. Public API | Reads known sites, such as X and Reddit, through public endpoints | No |
| 2. HTTP | Fetches the page with a browser-like TLS and HTTP/2 connection. Also reads embedded data, PDF, and Office files | No |
| 3. JavaScript | Runs the page's scripts in an embedded QuickJS-NG, capped at 64 MiB, 500 ms, and 8 requests | No |
| 4. Browser | Opens the page in headless Chrome | Yes |
| 5. Headed browser | Opens the page in Chrome outside headless mode. No window appears on your screen | Yes |

### Benchmarks

Measured on 2026-12-27 on one Linux x86_64 machine. Memory is the peak of the whole process group, Chrome included. [docs/STATUS.md](docs/STATUS.md) has the conditions, full tables, and missed goals.

| Test | Result |
|---|---|
| 40 everyday pages, one at a time | 38 of 40 read, 2 typed failures, 0 false successes. Chrome ran for 3 pages. Highest peak 453.6 MiB |
| 100 URLs in one `--stdin` run | 96 read, 4 typed failures, 0 false successes. 50.6 seconds. Peak 436.0 MiB |
| 35 real PDF files | 34 read, 0 false successes |

Main-content extraction, scored on two third-party data sets:

| Data set | Pages | Zrawl F1 | Best other result we compared |
|---|---:|---:|---|
| article-extraction-benchmark | 181 | 0.9778 | 0.9739 (rs_trafilatura) |
| WCXB, test split | 511 | 0.8982, 0 false successes | 0.893 (rs-trafilatura) |
| WCXB, dev split | 1,497 | 0.8823, 20 false successes | 0.859 (rs-trafilatura) |

The rs-trafilatura values for WCXB come from the data set's README and were not re-measured. The scripts and URL lists for these tests are not in this repository.

### State between runs

- **Pages and cookies.** The cache holds pages and the cookies a site issued after a browser check. `--no-cache` disables it.
- **Public JSON endpoints.** When a page that needed Chrome took most of its text from a public JSON endpoint, Zrawl reads that endpoint directly for the next 7 days without your headers or cookies. If the response changes too much, it forgets the endpoint. `--no-cache` disables this as well.
- **Shared background Chrome.** The first page that needs a browser starts one, and later commands share it. It exits after 60 seconds of inactivity. Use `--no-daemon` to start a fresh Chrome each time. `--stdin` and `--tier headed` always use their own.

Set `ZRAWL_CHROME_PATH` to choose the browser binary.

### Known limits

**Platform.** The measurements above come from Linux. macOS and Windows run the same tests, except those for Linux-only features. Their speed and success rates have not been measured. Two behaviors differ there:

- There is no shared background Chrome, so every command that needs a browser starts its own.
- `--tier headed` runs Chrome in headless mode with the GPU enabled so no window opens on your screen.

On Windows, `--token-file` cannot verify that only you can read the file.

**Outside services.** Some readers depend on services Zrawl does not control. When one fails, Zrawl falls through to the next step or returns a typed failure.

| Site | What it reads | What can break it |
|---|---|---|
| X | `api.fxtwitter.com`, then `api.vxtwitter.com` for posts. Both are third-party mirrors not run by X, and they see which post or profile you request | The mirror stops, changes its format, or rate-limits requests |
| Reddit | JSON from `old.reddit.com` using link-preview bot user agents (`Twitterbot`, `facebookexternalhit`, `Discordbot`) | Reddit stops answering those user agents or rate-limits requests |
| Stack Exchange | The official API without a key | 300 requests per day per IP address (a question takes two) |
| npm | JSON from `registry.npmjs.org` and the README from `unpkg.com` | A package whose README has another name falls back to the registry copy or none |
| e-Gov law search | The official API of `laws.e-gov.go.jp` | The API changes its format. Figures and forms are omitted |

These readers do not receive your `--header`, `--cookie`, or `--state-file` values. Add `--tier browser` to open the page directly with them.

**Bot checks.** When a site refuses, Zrawl retries as Firefox and as Safari on an iPhone, then opens the page in Chrome. It does not solve CAPTCHAs or click interactive challenges. A page that still refuses fails with `blocked`. Use `--archive-fallback` to read a public copy, or `--by-hand` to pass the check yourself. `--alternate` also tries up to two other versions of the page, such as its AMP page or a copy in archive.ph, before starting Chrome. DataDome checks pass on some runs and fail on others.

**Missed goals.** Version 0.1.0 misses three of its own goals:

| Goal | Measured |
|---|---|
| 95% of pages that need no Chrome finish within 2.5 seconds | 2.63 seconds. An X post and a Reddit thread with 22,710 comments took longer |
| At most 6 of 20 hard sites need Chrome on the first visit | 7 (on the second visit, 3) |
| No false success in WCXB | 20 of 1,497 pages in the dev split, 0 of 511 in the test split |

**Memory.** A single heavy page in Chrome can exceed 512 MiB. Reuters used 558 MiB in an earlier version; all 12 later attempts returned `blocked`, so it is unknown whether it stays under 512 MiB now.

**Partial content.**

- X search, X lists, and Reddit search require a login and always fail.
- Long Reddit threads and X conversations are not read to the end; the last line of the output reports how many comments or replies were captured.
- A list page read from its Atom or RSS feed contains only the entries in that feed (4 of 20 for a Qiita tag page).
- Shop, list, and summary pages may return only part of the text.

**Files.** Password-protected PDFs, scans, and damaged files fail with `unsupported_type`. When only some pages are scans, the output ends with a note reporting how many. Zrawl does not read images.

**Proxies and sessions.** Browser steps cannot use `https` proxies and receive only cookies for the requested URL. Saved `localStorage` is preserved but not applied.

**Language.** Help text, error messages, and notes added to the output are in Japanese.

### Development

```sh
./scripts/zig-safe build test
python3 scripts/check_docs.py
```

[CONTRIBUTING.md](CONTRIBUTING.md) describes how to submit changes. Design documents are in Japanese; start with [docs/PRINCIPLES.md](docs/PRINCIPLES.md) and see [docs/README.md](docs/README.md) for the full list.

## License

The project code is BSD-3-Clause ([LICENSE](LICENSE)). The binary statically links lexbor, libcurl-impersonate with BoringSSL and other libraries, QuickJS-NG, and SQLite. The PDF reader is derived from zpdf. No GPL or LGPL code is linked. [NOTICE](NOTICE) lists every component, `licenses/` holds the license texts, and `SBOM.cdx.json` is the software bill of materials.

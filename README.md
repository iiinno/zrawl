# Zrawl

![Zrawl: Give it a URL, get the text back](docs/assets/zrawl-readme-en.png)

[日本語](README.ja.md) · [Website](https://iiinno.github.io/zrawl/en/) · [Film (31 seconds)](https://iiinno.github.io/zrawl/film/film-en.mp4)

Zrawl turns a URL into Markdown, plain text or JSON. It is a command-line program written in Zig, for Linux, macOS and Windows. Most pages need no browser and take a few megabytes of memory.

> [ZigXNG](https://github.com/iiinno/zigxng) finds the pages. Zrawl reads them.

- **It reads what you give it.** Web pages, PDF, Word, Excel and PowerPoint files, X and Bluesky posts, Reddit threads, YouTube and Stack Exchange pages work without a login, an API key or another tool.
- **It starts Chrome only when it has to.** In our 40-page test, Chrome ran for 3 pages. The median page took 0.47 seconds and 5.2 MiB.
- **It does not report a failure as a success.** A challenge page or an empty body comes back as a typed failure such as `blocked` or `thin`.
- **It returns only what you need.** `--query`, `--outline`, `--section` and `--select` cut a page down before it reaches a person or an AI agent.

## How it works

Zrawl tries five steps in order and stops at the first one that returns the whole body.

| Step | What it does | Chrome |
|---|---|---|
| 1. Public API | Reads known sites, such as X and Reddit, through public endpoints | No |
| 2. HTTP | Fetches the page with a browser-like TLS and HTTP/2 connection. Also reads embedded data, PDF and Office files | No |
| 3. JavaScript | Runs the page's own scripts in an embedded QuickJS-NG, with limits of 64 MiB, 500 ms and 8 requests | No |
| 4. Browser | Opens the page in headless Chrome | Yes |
| 5. Headed browser | Opens the page in Chrome outside headless mode. No window appears on your screen | Yes |

## Results

Measured on 2026-12-27 on one Linux x86_64 machine. Memory is the peak of the whole process group, Chrome included. [docs/STATUS.md](docs/STATUS.md) has the conditions, the full tables and the goals that were missed.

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

The rs-trafilatura values for WCXB come from the data set's README. We did not measure them again. The scripts and the URL lists of these tests are not in this repository.

## Quick start

Download the archive for your system from the [releases page](https://github.com/iiinno/zrawl/releases/latest).

| System | Archive |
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

On Windows, unpack the zip and keep `zrawl.exe` and `libcurl-impersonate.dll` in the same folder. `SHA256SUMS` on the releases page holds the checksums.

The programs are not signed. If macOS refuses to open one that you downloaded with a browser, run `xattr -d com.apple.quarantine zrawl`. Windows may ask before the first run.

Pages that need a browser use Chrome, Chromium, Brave or Edge, whichever is installed. The other pages need nothing else.

### Build from source

On Linux x86_64 or arm64 (aarch64) you need:

- Zig 0.17.1 at `~/.local/bin/zig`, or its path in `ZIG_BIN`
- `git`, `curl`, `cmake`, `make`, `cc`, `ninja`, `perl`, `patch`, `unzip`, `bzip2`, `openssl`, `flock`, `nm` and `objcopy`

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build -Doptimize=ReleaseFast
./zig-out/bin/zrawl auto https://example.com/
```

The first command builds the pinned C libraries into `~/.cache/zrawl-zig-deps`. Keep `--build-no-idn2` for any binary you distribute. Without it the script downloads an archive that contains libidn2 and libunistring, which are LGPL/GPL.

`scripts/zig-safe` runs one build at a time with a 4 GB memory limit. A release binary runs on glibc 2.17 or later. SQLite is compiled in.

On macOS and Windows, `./scripts/fetch-zig-deps.sh` and `zig build -Doptimize=ReleaseFast` are enough. They need Zig 0.17.1, `git`, `curl` and `openssl`, plus the Xcode command line tools on macOS and Git Bash on Windows.

## Examples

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
| 1 | The page does not exist or cannot be read. In a batch: at least one page failed |
| 2 | Wrong arguments or a bad URL |
| 3 | Timeout, congestion or a network error. Try again later |
| 4 | Refused by a bot check, a consent wall or the site |
| 5 | The page needs a login |
| 6 | Little or no text, or nothing matched `--section`, `--tables` or `--select` |

A failure in `--json` also has `retryable`, and `body_excerpt` with the first 300 characters of what the site answered.

To search the web first, use [ZigXNG](https://github.com/iiinno/zigxng) and pass its results on:

```sh
zigxng search "sqlite wal checkpoint" --max-results 4 --urls-only \
  | zrawl auto --stdin --public-only --query "checkpoint"
```

## Options

| Option | Effect |
|---|---|
| `--format md\|json\|text\|html` | Output format. `--md`, `--json` and `--text` also work |
| `--fields NAME,NAME` | JSON with only these fields |
| `--out PATH` | Write the result to a file and print one line of JSON about it |
| `--wrap-untrusted` | Put the body between two marker lines with a random ID, so that an AI agent can tell it from its instructions |
| `--tier auto\|http\|browser\|headed` | Which way to fetch. The default is `auto` |
| `--stdin` | Read one URL per line. Lines that start with `#` are skipped. Results arrive in the order they finish |
| `--concurrency N` | How many pages of a batch to fetch at once, 1 to 16. The default is 4 |
| `--checkpoint PATH` | Record the finished URLs of a batch in this file and skip them in the next run |
| `--outline`, `--section LIST`, `--query TEXT` | Return part of the page. `LIST` holds numbers and ranges such as `2,4-6`, or the text of a heading |
| `--tables` | Return only the tables. With `--text` they are tab-separated |
| `--select CSS` | Return only the elements that match a CSS selector. It fails with `select_no_match` if nothing matches. It turns the cache off |
| `--links` | List the links of the page. With `--json` they come with the body in `links`. It turns the cache off |
| `--keep-title` | Put the page title at the top of the body as a heading |
| `--max-chars N`, `--token-budget N` | Limit the length of the body, in characters or in estimated tokens |
| `--prefer-markdown` | Ask the site for Markdown when it offers it |
| `--max-age-hours N` | Omitted: use the cache. Positive: only if that fresh. `0`: fetch again. `-1`: cache only |
| `--timeout-ms N` | Limit per page. The default is 30000 |
| `--cache-dir PATH`, `--no-cache` | Move the cache, or neither read nor write it |
| `--public-only` | Refuse connections to non-public addresses, and cached pages that were fetched without this check. It cannot be combined with a proxy |
| `--allow-private` | Cancel `--public-only`, for example to use a proxy |
| `--proxy URL` | Go through an `http`, `https`, `socks5` or `socks5h` proxy. Repeat it to rotate. A proxy that refuses, fails or does not answer is skipped for 60 seconds. The default is the comma-separated `ZRAWL_PROXIES` |
| `--header "Name: value"`, `--cookie "a=1; b=2"` | Send extra headers or cookies. Both turn the cache off |
| `--token-file HOST=PATH` | Send the token in this file to this host only, as `Authorization: Bearer`. A file with `Name: value` sends that header instead |
| `--method POST`, `--data BODY\|@PATH` | Send a POST request. JSON is recognised, anything else goes as a form |
| `--archive-fallback` | If the page is gone, cannot be reached or refuses, read the last copy in the Wayback Machine. For a paper, look for the open full text first. `source` is `archive` or `open_copy`, and the output names the date or the place. This sends the URL to archive.org, and for a paper its identifier to openalex.org and crossref.org |
| `--alternate` | Off by default. If the page refuses all three user agents, asks for a login or answers with an HTTP error, try up to two other versions of it: its AMP page, the copy in archive.ph, the page through Google Translate, then its print view. A page with too little text is tried only if it names an AMP page. `final_url` shows which address was read. This sends the URL to archive.ph and Google Translate, but only if you use neither `--header` nor `--cookie`, and the host is a name with a dot and no port, not an IP address. An internal name such as `wiki.corp.example` passes that check, and `--state-file` and `--public-only` do not stop it. It does nothing with `--tier`, `--select`, `--links`, `--wait-for`, `--format html` or POST |
| `--by-hand` | Open a Chrome window and wait, up to 180 seconds, while you pass the check yourself. Then read the page. It needs a desktop and one URL |
| `--state-file PATH` | Read cookies from this file and write them back after each page. The format is Playwright's `storageState`. It turns the cache off and cannot be combined with `--cookie` |
| `--no-js` | Skip the step that runs page scripts without a browser |
| `--no-daemon` | Do not use the shared background Chrome |
| `--wait-for SELECTOR` | Start in the browser and wait for a CSS selector. It fails with `timeout` if nothing matches. It turns the cache off |

`zrawl auto --help` prints the full list, in Japanese. `zrawl map` collects URLs from the links on the page and from the sitemaps of the site. It never starts a browser.

`--json` also reports the description, author, dates, canonical URL, language, site name and page type when the page states them. `paywalled` is `true` when the JSON-LD of the page says that it is not free to read (`isAccessibleForFree: false`). `false` means only that the page does not say so. A failure has its type in `error_kind`.

## Safety

- **Untrusted URLs.** Use `--public-only` whenever the URLs come from search results, web pages or an AI agent. It stops them from reaching your local network. It also never returns a cached page that an earlier run fetched without the option. It fetches that page again, or fails if the address is internal.
- **Secrets on the command line.** Other users of the machine can see command-line arguments. Put a proxy password in `ZRAWL_PROXIES` instead of `--proxy`, and an API token in a file for `--token-file`.
- **Batches.** With `--stdin`, `--header` and `--cookie` go to every site in the list.
- **State files.** A state file holds login cookies. Zrawl writes it with mode 0600, replaces it atomically and refuses a symbolic link. Do not let two commands write the same file at once, because the last one wins.

[SECURITY.md](SECURITY.md) describes what Zrawl protects and how to report a vulnerability.

## What Zrawl keeps between runs

- **Pages and cookies.** The cache holds pages and the cookies that a site issued after a browser check. `--no-cache` turns it off.
- **Public JSON addresses.** When a page that needed Chrome took most of its text from a public JSON address, Zrawl reads that address directly for the next 7 days, without your headers or cookies. If the answer has changed too much, it forgets the address. `--no-cache` turns this off too.
- **A background Chrome.** The first page that needs a browser starts one, and later commands share it. It exits after 60 seconds without use. Use `--no-daemon` to start a separate Chrome each time. `--stdin` and `--tier headed` always use their own.

Set `ZRAWL_CHROME_PATH` to choose the browser.

## Known limits

**Platform.** The measurements above come from Linux. macOS and Windows run the same tests, except the ones for parts that only Linux has. We have not measured their speed or how many sites they read. Two things differ there:

- There is no shared background Chrome, so every command that needs a browser starts its own.
- `--tier headed` runs Chrome in its headless mode with the GPU on, so that no window opens on your screen.

On Windows, `--token-file` cannot check that only you can read the file.

**Outside services.** Some readers depend on services that Zrawl does not control. When one fails, Zrawl tries the next step or returns a typed failure.

| Site | What it reads | What can break it |
|---|---|---|
| X | `api.fxtwitter.com`, then `api.vxtwitter.com` for posts. Both are third-party mirrors that are not run by X, and they see which post or profile you ask for | The mirror stops, changes its format or limits requests |
| Reddit | The JSON of `old.reddit.com`, with the user agents of link-preview bots (`Twitterbot`, `facebookexternalhit`, `Discordbot`) | Reddit stops answering those user agents, or limits requests |
| Stack Exchange | The official API without a key | 300 requests a day for each IP address. A question takes two |
| npm | The JSON of `registry.npmjs.org` and the README from `unpkg.com` | A package whose README has another name shows the copy in the registry, or none |
| e-Gov law search | The official API of `laws.e-gov.go.jp` | The API changes its format. Figures and forms are left out |

These readers do not receive your `--header`, `--cookie` and `--state-file` values. Add `--tier browser` to open the page itself with them.

**Bot checks.** When a site refuses, Zrawl asks again as Firefox and as Safari on an iPhone, and then opens the page in Chrome. It does not solve CAPTCHAs or click interactive challenges for you. A page that still refuses fails with `blocked`. Then `--archive-fallback` reads a public copy, and `--by-hand` lets you pass the check yourself. `--alternate` also tries up to two other versions of the page, such as its AMP page or a copy in archive.ph, before Chrome starts. Checks by DataDome pass on some runs and not on others.

**Missed goals.** Version 0.1.0 does not meet three of its own goals:

| Goal | Measured |
|---|---|
| 95% of the pages that need no Chrome finish within 2.5 seconds | 2.63 seconds. An X post and a Reddit thread with 22,710 comments took longer |
| At most 6 of 20 hard sites need Chrome on the first visit | 7. On the second visit it was 3 |
| No false success in WCXB | 20 of 1,497 pages in the dev split, 0 of 511 in the test split |

**Memory.** One heavy page in Chrome can use more than 512 MiB. Reuters used 558 MiB when an earlier version read it. All 12 later attempts were `blocked`, so we do not know whether it stays under 512 MiB now.

**Partial content.**

- X search, X lists and Reddit search need a login and always fail.
- Long Reddit threads and X conversations are not read to the end. The last line of the output then says how many comments or replies it holds.
- A list page that is read from its Atom or RSS feed holds only the entries of that feed. For a Qiita tag page that was 4 of 20.
- Shop, list and summary pages may return only a part of the text.

**Files.** PDFs that need a password, scans and damaged files fail with `unsupported_type`. When only some pages are scans, the output ends with a note that says how many. Zrawl does not read images.

**Proxies and sessions.** The browser steps cannot use `https` proxies and get only the cookies for the requested URL. Saved `localStorage` is kept but not used.

**Language.** The help text, the error messages and the notes that Zrawl adds to the output are in Japanese.

## Develop

```sh
./scripts/zig-safe build test
python3 scripts/check_docs.py
```

[CONTRIBUTING.md](CONTRIBUTING.md) has the steps for a change. The design documents are in Japanese. Start with [docs/PRINCIPLES.md](docs/PRINCIPLES.md), and see [docs/README.md](docs/README.md) for the list.

## License

The project code is BSD-3-Clause ([LICENSE](LICENSE)). The binary statically links lexbor, libcurl-impersonate with BoringSSL and other libraries, QuickJS-NG and SQLite. The PDF reader is derived from zpdf. No GPL or LGPL code is linked. [NOTICE](NOTICE) lists every component, `licenses/` holds the license texts, and `SBOM.cdx.json` is the software bill of materials.

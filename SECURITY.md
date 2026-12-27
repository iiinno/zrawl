# Security Policy

## Supported versions

Fixes go to the latest 0.1.x release and to the latest commit on `main`. Older commits get none.

## Reporting a vulnerability

Do **not** open a public issue. Open the repository's **Security** tab and choose **Report a vulnerability**. Include:

- the version or commit, and the `zrawl` command that shows the problem
- the smallest steps that reproduce it
- the impact, such as a `--public-only` bypass, a leaked credential or memory exhaustion

Remove real cookies, tokens and proxy passwords from the report.

## What Zrawl protects

### Your network

- **`--public-only`** refuses connections to loopback, private and link-local addresses in every step, including Chrome. It checks the address that is actually connected to, so a changed DNS answer does not get past it. It is off by default. Use it whenever the URLs come from search results, web pages or an AI agent.
- **The cache follows the same rule.** With `--public-only`, a URL that names an internal address fails with `invalid_url` before the cache is read. Every cached page records whether it was fetched with the option, and `--public-only` returns only pages that were. This also covers a host name that resolves to an internal address, `--max-age-hours -1` and the old copy that is returned when a fetch fails.
- **Redirects** from a public site to an internal address are refused by the HTTP client even without `--public-only`.
- **Page scripts** that run without a browser can reach other origins only at public addresses, even without `--public-only`. Through a proxy, Zrawl can refuse only the addresses that the URL itself shows to be internal.
- **Proxies** given with `--proxy` or `ZRAWL_PROXIES` resolve names themselves, so Zrawl cannot check the final address. It refuses to combine a proxy with `--public-only` unless `--allow-private` is also given, and that option turns the check off.

### Your credentials

- **TLS certificates** are always verified. No option turns this off.
- **`--header` and `--cookie`** are not sent to another origin after a redirect, except a `User-Agent` header. They are not sent to the public APIs that Zrawl reads for X, Reddit and similar sites, or to other origins that page scripts ask for. With `--stdin` they go to every site in the list.
- **`--token-file`** sends a token to one host over HTTPS only. The token does not go to another origin after a redirect, to a browser, to the public APIs or into the cache, and it is removed from the output if the site echoes it. A file that other users can read is refused.
- **The body of `--data`** is not sent again to another origin after a redirect.
- **`--archive-fallback`** sends the URL to archive.org, and the identifier of a paper to openalex.org and crossref.org, without your headers and cookies. It is off by default, and it skips internal hosts and hosts with a token.
- **Proxy passwords, headers and cookies** do not appear in the output or in error messages. Other users of the machine can see command-line arguments, so put proxy passwords in `ZRAWL_PROXIES`.
- **`--state-file`** is written with mode 0600 and replaced atomically. A symbolic link is refused. Each site gets only the cookies whose domain, path and `Secure` attribute match.

### Your files

- **Local files** are read only when they are named as an argument. A path in the list for `--stdin` is refused, so a list from a web page cannot reach your files. `--public-only` does not stop a file that you name yourself.

### What stays on disk

- **The cache** stores page text and the cookies that a site issued after a browser check. The files are readable only by their owner. `--no-cache` neither reads nor writes them. Pages fetched with `--header`, `--cookie` or `--state-file` are not cached, and cookies received through a proxy are not saved.
- **Chrome** runs with a temporary profile that only its owner can read. Zrawl deletes the profile when Chrome ends. Your own browser profile is not used.
- **The background Chrome** accepts commands only from the same user, through a socket with mode 0600.

## What Zrawl does not do

- It does not solve CAPTCHAs, click interactive challenges or call solving services. It returns a typed failure such as `blocked`. With `--by-hand` you pass the check yourself in a window.
- `--wrap-untrusted` marks where the text of a page begins and ends. It does not check the text.
- It does not make the content of a page safe. Treat the text of a page as untrusted input, above all when you pass it to an AI agent.

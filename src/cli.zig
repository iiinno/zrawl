//! コマンドラインの読み取りと、結果の書き出し。

const std = @import("std");
const headers = @import("headers.zig");
const proxy = @import("proxy.zig");
const query = @import("query.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

pub const default_timeout_ms: u32 = 30_000;
/// 人が窓に気付き、確認を済ませるまでの時間。
const by_hand_timeout_ms: u32 = 180_000;
/// `--query` で `--max-chars` を省いたときの上限。
pub const default_query_chars: usize = 3_000;
/// `zrawl map` で `--limit` を省いたときの上限。
pub const default_map_limit: usize = 100;
/// 一括取得で同時に取得するページの数。`--concurrency` で変えられる。
pub const default_concurrency = 4;
pub const max_concurrency = 16;

pub const usage =
    \\使い方: zrawl auto <URL か手元のファイル>… [オプション]
    \\        zrawl auto --stdin [オプション] < URL の一覧
    \\        zrawl map <URL> [--limit <N>] [オプション]
    \\                               サイトの URL を、サイトマップとページ内のリンクから集める
    \\        zrawl daemon status    常駐している Chrome の様子を出す
    \\        zrawl daemon stop      常駐している Chrome を終わらせる
    \\
    \\出力
    \\  --format md|json|text|html
    \\                         出力形式(既定 md)。--md、--json、--text とも書ける。html は届いたままの HTML
    \\  --fields <名前,…>      JSON に残す項目。形式を省くと JSON になる。ok と失敗の理由はいつも残る
    \\  --out <パス>           結果をファイルに書き、標準出力には 1 行の JSON の控えだけを出す
    \\  --wrap-untrusted       本文を <<<UNTRUSTED id=…>>> と <<<END UNTRUSTED id=…>>> で囲む
    \\  --keep-title           ページの題名を、本文の先頭に見出しとして置く(既定では JSON の title だけ)
    \\
    \\本文のどこを出すか(上の 6 つは 1 つだけ選べる)
    \\  --outline              節の番号・見出し・文字数の一覧だけを出す
    \\  --section <節>         番号(3、3,5、2-4)の節か、見出しにこの文字を含む節を出す
    \\                         見出しで選んだときは、下位の見出しの節も付ける
    \\  --query <語>           語に関係する段落と表の行だけを出す(既定で 3000 文字まで)
    \\  --tables               表だけを出す。text ではタブ区切り、JSON では tables に入る
    \\  --links                ページ内のリンクの一覧を出す。JSON では本文と一緒に links に入る
    \\  --select <セレクタ>    CSS セレクタに合う要素だけを本文にする。--links と同じく --no-cache になる
    \\  --max-chars <N>        本文を N 文字までにする
    \\  --token-budget <N>     本文を約 N トークンまでにする。段落、表の行、文の終わりで切る
    \\
    \\取得
    \\  --stdin                標準入力から 1 行に 1 つの URL を読む。空の行と # で始まる行は飛ばす
    \\                         引数に 2 つ以上書いたときと同じく、終わった順に 1 行に 1 つの JSON で出す
    \\  --concurrency <N>      一括取得で同時に取得する数。1 から 16(既定 4)
    \\  --checkpoint <パス>    一括取得で済んだ URL をこのファイルに書き足し、次の実行で飛ばす
    \\                         取れたものと、取り直しても同じ失敗(404 など)だけを済んだことにする
    \\  --method get|post      POST は HTTP の段だけで送り、キャッシュを使わない(既定 get)
    \\  --data <本文>          POST の本文。@パス ならファイルから読む。--method は省ける
    \\                         JSON なら application/json、ほかはフォームの形で送る
    \\  --tier auto|http|browser|headed
    \\                         使う取得段(既定 auto)
    \\  --timeout-ms <N>       1 ページの制限時間(既定 30000)
    \\  --prefer-markdown      Markdown で返せるサイトには Markdown を頼む
    \\  --wait-for <セレクタ>  ブラウザの段で、CSS セレクタに合う要素が現れるまで待つ
    \\  --header <名前: 値>    リクエストにヘッダを足す。何度でも書ける
    \\  --cookie <名前=値; …>  リクエストに Cookie を付ける
    \\  --state-file <パス>    Cookie をこのファイルから読み、取得の後に書き戻す
    \\                         形は Playwright の storageState。--cookie とは同時に使えない
    \\                         --wait-for からここまでを付けると --no-cache になる
    \\  --token-file <ホスト=パス>
    \\                         ファイルのトークンを、このホストへの https の要求にだけ付ける。何度でも書ける
    \\                         中身はトークンだけか「名前: 値」。本人だけが読めるファイル(chmod 600)に限る
    \\                         そのホストは HTTP の段だけで取り、キャッシュしない
    \\  --archive-fallback     消えたページと断られたページを、Wayback Machine の最後の写しから読む。論文なら、
    \\                         先に公開版の全文を探す。URL を archive.org、openalex.org、crossref.org に送る。
    \\                         写しの日付か、読んだ場所を必ず付ける
    \\  --by-hand              Chrome の窓を開き、本人が確認画面を済ませるのを待ってから読む(既定で 180 秒まで)。
    \\                         通った証しは残るので、同じサイトの次の取得は窓を開かずに済む
    \\  --alternate            断られたら、amp・印刷用・翻訳・アーカイブの写しも 2 つまで試す
    \\  --no-js                ページのスクリプトを、ブラウザを使わずに実行する段を飛ばす
    \\  --no-daemon            常駐している Chrome を使わず、取得のたびに起動する
    \\
    \\キャッシュ
    \\  --max-age-hours <N>    省略: キャッシュがあれば使う / 正: N 時間以内なら使う
    \\                         0: 必ず取得し直す / -1: キャッシュだけを使う
    \\  --cache-dir <パス>     キャッシュの置き場所
    \\  --no-cache             キャッシュを読まず、書かない
    \\
    \\接続先
    \\  --public-only          公開アドレス以外への接続を拒む。プロキシとは同時に使えない
    \\  --allow-private        --public-only を取り消す。プロキシは名前解決を肩代わりするので、
    \\                         両方を使うときは、これを付けて宛先を検査しないことを認める
    \\  --proxy <URL>          http、https、socks5、socks5h のプロキシを通す。ポートは省けない
    \\                         何度でも書ける。省略時は環境変数 ZRAWL_PROXIES(カンマ区切り)
    \\
    \\  --limit <N>            map で集める URL の数(既定 100)。map で使えるほかのオプションは、
    \\                         出力形式、--timeout-ms、--proxy、--public-only、--allow-private
    \\  -h, --help             この説明を表示する
    \\
    \\終了コード: 0 成功 / 1 ほかの失敗(404 など) / 2 使い方の誤り / 3 時間をおけば取れるかもしれない失敗
    \\            4 サイトの拒否 / 5 ログインが要る / 6 本文や、頼んだ部分がない
    \\            --stdin では、1 件でも失敗があれば 1。JSON では error_kind と retryable で見分ける
    \\
;

/// 本文のどこを出すか。
pub const View = union(enum) {
    full,
    outline,
    /// 節の番号の並びか、見出しの文字。`query.isSectionSpec` を通ったもの。
    section: []const u8,
    /// 表だけを出す。
    tables,
    query: []const u8,
    /// `Report.links` を出す。
    links,
};

pub const AutoOptions = struct {
    /// 取る URL か、手元のファイルのパス。一括取得のときは空。
    url: []const u8,
    /// 引数に 2 つ以上あったときの全部。どれも改行を含まない。
    urls: []const []const u8 = &.{},
    /// 一括取得で同時に取得する数。
    concurrency: usize = default_concurrency,
    /// 一括取得で済んだ URL を書き足すファイル。
    checkpoint: ?[]const u8 = null,
    /// あれば POST。`main` が読む前は `--data` に書かれたまま。秘密情報として扱う。
    post: ?[]const u8 = null,
    /// URL を標準入力から読む。`runBatch` に渡す。
    stdin: bool = false,
    view: View = .full,
    max_chars: ?usize = null,
    /// `query.estimateTokens` で数えた、本文の上限。
    token_budget: ?usize = null,
    /// JSON に残す項目。カンマ区切りで、どれも `json_fields` にある名前。
    fields: ?[]const u8 = null,
    /// 本文を、外から来た文章だと分かる目印で囲む。`boundary` は `main` が決める。
    wrap_untrusted: bool = false,
    boundary: []const u8 = "",
    /// 結果をこのファイルに書き、stdout には 1 行の控えだけを出す。
    out: ?[]const u8 = null,
    /// `Accept: text/markdown` を送る。
    prefer_markdown: bool = false,
    format: types.OutputFormat = .md,
    /// null は自動選択。
    tier: ?types.Tier = null,
    max_age: types.MaxAgePolicy = .any_age,
    timeout_ms: u32 = default_timeout_ms,
    /// null は既定の場所。
    cache_dir: ?[]const u8 = null,
    no_cache: bool = false,
    /// `--allow-private` を反映した後の値。true なら `proxies` は必ず空。
    public_only: bool = false,
    /// 認証情報を含むことがある。`headers`、`cookie` と同じく、出力やログに載せない。
    proxies: []const []const u8 = &.{},
    /// `Name: Value`。改行を含まず、名前も値も空でない。
    headers: []const []const u8 = &.{},
    cookie: ?[]const u8 = null,
    /// `state.zig` で読み書きする。パスは報告に出してよいが、中身は出さない。`cookie` とは併用しない。
    state_file: ?[]const u8 = null,
    token_files: []const TokenFile = &.{},
    /// 消えたページを Wayback Machine から読む。頼まれた URL を外へ送るので、既定では使わない。
    archive_fallback: bool = false,
    /// 窓を開き、利用者が確認画面を済ませるのを待つ。
    by_hand: bool = false,
    /// 断られたページで、同じ内容の軽い表現や写しも試す。
    alternate: bool = false,
    wait_for: ?[]const u8 = null,
    no_daemon: bool = false,
    /// 取得した HTML から、この CSS セレクタに合う要素だけを本文にする。空白だけではない。
    /// 本文に使った側が `Report.selected` を立てる。
    select: ?[]const u8 = null,
    /// `applyView` が処理する。抽出器に渡す必要はない。
    keep_title: bool = false,
    /// ブラウザを使わずにスクリプトを動かす段(Tier 1.5)を飛ばす。
    no_js: bool = false,

    /// 結果を 1 行に 1 つの JSON で出す取得か。
    pub fn isBatch(opts: AutoOptions) bool {
        return opts.stdin or opts.urls.len > 0;
    }

    pub fn style(opts: AutoOptions) Style {
        return .{ .format = opts.format, .fields = opts.fields, .boundary = if (opts.wrap_untrusted) opts.boundary else null };
    }
};

/// `host` は、URL のポートが既定と違うときは `:ポート` まで含む。
pub const TokenFile = struct {
    host: []const u8,
    path: []const u8,

    fn parse(value: []const u8) ?TokenFile {
        const host, const path = std.mem.cutScalar(u8, value, '=') orelse return null;
        if (host.len == 0 or path.len == 0) return null;
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-:", c) == null) return null;
        return .{ .host = host, .path = path };
    }
};

/// 結果の書き方。
pub const Style = struct {
    format: types.OutputFormat = .md,
    /// `AutoOptions.fields` と同じ。
    fields: ?[]const u8 = null,
    /// あれば、本文をこの番号の目印で囲む。
    boundary: ?[]const u8 = null,
};

pub const MapOptions = struct {
    limit: usize = default_map_limit,
    /// 取得の条件。`url` と出力形式もここに入る。必ず `no_cache` で、本文を選ぶ項目は既定のまま。
    fetch: AutoOptions,
};

pub const DaemonCommand = enum { status, stop };

pub const Command = union(enum) {
    help,
    auto: AutoOptions,
    map: MapOptions,
    daemon: DaemonCommand,
};

pub const ParseError = error{
    MissingCommand,
    UnknownCommand,
    UnknownOption,
    MissingValue,
    InvalidValue,
    UnexpectedArgument,
    MissingUrl,
    InvalidUrl,
    ConflictingOptions,
};

/// 引数の誤りを報告するための情報。`parseCommand` が失敗したときも埋まっている。
pub const Diagnostic = struct {
    /// 誤りのあった引数。引数の不足なら空。
    argument: []const u8 = "",
    /// 引数全体から読み取った出力形式。誤りを報告する形式に使う。
    format: types.OutputFormat = .md,
};

const Flag = enum {
    @"--format",
    @"--md",
    @"--json",
    @"--text",
    @"--tier",
    @"--max-age-hours",
    @"--timeout-ms",
    @"--cache-dir",
    @"--no-cache",
    @"--public-only",
    @"--allow-private",
    @"--proxy",
    @"--header",
    @"--cookie",
    @"--state-file",
    @"--wait-for",
    @"--no-daemon",
    @"--stdin",
    @"--outline",
    @"--section",
    @"--query",
    @"--max-chars",
    @"--prefer-markdown",
    @"--links",
    @"--select",
    @"--keep-title",
    @"--no-js",
    @"--limit",
    @"--tables",
    @"--token-budget",
    @"--fields",
    @"--wrap-untrusted",
    @"--out",
    @"--concurrency",
    @"--checkpoint",
    @"--method",
    @"--data",
    @"--token-file",
    @"--archive-fallback",
    @"--by-hand",
    @"--alternate",

    /// 値を誤りの報告に載せてはいけないか。
    fn isSecret(flag: Flag) bool {
        return switch (flag) {
            .@"--proxy", .@"--header", .@"--cookie", .@"--data" => true,
            else => false,
        };
    }

    fn worksWith(flag: Flag, command: PageCommand) bool {
        return switch (flag) {
            .@"--format", .@"--md", .@"--json", .@"--text", .@"--timeout-ms", .@"--public-only", .@"--allow-private", .@"--proxy" => true,
            .@"--limit" => command == .map,
            else => command == .auto,
        };
    }
};

/// URL を取るサブコマンド。
const PageCommand = enum { auto, map };

/// `--tier` に書ける値。`types.Tier` に増えた段を、使い方に載せないまま受け付けない。
const TierChoice = enum { auto, http, browser, headed };

/// `--proxy` を省いたときに読む環境変数。
pub const proxies_env = "ZRAWL_PROXIES";

/// `args` は実行ファイル名を除いた引数、`env_proxies` は環境変数 `proxies_env` の値。
/// 返り値の文字列は `args` か `env_proxies` を指し、`proxies` と `headers` の配列は `arena` が持つ。
/// `diag.argument` に、プロキシ、ヘッダ、Cookie の値は入らない。
pub fn parseCommand(arena: Allocator, args: []const [:0]const u8, env_proxies: ?[]const u8, diag: *Diagnostic) (ParseError || Allocator.Error)!Command {
    diag.* = .{ .format = requestedFormat(args) };
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
    }
    if (args.len == 0) return error.MissingCommand;
    diag.argument = if (std.mem.startsWith(u8, args[0], "-")) flagName(args[0]) else args[0];
    if (std.mem.eql(u8, args[0], "daemon")) return .{ .daemon = try parseDaemon(args[1..], diag) };
    const command = std.meta.stringToEnum(PageCommand, args[0]) orelse return error.UnknownCommand;

    var limit: usize = default_map_limit;
    var opts: AutoOptions = .{ .url = "" };
    var format: ?types.OutputFormat = null;
    var allow_private = false;
    var proxies: std.ArrayList([]const u8) = .empty;
    var header_lines: std.ArrayList([]const u8) = .empty;
    // 引用符を忘れた `--header Authorization: Bearer x` では、秘密の値が後ろの引数にこぼれる。
    var after_secret = false;
    var targets: std.ArrayList([]const u8) = .empty;
    var token_files: std.ArrayList(TokenFile) = .empty;
    var method: ?enum { get, post } = null;
    // 保存したページには、ほかのヘッダや Cookie で取ったもの、要素を待たずに取ったものが混ざる。
    // 保存するのは本文の Markdown だけなので、HTML から選び直すことも、リンクを集めることもできない。
    var uncacheable: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        diag.argument = arg;
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (after_secret) diag.argument = "";
            if (command == .map and opts.url.len != 0) return error.UnexpectedArgument;
            // 一括取得では 1 行に 1 つとして読む。
            if (!isHttpUrl(arg) and (command == .map or after_secret or std.mem.find(u8, arg, "://") != null or hasControl(arg))) return error.InvalidUrl;
            if (opts.url.len == 0) {
                opts.url = arg;
            } else {
                if (targets.items.len == 0) try targets.append(arena, opts.url);
                try targets.append(arena, arg);
            }
            continue;
        }
        const name, const inline_value = splitFlag(arg);
        const flag = std.meta.stringToEnum(Flag, name) orelse {
            diag.argument = if (after_secret and !std.mem.startsWith(u8, arg, "--")) "" else flagName(arg);
            return error.UnknownOption;
        };
        if (!flag.worksWith(command)) {
            diag.argument = name;
            return error.UnknownOption;
        }
        if (flag.isSecret()) {
            diag.argument = name;
            after_secret = true;
        }
        switch (flag) {
            .@"--by-hand", .@"--alternate", .@"--archive-fallback", .@"--tables", .@"--wrap-untrusted", .@"--md", .@"--json", .@"--text", .@"--no-cache", .@"--public-only", .@"--allow-private", .@"--no-daemon", .@"--stdin", .@"--outline", .@"--prefer-markdown", .@"--links", .@"--keep-title", .@"--no-js" => {
                if (inline_value != null) return error.InvalidValue;
                switch (flag) {
                    .@"--md" => format = .md,
                    .@"--json" => format = .json,
                    .@"--text" => format = .text,
                    .@"--no-cache" => opts.no_cache = true,
                    .@"--public-only" => opts.public_only = true,
                    .@"--allow-private" => allow_private = true,
                    .@"--no-daemon" => opts.no_daemon = true,
                    .@"--stdin" => opts.stdin = true,
                    .@"--outline" => try setView(&opts, .outline),
                    .@"--tables" => try setView(&opts, .tables),
                    .@"--archive-fallback" => opts.archive_fallback = true,
                    .@"--by-hand" => opts.by_hand = true,
                    .@"--alternate" => opts.alternate = true,
                    .@"--wrap-untrusted" => opts.wrap_untrusted = true,
                    .@"--prefer-markdown" => opts.prefer_markdown = true,
                    .@"--links" => {
                        try setView(&opts, .links);
                        uncacheable = name;
                    },
                    .@"--keep-title" => opts.keep_title = true,
                    .@"--no-js" => opts.no_js = true,
                    else => unreachable,
                }
            },
            .@"--format", .@"--tier", .@"--max-age-hours", .@"--timeout-ms", .@"--cache-dir", .@"--section", .@"--query", .@"--max-chars", .@"--proxy", .@"--header", .@"--cookie", .@"--state-file", .@"--wait-for", .@"--select", .@"--limit", .@"--token-budget", .@"--fields", .@"--out", .@"--concurrency", .@"--checkpoint", .@"--method", .@"--data", .@"--token-file" => {
                const value = inline_value orelse value: {
                    i += 1;
                    if (i == args.len) return error.MissingValue;
                    break :value args[i];
                };
                switch (flag) {
                    .@"--format" => format = std.meta.stringToEnum(types.OutputFormat, value) orelse return error.InvalidValue,
                    .@"--tier" => opts.tier = switch (std.meta.stringToEnum(TierChoice, value) orelse return error.InvalidValue) {
                        .auto => null,
                        inline else => |tier| @field(types.Tier, @tagName(tier)),
                    },
                    .@"--max-age-hours" => {
                        const hours = std.fmt.parseInt(i64, value, 10) catch return error.InvalidValue;
                        opts.max_age = types.MaxAgePolicy.fromHours(hours) catch return error.InvalidValue;
                    },
                    .@"--timeout-ms" => {
                        opts.timeout_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidValue;
                        if (opts.timeout_ms == 0) return error.InvalidValue;
                    },
                    .@"--cache-dir" => {
                        if (value.len == 0) return error.InvalidValue;
                        opts.cache_dir = value;
                    },
                    .@"--section" => {
                        if (!query.isSectionSpec(value)) return error.InvalidValue;
                        try setView(&opts, .{ .section = value });
                    },
                    .@"--token-budget" => opts.token_budget = try parseCount(value),
                    .@"--fields" => {
                        if (!areFields(value)) return error.InvalidValue;
                        opts.fields = value;
                    },
                    .@"--out" => {
                        if (value.len == 0) return error.InvalidValue;
                        opts.out = value;
                    },
                    .@"--query" => {
                        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidValue;
                        try setView(&opts, .{ .query = value });
                    },
                    .@"--max-chars" => opts.max_chars = try parseCount(value),
                    .@"--limit" => limit = try parseCount(value),
                    .@"--concurrency" => {
                        opts.concurrency = try parseCount(value);
                        if (opts.concurrency > max_concurrency) return error.InvalidValue;
                    },
                    .@"--checkpoint" => {
                        if (value.len == 0) return error.InvalidValue;
                        opts.checkpoint = value;
                    },
                    .@"--method" => method = if (std.ascii.eqlIgnoreCase(value, "get")) .get else if (std.ascii.eqlIgnoreCase(value, "post")) .post else return error.InvalidValue,
                    // トークンそのものを書いてしまったかもしれないので、値は報告に載せない。
                    .@"--token-file" => {
                        diag.argument = name;
                        try token_files.append(arena, TokenFile.parse(value) orelse return error.InvalidValue);
                    },
                    .@"--data" => {
                        opts.post = value;
                        uncacheable = name;
                    },
                    .@"--select" => {
                        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidValue;
                        opts.select = value;
                        uncacheable = name;
                    },
                    .@"--proxy" => {
                        _ = proxy.parse(value) catch return error.InvalidValue;
                        try proxies.append(arena, value);
                    },
                    .@"--header" => {
                        if (!isHeader(value)) return error.InvalidValue;
                        try header_lines.append(arena, value);
                        uncacheable = name;
                    },
                    .@"--cookie" => {
                        if (!isCookie(value)) return error.InvalidValue;
                        opts.cookie = value;
                        uncacheable = name;
                    },
                    .@"--state-file" => {
                        if (value.len == 0) return error.InvalidValue;
                        opts.state_file = value;
                        uncacheable = name;
                    },
                    .@"--wait-for" => {
                        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidValue;
                        opts.wait_for = value;
                        uncacheable = name;
                    },
                    else => unreachable,
                }
            },
        }
    }
    if (opts.fields != null) {
        // 項目を選べるのは JSON だけなので、形式を書いていなければ JSON にする。
        if (format orelse .json != .json) {
            diag.argument = "--fields";
            return error.ConflictingOptions;
        }
        format = .json;
    }
    if (format == .html) {
        // 本文を作らないので、本文から選ぶものとは両立しない。
        diag.argument = "--format";
        if (opts.view != .full or opts.select != null or opts.max_chars != null or opts.token_budget != null) return error.ConflictingOptions;
        uncacheable = "--format";
        if (command == .map) return error.InvalidValue;
    }
    if (method == .post) {
        opts.post = opts.post orelse "";
        uncacheable = uncacheable orelse "--method";
    }
    opts.urls = targets.items;
    if (opts.stdin) {
        diag.argument = "--stdin";
        if (opts.url.len != 0) return error.ConflictingOptions;
    } else {
        diag.argument = "";
        if (opts.url.len == 0) return error.MissingUrl;
        // 済んだ URL を飛ばすのは一括取得だけ。1 つだけ渡されても、同じ形で答える。
        if (opts.checkpoint != null and opts.urls.len == 0) {
            try targets.append(arena, opts.url);
            opts.urls = targets.items;
        }
    }
    if (opts.isBatch()) {
        if (!opts.stdin) {
            opts.url = "";
            diag.argument = "複数の URL";
        }
        if (format orelse .json != .json or opts.post != null) return error.ConflictingOptions;
        opts.format = .json;
    } else opts.format = format orelse .md;
    if (opts.post != null) {
        diag.argument = "--data";
        // 本文を送れるのは HTTP の段だけ。ほかの段で開き直すと、送っていないページを返してしまう。
        if (method == .get or opts.wait_for != null or (opts.tier != null and opts.tier.? != .http)) return error.ConflictingOptions;
        opts.tier = .http;
    }
    if (uncacheable != null or command == .map) opts.no_cache = true;
    if (opts.no_cache and opts.max_age == .cache_only) {
        diag.argument = uncacheable orelse "--no-cache";
        return error.ConflictingOptions;
    }
    // 同じ名前の Cookie のどちらを送るかを、黙って決めない。
    if (opts.state_file != null and opts.cookie != null) {
        diag.argument = "--state-file";
        return error.ConflictingOptions;
    }
    if (opts.by_hand) {
        diag.argument = "--by-hand";
        // 窓は 1 つずつ開く。自動で試す段は、本人を待たせるだけになる。
        if (opts.isBatch() or opts.tier != null or opts.max_age == .cache_only) return error.ConflictingOptions;
        opts.tier = .headed;
        opts.max_age = .refetch;
        opts.no_daemon = true;
        if (opts.timeout_ms == default_timeout_ms) opts.timeout_ms = by_hand_timeout_ms;
    }
    if (opts.wait_for != null and opts.tier == .http) {
        diag.argument = "--wait-for";
        return error.ConflictingOptions;
    }

    opts.proxies = proxies.items;
    var proxy_source: []const u8 = "--proxy";
    if (opts.proxies.len == 0) if (env_proxies) |text| {
        proxy_source = proxies_env;
        opts.proxies = try proxy.splitList(arena, text);
        for (opts.proxies) |url| _ = proxy.parse(url) catch {
            diag.argument = proxies_env;
            return error.InvalidValue;
        };
    };
    opts.headers = header_lines.items;
    opts.token_files = token_files.items;
    if (allow_private) opts.public_only = false;
    // 名前解決がプロキシに移ると、宛先が公開アドレスかを確かめられない。守れない約束はしない。
    if (opts.public_only and opts.proxies.len != 0) {
        diag.argument = proxy_source;
        return error.ConflictingOptions;
    }
    return switch (command) {
        .auto => .{ .auto = opts },
        .map => .{ .map = .{ .limit = limit, .fetch = opts } },
    };
}

fn parseDaemon(args: []const [:0]const u8, diag: *Diagnostic) ParseError!DaemonCommand {
    if (args.len == 0) return error.MissingCommand;
    diag.argument = flagName(args[0]);
    const command = std.meta.stringToEnum(DaemonCommand, args[0]) orelse return error.UnknownCommand;
    if (args.len > 1) {
        diag.argument = flagName(args[1]);
        return error.UnexpectedArgument;
    }
    return command;
}

/// 本文の選び方は 1 つしか指定できない。
fn setView(opts: *AutoOptions, view: View) ParseError!void {
    if (opts.view != .full) return error.ConflictingOptions;
    opts.view = view;
}

fn areFields(value: []const u8) bool {
    var names = std.mem.splitScalar(u8, value, ',');
    while (names.next()) |name| {
        for (json_fields) |known| {
            if (std.mem.eql(u8, known, std.mem.trim(u8, name, " "))) break;
        } else return false;
    }
    return true;
}

fn parseCount(value: []const u8) ParseError!usize {
    const n = std.fmt.parseInt(usize, value, 10) catch return error.InvalidValue;
    return if (n == 0) error.InvalidValue else n;
}

fn splitFlag(arg: []const u8) struct { []const u8, ?[]const u8 } {
    const name, const value = std.mem.cut(u8, arg, "=") orelse return .{ arg, null };
    return .{ name, value };
}

/// 誤りの報告に載せる名前。打ち間違えた `--proxi=http://…` や `--proxyhttp://…` の値は落とす。
fn flagName(arg: []const u8) []const u8 {
    for (arg, 0..) |byte, i| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return arg[0..i];
    }
    return arg;
}

fn isHeader(value: []const u8) bool {
    const header = headers.parse(value) catch return false;
    // libcurl は値が空の行を「このヘッダを送らない」という指示として読む。
    return header.value.len != 0;
}

fn isCookie(value: []const u8) bool {
    if (hasControl(value)) return false;
    var pairs = std.mem.splitScalar(u8, value, ';');
    var count: usize = 0;
    while (pairs.next()) |raw| {
        const pair = std.mem.trim(u8, raw, " \t");
        if (pair.len == 0) continue;
        if ((std.mem.findScalar(u8, pair, '=') orelse 0) == 0) return false;
        count += 1;
    }
    return count != 0;
}

fn hasControl(value: []const u8) bool {
    for (value) |byte| if (std.ascii.isControl(byte) and byte != '\t') return true;
    return false;
}

fn requestedFormat(args: []const [:0]const u8) types.OutputFormat {
    var format: types.OutputFormat = .md;
    for (args, 0..) |arg, i| {
        const name, const inline_value = splitFlag(arg);
        switch (std.meta.stringToEnum(Flag, name) orelse continue) {
            .@"--md" => format = .md,
            .@"--json" => format = .json,
            .@"--text" => format = .text,
            // 1 行ずつ JSON を読む相手には、誤りも JSON で返す。
            .@"--stdin" => return .json,
            .@"--format" => {
                const value = inline_value orelse if (i + 1 < args.len) args[i + 1] else continue;
                format = std.meta.stringToEnum(types.OutputFormat, value) orelse continue;
            },
            else => {},
        }
    }
    return format;
}

/// http か https の URL か。`AutoOptions.url` がこれでなければ、手元のファイルのパス。
pub fn isHttpUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const known = std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "https");
    return known and hostOf(url) != null;
}

/// 出力に載せる失敗の種類。取得の失敗に、取得の外で起きる失敗を足したもの。
pub const ErrorKind = enum {
    blocked,
    /// ログインの画面が返った。
    needs_login,
    thin,
    empty,
    timeout,
    network_error,
    invalid_url,
    unsupported_type,
    /// サイトが 4xx などの失敗を返した。
    http_error,
    /// `--max-age-hours -1` でキャッシュが無かった。
    cache_miss,
    /// `--section` に合う節がない。
    section_not_found,
    /// `--tables` を付けたが、表がない。
    no_tables,
    /// `--select` に合う要素がない。
    select_no_match,
    usage,
    internal,

    pub fn fromFail(kind: types.FailKind) ?ErrorKind {
        return switch (kind) {
            .none => null,
            inline else => |k| @field(ErrorKind, @tagName(k)),
        };
    }
};

pub const Link = struct { url: []const u8, text: []const u8 = "" };

/// ページが自分について書いていること。書いていない項目は null にし、推測で埋めない。
pub const Metadata = struct {
    description: ?[]const u8 = null,
    author: ?[]const u8 = null,
    published_at: ?[]const u8 = null,
    modified_at: ?[]const u8 = null,
    canonical_url: ?[]const u8 = null,
    language: ?[]const u8 = null,
    site_name: ?[]const u8 = null,
    /// `metadata.PageType` の名前か、`literal_page_type`。
    page_type: ?[]const u8 = null,
    /// ページ内のリンクの数。`--links` がなくても入る。
    links_count: ?usize = null,
};

/// 検索ツール(ZigXNG の JSONL など)から `--stdin` 経由で引き継いだ情報。
pub const SearchMeta = struct {
    rank: ?usize = null,
    engines: ?[]const []const u8 = null,
    snippet: ?[]const u8 = null,
    published_at: ?[]const u8 = null,
};

/// 本文が Markdown ではなく、届いた文字そのものであることを表す `page_type`。
pub const literal_page_type = "text";

pub const Report = struct {
    url: []const u8,
    final_url: ?[]const u8 = null,
    /// null は本文を得られなかったこと、つまり失敗を表す。
    source: ?types.CacheSource = null,
    tier: ?types.Tier = null,
    status: ?u16 = null,
    elapsed_ms: u64 = 0,
    title: []const u8 = "",
    markdown: []const u8 = "",
    /// サイトが Markdown で返した本文を、変換せずに使った。
    negotiated_markdown: bool = false,
    /// 文字数の上限のために `markdown` を削った。
    truncated: bool = false,
    /// `--query` を指定したときだけ入る。false なら `markdown` はページの先頭。
    query_matched: ?bool = null,
    attempts: []const types.Attempt = &.{},
    /// 本文があるときは、期限切れのキャッシュを返す理由か、`--state-file` に保存できなかったこと。
    error_kind: ?ErrorKind = null,
    error_message: ?[]const u8 = null,
    waf_vendor: types.WafVendor = .none,
    metadata: Metadata = .{},
    /// `--links` を指定したときだけ入れる。リンクのないページでは空の配列。
    links: ?[]const Link = null,
    /// `markdown` は `--select` に合った要素だけのもの。
    selected: bool = false,
    /// サイトが、要求を減らすよう求めている。
    rate_limited: bool = false,
    /// 失敗したときに、サイトが代わりに返した文章の先頭。
    body_excerpt: ?[]const u8 = null,
    /// `--tables` を指定したときだけ入る。
    tables: ?[]const query.Table = null,
    /// `--format html` を指定したときだけ入る、届いたままの HTML。
    html: ?[]const u8 = null,
    /// `source` が `archive` のときの写しの日時(ISO 8601)。
    archived_at: ?[]const u8 = null,
    /// `source` が `archive` か `open_copy` のときの、本文を読んだ場所。
    archive_url: ?[]const u8 = null,
    /// `--stdin` に検索結果の JSONL を渡したときだけ入る、検索元の順位や抜粋。
    search: ?SearchMeta = null,
    /// JSON-LD に、無料では読めないと書いてある。本文を得られなかったときは、頼まれたページのもの。
    paywalled: bool = false,

    pub fn ok(report: Report) bool {
        return report.source != null;
    }

    /// 同じ指定で、時間をおいてもう一度頼む価値のある失敗か。
    pub fn retryable(report: Report) bool {
        if (report.ok()) return false;
        return report.rate_limited or switch (report.error_kind orelse return false) {
            .timeout, .network_error => true,
            .http_error => report.status == null or report.status.? >= 500,
            else => false,
        };
    }

    /// 呼び出し側が、次に何をすればよいかを見分ける番号。使い方の「終了コード」と同じ。
    pub fn exitCode(report: Report) u8 {
        if (report.ok()) return 0;
        if (report.retryable()) return 3;
        return switch (report.error_kind orelse .internal) {
            .usage, .invalid_url => 2,
            .blocked => 4,
            .needs_login => 5,
            .thin, .empty, .section_not_found, .no_tables, .select_no_match => 6,
            .timeout, .network_error, .http_error, .unsupported_type, .cache_miss, .internal => 1,
        };
    }
};

/// 引数の誤りを結果の形にする。`message_buf` は書き出しが終わるまで生かしておくこと。
pub fn usageReport(err: ParseError, diag: Diagnostic, message_buf: []u8) Report {
    const reason = switch (err) {
        error.MissingCommand => "サブコマンドがありません",
        error.UnknownCommand => "知らないサブコマンドです",
        error.UnknownOption => "知らないオプションです",
        error.MissingValue => "値がありません",
        error.InvalidValue => "値が正しくありません",
        error.UnexpectedArgument => "余分な引数です",
        error.MissingUrl => "URL がありません",
        error.InvalidUrl => "http または https の URL ではありません",
        error.ConflictingOptions => "ほかの指定と同時に使えません",
    };
    const message = if (diag.argument.len == 0)
        reason
    else
        std.fmt.bufPrint(message_buf, "{s}: {s}", .{ reason, diag.argument }) catch reason;
    return .{
        .url = if (err == error.InvalidUrl) diag.argument else "",
        .error_kind = if (err == error.InvalidUrl) .invalid_url else .usage,
        .error_message = message,
    };
}

/// 取得した本文から、`opts` で頼まれた部分だけを残す。失敗した結果はそのまま返す。
/// 返り値の文字列は `arena` か `report` を指す。
pub fn applyView(arena: Allocator, report: Report, opts: AutoOptions) Allocator.Error!Report {
    if (!report.ok()) return report;
    // PDF やキャッシュなど HTML のない本文では、頼まれたものを作れない。ページ全体を成功として返さない。
    if (opts.select != null and !report.selected) return unsupported(report, "この本文には --select を使えません");
    if (opts.view == .links and report.links == null) return unsupported(report, "この本文からはリンクを集められません");
    if (opts.format == .html and report.html == null) return unsupported(report, "この本文には HTML がありません");
    var result = report;
    if (opts.wrap_untrusted) result.markdown = try query.breakMarkers(arena, report.markdown);
    if (opts.keep_title) result.markdown = try withTitle(arena, report.title, result.markdown);
    switch (opts.view) {
        .full, .links => {},
        .outline => result.markdown = try query.formatOutline(arena, result.markdown),
        .section => |spec| result.markdown = query.extractSections(arena, result.markdown, spec) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SectionNotFound => return withoutPart(report, .section_not_found, try std.fmt.allocPrint(arena, "--section に合う節がありません: {s}(節は {d} 個)", .{
                spec, (try query.splitSections(arena, result.markdown)).len,
            })),
        },
        .tables => {
            const all = try query.extractTables(arena, result.markdown);
            if (all.len == 0) return withoutPart(report, .no_tables, "本文に表がありません");
            const kept = try query.clipTables(arena, all, opts.max_chars orelse std.math.maxInt(usize), opts.token_budget orelse std.math.maxInt(usize));
            result.tables = kept.tables;
            result.truncated = kept.truncated;
            result.markdown = "";
            return result;
        },
        .query => |words| {
            const room = opts.max_chars orelse if (opts.token_budget) |tokens| query.charsForTokens(result.markdown, tokens) else default_query_chars;
            const excerpt = try query.extractByQuery(arena, result.markdown, words, room);
            result.markdown = excerpt.text;
            result.truncated = excerpt.truncated;
            result.query_matched = excerpt.matched;
        },
    }
    const whole = result.markdown;
    if (opts.max_chars) |max_chars| result.markdown = query.truncate(whole, max_chars);
    if (opts.token_budget) |tokens| result.markdown = try query.truncateToTokens(arena, result.markdown, tokens);
    if (result.markdown.len < whole.len) result.truncated = true;
    return result;
}

/// ページは取れたが、頼まれた部分がない。
fn withoutPart(report: Report, kind: ErrorKind, message: []const u8) Report {
    var result = report;
    result.source = null;
    result.markdown = "";
    result.error_kind = kind;
    result.error_message = message;
    return result;
}

fn unsupported(report: Report, message: []const u8) Report {
    var result = withoutPart(report, .unsupported_type, message);
    result.links = null;
    return result;
}

/// 本文が題名の見出しで始まっていなければ、先頭に `# 題名` を足す。
fn withTitle(arena: Allocator, title: []const u8, markdown: []const u8) Allocator.Error![]const u8 {
    const heading = try plainWords(arena, title, false);
    if (heading.len == 0) return markdown;
    const body = std.mem.trimStart(u8, markdown, "\r\n");
    const first_line = body[0 .. std.mem.findScalar(u8, body, '\n') orelse body.len];
    if (std.mem.startsWith(u8, first_line, "#")) {
        const present = try plainWords(arena, stripBlockMarker(first_line), true);
        // `<title>` の後ろには、サイト名がよく付く。
        if (present.len > 0 and std.mem.startsWith(u8, heading, present)) return markdown;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "# ");
    for (heading) |c| {
        if (std.mem.findScalar(u8, "\\`*_[]<", c) != null) try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.print(arena, "\n\n{s}", .{body});
    return out.items;
}

/// 空白を 1 つにまとめた 1 行。`is_markdown` なら、強調やリンクの記号も外す。
fn plainWords(arena: Allocator, text: []const u8, is_markdown: bool) Allocator.Error![]const u8 {
    var plain: Writer.Allocating = .init(arena);
    if (is_markdown) query.writeInlineText(&plain.writer, text) catch return error.OutOfMemory;
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, if (is_markdown) plain.written() else text, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

pub const BatchSummary = struct {
    total: usize = 0,
    failed: usize = 0,
    /// 書き出したバイト数。
    bytes: usize = 0,
    /// 前の実行で済んでいたので、飛ばした数。
    skipped: usize = 0,

    pub fn exitCode(summary: BatchSummary) u8 {
        return if (summary.failed == 0) 0 else 1;
    }
};

pub const BatchError = Allocator.Error || Io.Cancelable || error{ ReadFailed, WriteFailed };

/// `--checkpoint` のファイルの中身。
pub const Ledger = struct {
    /// 前の実行までに済んだ URL。
    done: *const std.StringHashMapUnmanaged(void),
    /// 済んだ URL を、結果を出し終えてから書き足す。
    out: *Writer,

    /// 取り直しても同じ結果になるものだけを、済んだことにする。
    fn settles(report: Report) bool {
        if (report.ok()) return report.error_kind == null or report.source.?.isElsewhere();
        return !report.retryable() and switch (report.error_kind orelse .internal) {
            .http_error, .invalid_url, .unsupported_type, .section_not_found, .no_tables, .select_no_match => true,
            else => false,
        };
    }
};

/// 一括取得の本体。`input` の URL を最大 `workers` 件ずつ取得し、終わった順に 1 行の JSON で出す。
/// 1 行ごとに flush する。空行と `#` で始まる行は飛ばし、URL でない行は `invalid_url` の結果にする。
/// 手元のファイルは、引数に書かれたときだけ読む。標準入力の一覧は、外から来たものかもしれない。
/// `fetchOne` は複数のスレッドから同時に呼ばれる。渡す `opts` には URL が入っている。
/// `gpa` はスレッドセーフであること。`input` のバッファより長い行は URL として読まない。
pub fn runBatch(
    gpa: Allocator,
    io: Io,
    input: *Io.Reader,
    out: *Writer,
    opts: AutoOptions,
    workers: usize,
    ledger: ?Ledger,
    context: anytype,
    comptime fetchOne: fn (@TypeOf(context), Allocator, AutoOptions) Report,
) BatchError!BatchSummary {
    const Batch = struct {
        gpa: Allocator,
        io: Io,
        input: *Io.Reader,
        input_lock: Io.Mutex = .init,
        out: *Writer,
        /// 書きかけの 1 行。
        line: Writer.Allocating,
        opts: AutoOptions,
        ledger: ?Ledger,
        /// `input_lock` が守る。
        skipped: usize = 0,
        context: @TypeOf(context),
        /// `out`、`line`、`summary`、`failure` を守る。
        output_lock: Io.Mutex = .init,
        summary: BatchSummary = .{},
        failure: ?BatchError = null,
        stopped: std.atomic.Value(bool) = .init(false),

        const Batch = @This();
        const Line = union(enum) { entry: BatchEntry, too_long };

        fn work(batch: *Batch) void {
            var arena: std.heap.ArenaAllocator = .init(batch.gpa);
            defer arena.deinit();
            while (batch.step(arena.allocator())) |more| {
                if (!more) return;
                _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
            } else |err| {
                batch.stopped.store(true, .release);
                batch.output_lock.lockUncancelable(batch.io);
                defer batch.output_lock.unlock(batch.io);
                if (batch.failure == null) batch.failure = err;
            }
        }

        fn step(batch: *Batch, arena: Allocator) BatchError!bool {
            const line = try batch.nextLine(arena) orelse return false;
            var report: Report = switch (line) {
                .too_long => .{ .url = "", .error_kind = .invalid_url, .error_message = "行が長すぎます" },
                .entry => |entry| if (isHttpUrl(entry.url) or batch.opts.urls.len > 0) fetched: {
                    var one = batch.opts;
                    one.url = entry.url;
                    break :fetched try applyView(arena, fetchOne(batch.context, arena, one), one);
                } else .{ .url = entry.url, .error_kind = .invalid_url, .error_message = "http または https の URL ではありません" },
            };
            if (line == .entry) report.search = line.entry.search;
            try batch.output_lock.lock(batch.io);
            defer batch.output_lock.unlock(batch.io);
            // 途中で切れた行の後ろに書き足さない。
            if (batch.stopped.load(.acquire)) return false;
            errdefer batch.stopped.store(true, .release);
            batch.line.clearRetainingCapacity();
            writeJsonLine(&batch.line.writer, batch.opts.style(), report) catch return error.OutOfMemory;
            try batch.out.writeAll(batch.line.written());
            try batch.out.flush();
            batch.summary.total += 1;
            batch.summary.bytes += batch.line.written().len;
            if (!report.ok()) batch.summary.failed += 1;
            if (batch.ledger) |kept| if (line == .entry and Ledger.settles(report)) {
                try kept.out.print("{s}\n", .{line.entry.url});
                try kept.out.flush();
            };
            return true;
        }

        fn nextLine(batch: *Batch, arena: Allocator) BatchError!?Line {
            try batch.input_lock.lock(batch.io);
            defer batch.input_lock.unlock(batch.io);
            while (!batch.stopped.load(.acquire)) {
                const raw = batch.input.takeDelimiter('\n') catch |err| switch (err) {
                    error.ReadFailed => return error.ReadFailed,
                    error.StreamTooLong => {
                        _ = batch.input.discardDelimiterInclusive('\n') catch |e| switch (e) {
                            error.ReadFailed => return error.ReadFailed,
                            error.EndOfStream => {},
                        };
                        return .too_long;
                    },
                } orelse return null;
                const trimmed = std.mem.trim(u8, raw, " \t\r");
                if (trimmed.len == 0 or trimmed[0] == '#') continue;
                const entry: BatchEntry = if (trimmed[0] == '{') switch (try parseStdinJson(arena, trimmed)) {
                    .skip => continue,
                    .entry => |e| e,
                    .invalid => .{ .url = try arena.dupe(u8, trimmed) },
                } else .{ .url = try arena.dupe(u8, trimmed) };
                if (batch.ledger) |kept| if (kept.done.contains(entry.url)) {
                    batch.skipped += 1;
                    continue;
                };
                return .{ .entry = entry };
            }
            return null;
        }
    };

    var batch: Batch = .{ .gpa = gpa, .io = io, .input = input, .out = out, .line = .init(gpa), .opts = opts, .ledger = ledger, .context = context };
    defer batch.line.deinit();
    var group: Io.Group = .init;
    for (0..workers) |started| {
        group.concurrent(io, Batch.work, .{&batch}) catch {
            // スレッドを作れないときは、ここで順に処理する。
            if (started == 0) batch.work();
            break;
        };
    }
    try group.await(io);
    if (batch.failure) |err| return err;
    batch.summary.skipped = batch.skipped;
    return batch.summary;
}

const BatchEntry = struct {
    url: []const u8,
    search: ?SearchMeta = null,
};

const StdinJson = union(enum) {
    skip,
    entry: BatchEntry,
    invalid,
};

/// `--stdin` に渡された JSONL の 1 行(ZigXNG の `result` / `meta` など)を解釈する。
fn parseStdinJson(arena: Allocator, line: []const u8) Allocator.Error!StdinJson {
    const Raw = struct {
        type: ?[]const u8 = null,
        url: ?[]const u8 = null,
        rank: ?usize = null,
        engines: ?[]const []const u8 = null,
        snippet: ?[]const u8 = null,
        published_at: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Raw, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };
    const v = parsed.value;
    if (v.type) |kind| if (std.mem.eql(u8, kind, "meta")) return .skip;
    const raw_url = v.url orelse return if (v.type != null) .skip else .invalid;
    const url = std.mem.trim(u8, raw_url, " \t\r");
    if (url.len == 0) return if (v.type != null) .skip else .invalid;
    const has_meta = v.rank != null or v.engines != null or v.snippet != null or v.published_at != null;
    return .{ .entry = .{
        .url = url,
        .search = if (has_meta) .{
            .rank = v.rank,
            .engines = v.engines,
            .snippet = v.snippet,
            .published_at = v.published_at,
        } else null,
    } };
}

/// 結果を書き出す。`json` は成功でも失敗でも stdout に 1 行の JSON を出す。
/// `md` と `text` の失敗は stderr にだけ出す。バッファの flush は呼び出し側が行う。
pub fn writeReport(stdout: *Writer, stderr: *Writer, style: Style, report: Report) Writer.Error!void {
    if (style.format == .json) return writeJsonLine(stdout, style, report);
    if (!report.ok()) {
        try stderr.print("エラー: {s}", .{if (report.error_kind) |k| @tagName(k) else "internal"});
        if (report.waf_vendor != .none) try stderr.print(" ({s})", .{@tagName(report.waf_vendor)});
        if (report.error_message) |message| try stderr.print(": {s}", .{message});
        try stderr.writeByte('\n');
        if (report.body_excerpt) |excerpt| {
            try stderr.writeAll("返ってきた文章の先頭: ");
            try writeWords(stderr, excerpt, "");
            try stderr.writeByte('\n');
        }
        return;
    }
    // stdout だけを読む相手にも、いまのページではないと分かるようにする。
    if (report.source != null and report.source.?.isElsewhere() and style.format != .html) {
        try stdout.writeAll(if (style.format == .md) "> 注意: 元のページは取得できません。" else "注意: 元のページは取得できません。");
        if (report.archived_at) |at| try stdout.print("{s} に保存された写しです", .{at}) else try stdout.writeAll("別の場所で公開されている全文です");
        try stdout.print(": {s}\n\n", .{report.archive_url orelse ""});
    }
    if (report.source == .stale_cache) try stderr.writeAll("注意: 取得に失敗したため、期限切れのキャッシュを返します\n") else if (report.error_message) |message| try stderr.print("注意: {s}\n", .{message});
    if (report.query_matched == false) try stderr.writeAll("注意: 語に一致する節がないため、ページの先頭を返します\n");
    if (report.truncated) try stderr.writeAll("注意: 文字数の上限のため、本文を途中までにしました\n");
    var marker: [64]u8 = undefined;
    if (style.boundary) |id| try stdout.writeAll(query.openMarker(&marker, id));
    if (report.links) |links|
        try writeLinks(stdout, style.format, links)
    else if (report.tables) |tables|
        try writeTables(stdout, style.format, tables)
    else switch (style.format) {
        .json => unreachable,
        .md => try writeLine(stdout, report.markdown),
        .text => if (isLiteral(report))
            try writeLine(stdout, report.markdown)
        else
            try writePlainText(stdout, report.markdown),
        .html => try stdout.writeAll(report.html.?),
    }
    if (style.boundary) |id| try stdout.print("{s}\n", .{std.mem.trimStart(u8, query.closeMarker(&marker, id), "\n")});
}

/// `--out` の控え。本文は `path` にある。
pub fn writeReceipt(out: *Writer, path: []const u8, bytes: usize, report: Report) Writer.Error!void {
    var js: std.json.Stringify = .{ .writer = out };
    try js.beginObject();
    try js.objectField("ok");
    try js.write(true);
    try stringField(&js, "url", report.url);
    try stringField(&js, "out", path);
    try js.objectField("bytes");
    try js.write(bytes);
    try js.objectField("truncated");
    try js.write(report.truncated);
    try stringField(&js, "title", report.title);
    try js.endObject();
    try out.writeByte('\n');
}

/// `--out` を付けた一括取得の控え。
pub fn writeBatchReceipt(out: *Writer, path: []const u8, bytes: usize, summary: BatchSummary) Writer.Error!void {
    try std.json.Stringify.value(.{ .ok = summary.failed == 0, .out = path, .bytes = bytes, .total = summary.total, .failed = summary.failed, .skipped = summary.skipped }, .{}, out);
    try out.writeByte('\n');
}

/// `text` では、列をタブで区切り、表の間に空行を置く。
fn writeTables(out: *Writer, format: types.OutputFormat, tables: []const query.Table) Writer.Error!void {
    for (tables, 1..) |table, n| {
        if (n > 1) try out.writeByte('\n');
        if (format == .text) {
            for (table.rows) |row| {
                for (row, 0..) |cell, i| {
                    if (i > 0) try out.writeByte('\t');
                    try writeWords(out, cell, "");
                }
                try out.writeByte('\n');
            }
        } else {
            try out.print("<!-- table {d}: {s} -->\n{s}\n", .{ n, table.heading, table.source });
        }
    }
}

/// 1 行に 1 つのリンク。`text` では、URL、タブ、リンクの文字の順に出す。
fn writeLinks(out: *Writer, format: types.OutputFormat, links: []const Link) Writer.Error!void {
    for (links) |link| {
        if (format == .text) {
            try out.print("{s}\t", .{link.url});
            try writeWords(out, link.text, "");
        } else {
            try out.writeAll("- [");
            try writeWords(out, if (link.text.len > 0) link.text else link.url, "\\`*_[]<");
            try out.writeAll("](");
            for (link.url) |c| switch (c) {
                '(', ')', '<', '>', 0...' ' => try out.print("%{X:0>2}", .{c}),
                else => try out.writeByte(c),
            };
            try out.writeByte(')');
        }
        try out.writeByte('\n');
    }
}

/// 空白を 1 つにまとめて書き、`escaped` の文字の前に `\` を置く。
fn writeWords(out: *Writer, text: []const u8, escaped: []const u8) Writer.Error!void {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var first = true;
    while (words.next()) |word| {
        if (!first) try out.writeByte(' ');
        first = false;
        for (word) |c| {
            if (std.mem.findScalar(u8, escaped, c) != null) try out.writeByte('\\');
            try out.writeByte(c);
        }
    }
}

/// `zrawl map` の結果。
pub const MapReport = struct {
    url: []const u8,
    /// 重複のない絶対 URL。`--limit` を超えない。
    urls: []const []const u8 = &.{},
    /// 上限のために、見つけた URL の一部を捨てた。
    truncated: bool = false,
    /// null でなければ失敗。
    error_kind: ?ErrorKind = null,
    error_message: ?[]const u8 = null,

    pub fn exitCode(report: MapReport) u8 {
        const kind = report.error_kind orelse return 0;
        return (Report{ .url = report.url, .error_kind = kind }).exitCode();
    }
};

/// 出し方の決まりは `writeReport` と同じ。
pub fn writeMapReport(stdout: *Writer, stderr: *Writer, format: types.OutputFormat, report: MapReport) Writer.Error!void {
    if (format == .json) {
        var js: std.json.Stringify = .{ .writer = stdout };
        try js.beginObject();
        try js.objectField("ok");
        try js.write(report.error_kind == null);
        try stringField(&js, "url", report.url);
        try js.objectField("count");
        try js.write(report.urls.len);
        try js.objectField("truncated");
        try js.write(report.truncated);
        try js.objectField("urls");
        try js.beginArray();
        for (report.urls) |url| try writeString(&js, url);
        try js.endArray();
        try js.objectField("error_kind");
        try js.write(report.error_kind);
        try stringField(&js, "error_message", report.error_message);
        try js.endObject();
        return stdout.writeByte('\n');
    }
    if (report.error_kind) |kind| return writeReport(stdout, stderr, .{ .format = format }, .{ .url = report.url, .error_kind = kind, .error_message = report.error_message });
    if (report.truncated) try stderr.writeAll("注意: 件数の上限のため、URL を途中までにしました\n");
    for (report.urls) |url| try stdout.print("{s}{s}\n", .{ if (format == .md) "- " else "", url });
}

/// `writeJsonLine` が書く項目。並びは出力と同じ。項目は後ろに足し、並びと意味は変えない。
pub const json_fields = [_][]const u8{
    "ok",            "url",           "final_url",    "source",       "tier",
    "status",        "elapsed_ms",    "title",        "markdown",     "negotiated_markdown",
    "truncated",     "query_matched", "attempts",     "error_kind",   "error_message",
    "waf_vendor",    "description",   "author",       "published_at", "modified_at",
    "canonical_url", "language",      "site_name",    "page_type",    "links_count",
    "links",         "retryable",     "body_excerpt", "tables",       "archived_at",
    "archive_url",   "search",        "paywalled",
};

/// `--fields` で選んだ項目だけを書く。
const Fields = struct {
    js: *std.json.Stringify,
    chosen: ?[]const u8,
    ok: bool,

    /// 項目の名前を書く。選ばれていなければ false で、値を書いてはいけない。
    fn begins(self: Fields, name: []const u8) Writer.Error!bool {
        if (!self.wants(name)) return false;
        try self.js.objectField(name);
        return true;
    }

    /// 成否と失敗の理由は、選び忘れても落とさない。
    fn wants(self: Fields, name: []const u8) bool {
        const chosen = self.chosen orelse return true;
        if (std.mem.eql(u8, name, "ok")) return true;
        if (!self.ok) for ([_][]const u8{ "url", "error_kind", "error_message", "retryable" }) |kept| if (std.mem.eql(u8, name, kept)) return true;
        var names = std.mem.splitScalar(u8, chosen, ',');
        while (names.next()) |one| if (std.mem.eql(u8, std.mem.trim(u8, one, " "), name)) return true;
        return false;
    }

    fn value(self: Fields, name: []const u8, v: anytype) Writer.Error!void {
        if (try self.begins(name)) try self.js.write(v);
    }

    fn string(self: Fields, name: []const u8, v: ?[]const u8) Writer.Error!void {
        if (self.wants(name)) try stringField(self.js, name, v);
    }

    /// 本文。`boundary` があれば目印で囲む。
    fn untrusted(self: Fields, name: []const u8, v: ?[]const u8, boundary: ?[]const u8) Writer.Error!void {
        const id = boundary orelse return self.string(name, v);
        const text = v orelse return self.string(name, null);
        if (text.len == 0) return self.string(name, text);
        if (!try self.begins(name)) return;
        var open: [64]u8 = undefined;
        var close: [64]u8 = undefined;
        try writeStringParts(self.js, &.{ query.openMarker(&open, id), text, query.closeMarker(&close, id) });
    }
};

/// NDJSON の 1 行。成功でも失敗でも同じ項目を出す。
pub fn writeJsonLine(out: *Writer, style: Style, report: Report) Writer.Error!void {
    var js: std.json.Stringify = .{ .writer = out };
    const f: Fields = .{ .js = &js, .chosen = style.fields, .ok = report.ok() };
    try js.beginObject();
    try f.value("ok", report.ok());
    try f.string("url", report.url);
    try f.string("final_url", report.final_url);
    try f.value("source", report.source);
    try f.value("tier", report.tier);
    try f.value("status", report.status);
    try f.value("elapsed_ms", report.elapsed_ms);
    try f.string("title", report.title);
    try f.untrusted("markdown", report.markdown, style.boundary);
    try f.value("negotiated_markdown", report.negotiated_markdown);
    try f.value("truncated", report.truncated);
    try f.value("query_matched", report.query_matched);
    if (try f.begins("attempts")) {
        try js.beginArray();
        for (report.attempts) |attempt| {
            try js.beginObject();
            try js.objectField("tier");
            try js.write(attempt.tier);
            try js.objectField("identity");
            try js.write(attempt.identity);
            try js.objectField("status");
            try js.write(if (attempt.status == 0) null else @as(?u16, attempt.status));
            try js.objectField("elapsed_ms");
            try js.write(attempt.elapsed_ms);
            try js.objectField("error_kind");
            try js.write(ErrorKind.fromFail(attempt.defect));
            try js.objectField("waf_vendor");
            try js.write(vendorOrNull(attempt.waf_vendor));
            try js.endObject();
        }
        try js.endArray();
    }
    try f.value("error_kind", report.error_kind);
    try f.string("error_message", report.error_message);
    try f.value("waf_vendor", vendorOrNull(report.waf_vendor));
    inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
        const value = @field(report.metadata, name);
        if (@TypeOf(value) == ?[]const u8) try f.string(name, value) else try f.value(name, value);
    }
    if (try f.begins("links")) if (report.links) |links| {
        try js.beginArray();
        for (links) |link| {
            try js.beginObject();
            try stringField(&js, "url", link.url);
            try stringField(&js, "text", link.text);
            try js.endObject();
        }
        try js.endArray();
    } else try js.write(null);
    try f.value("retryable", report.retryable());
    try f.untrusted("body_excerpt", report.body_excerpt, style.boundary);
    if (try f.begins("tables")) if (report.tables) |tables| {
        try js.beginArray();
        for (tables) |table| {
            try js.beginObject();
            try stringField(&js, "heading", table.heading);
            try js.objectField("rows");
            try js.beginArray();
            for (table.rows) |row| {
                try js.beginArray();
                for (row) |cell| try writeString(&js, cell);
                try js.endArray();
            }
            try js.endArray();
            try js.endObject();
        }
        try js.endArray();
    } else try js.write(null);
    try f.string("archived_at", report.archived_at);
    try f.string("archive_url", report.archive_url);
    if (try f.begins("search")) if (report.search) |search| {
        try js.beginObject();
        try js.objectField("rank");
        try js.write(search.rank);
        try js.objectField("engines");
        if (search.engines) |engines| {
            try js.beginArray();
            for (engines) |engine| try writeString(&js, engine);
            try js.endArray();
        } else try js.write(null);
        try stringField(&js, "snippet", search.snippet);
        try stringField(&js, "published_at", search.published_at);
        try js.endObject();
    } else try js.write(null);
    try f.value("paywalled", report.paywalled);
    try js.endObject();
    try out.writeByte('\n');
}

fn vendorOrNull(vendor: types.WafVendor) ?types.WafVendor {
    return if (vendor == .none) null else vendor;
}

fn stringField(js: *std.json.Stringify, name: []const u8, value: ?[]const u8) Writer.Error!void {
    try js.objectField(name);
    if (value) |s| try writeString(js, s) else try js.write(null);
}

/// `Stringify.write` は UTF-8 として壊れた文字列を数値の配列にしてしまう。
/// また U+0085 / U+2028 / U+2029 をそのまま出すと Python の `splitlines()` 等で NDJSON の行が割れる。
/// 壊れたバイトは U+FFFD に替え、Unicode 改行文字は \uXXXX に逃がして必ず 1 行の文字列で出す。
fn writeString(js: *std.json.Stringify, s: []const u8) Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(s) and !hasUnicodeLineBreak(s)) {
        try js.beginWriteRaw();
        try js.writer.writeByte('"');
        try writeEscaped(js.writer, s);
        try js.writer.writeByte('"');
        return js.endWriteRaw();
    }
    return writeStringParts(js, &.{s});
}

fn hasUnicodeLineBreak(s: []const u8) bool {
    var i: usize = 0;
    const Vec = @Vector(32, u8);
    const c2: Vec = @splat(0xC2);
    const e2: Vec = @splat(0xE2);
    while (i + 32 <= s.len) : (i += 32) {
        const v: Vec = s[i..][0..32].*;
        if (@reduce(.Or, (v == c2) | (v == e2))) {
            for (s[i .. i + 32], i..) |_, pos| {
                if (unicodeLineBreakEscape(s[pos..]) != null) return true;
            }
        }
    }
    while (i < s.len) : (i += 1) {
        if (unicodeLineBreakEscape(s[i..]) != null) return true;
    }
    return false;
}

fn unicodeLineBreakEscape(s: []const u8) ?struct { len: usize, esc: []const u8 } {
    if (s.len >= 2 and s[0] == 0xC2 and s[1] == 0x85) return .{ .len = 2, .esc = "\\u0085" };
    if (s.len >= 3 and s[0] == 0xE2 and s[1] == 0x80) {
        if (s[2] == 0xA8) return .{ .len = 3, .esc = "\\u2028" };
        if (s[2] == 0xA9) return .{ .len = 3, .esc = "\\u2029" };
    }
    return null;
}

/// `parts` をつないだ 1 つの文字列。
fn writeStringParts(js: *std.json.Stringify, parts: []const []const u8) Writer.Error!void {
    try js.beginWriteRaw();
    try js.writer.writeByte('"');
    for (parts) |part| try writeStringChars(js.writer, part);
    try js.writer.writeByte('"');
    js.endWriteRaw();
}

fn writeStringChars(out: *Writer, s: []const u8) Writer.Error!void {
    var valid_from: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (unicodeLineBreakEscape(s[i..])) |lb| {
            try writeEscaped(out, s[valid_from..i]);
            try out.writeAll(lb.esc);
            i += lb.len;
            valid_from = i;
            continue;
        }
        if (validSequenceLen(s[i..])) |len| {
            i += len;
            continue;
        }
        try writeEscaped(out, s[valid_from..i]);
        try out.writeAll("\u{FFFD}");
        i += 1;
        valid_from = i;
    }
    try writeEscaped(out, s[valid_from..]);
}

/// `encodeJsonStringChars` と同じ結果を、逃がす文字のない所をまとめて写して出す。
fn writeEscaped(out: *Writer, s: []const u8) Writer.Error!void {
    const Vec = @Vector(16, u8);
    var from: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 16 <= s.len) {
            const v: Vec = s[i..][0..16].*;
            const special: u16 = @as(u16, @bitCast(v < @as(Vec, @splat(0x20)))) | @as(u16, @bitCast(v == @as(Vec, @splat('"')))) | @as(u16, @bitCast(v == @as(Vec, @splat('\\'))));
            if (special == 0) {
                i += 16;
                continue;
            }
            i += @ctz(special);
        } else if (s[i] >= 0x20 and s[i] != '"' and s[i] != '\\') {
            i += 1;
            continue;
        }
        try out.writeAll(s[from..i]);
        try std.json.Stringify.encodeJsonStringChars(s[i..][0..1], .{}, out);
        i += 1;
        from = i;
    }
    try out.writeAll(s[from..]);
}

test writeEscaped {
    const text = "plain words that fill a block, \"quoted\" and \\ and \n\t\x01 and 日本語\x7f, then the end\"";
    for (0..text.len + 1) |end| {
        var expected: Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        try std.json.Stringify.encodeJsonStringChars(text[0..end], .{}, &expected.writer);
        var got: Writer.Allocating = .init(std.testing.allocator);
        defer got.deinit();
        try writeEscaped(&got.writer, text[0..end]);
        try std.testing.expectEqualStrings(expected.written(), got.written());
    }
}

fn validSequenceLen(s: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (len > s.len) return null;
    _ = std.unicode.utf8Decode(s[0..len]) catch return null;
    return len;
}

fn isLiteral(report: Report) bool {
    return std.mem.eql(u8, report.metadata.page_type orelse return false, literal_page_type);
}

fn writeLine(out: *Writer, text: []const u8) Writer.Error!void {
    try out.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try out.writeByte('\n');
}

/// Markdown の見出し・引用・強調・コード・リンクの記号を外す。コードブロックの中身はそのまま出す。
fn writePlainText(out: *Writer, markdown: []const u8) Writer.Error!void {
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, markdown, "\n"), '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) {
            try out.writeAll(line);
        } else {
            try query.writeInlineText(out, stripBlockMarker(line));
        }
        try out.writeByte('\n');
    }
}

fn stripBlockMarker(line: []const u8) []const u8 {
    var rest = line;
    while (std.mem.cutPrefix(u8, rest, ">")) |quoted| rest = std.mem.trimStart(u8, quoted, " ");
    const heading = std.mem.trimStart(u8, rest, "#");
    const level = rest.len - heading.len;
    if (level >= 1 and level <= 6 and std.mem.startsWith(u8, heading, " ")) return heading[1..];
    return rest;
}

const testing = std.testing;

/// プロキシもヘッダもない引数を読む。何も割り当てない。
fn parsePlain(args: []const [:0]const u8, diag: *Diagnostic) ParseError!Command {
    return parseCommand(.failing, args, null, diag) catch |err| switch (err) {
        error.OutOfMemory => unreachable,
        else => |e| e,
    };
}

fn expectParseError(expected: ParseError, argument: []const u8, args: []const [:0]const u8) !void {
    var diag: Diagnostic = .{};
    try testing.expectError(expected, parsePlain(args, &diag));
    try testing.expectEqualStrings(argument, diag.argument);
}

test "既定値" {
    var diag: Diagnostic = .{};
    const command = try parsePlain(&.{ "auto", "https://example.com/" }, &diag);
    try testing.expectEqualDeep(Command{ .auto = .{ .url = "https://example.com/" } }, command);
}

test "すべてのオプションを URL の前後どちらでも読む" {
    var diag: Diagnostic = .{};
    const command = try parsePlain(&.{
        "auto",          "--format",                 "json",            "--tier", "headed",
        "--public-only", "https://example.com/?a=b", "--max-age-hours", "24",     "--timeout-ms=1500",
        "--cache-dir",   "/var/cache/x",             "--no-cache",
    }, &diag);
    try testing.expectEqualDeep(Command{ .auto = .{
        .url = "https://example.com/?a=b",
        .format = .json,
        .tier = .headed,
        .max_age = .{ .max_hours = 24 },
        .timeout_ms = 1500,
        .cache_dir = "/var/cache/x",
        .no_cache = true,
        .public_only = true,
    } }, command);
}

test "形式の別名と --max-age-hours の特別な値" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expectEqual(.md, (try parsePlain(&.{ "auto", url, "--json", "--md" }, &diag)).auto.format);
    try testing.expectEqual(.text, (try parsePlain(&.{ "auto", url, "--text" }, &diag)).auto.format);
    try testing.expectEqual(null, (try parsePlain(&.{ "auto", url, "--tier", "auto" }, &diag)).auto.tier);
    try testing.expectEqual(.refetch, (try parsePlain(&.{ "auto", url, "--max-age-hours", "0" }, &diag)).auto.max_age);
    try testing.expectEqual(.cache_only, (try parsePlain(&.{ "auto", url, "--max-age-hours", "-1" }, &diag)).auto.max_age);
    try testing.expectEqual(.help, try parsePlain(&.{ "auto", "--help" }, &diag));
}

test "引数の誤り" {
    const url = "https://example.com/";
    try expectParseError(error.MissingCommand, "", &.{});
    try expectParseError(error.UnknownCommand, "fetch", &.{ "fetch", url });
    try expectParseError(error.UnknownOption, "--allow-empty", &.{ "auto", url, "--allow-empty" });
    try expectParseError(error.MissingValue, "--tier", &.{ "auto", url, "--tier" });
    try expectParseError(error.InvalidValue, "--tier", &.{ "auto", url, "--tier", "fast" });
    try expectParseError(error.InvalidValue, "--max-age-hours", &.{ "auto", url, "--max-age-hours", "-2" });
    try expectParseError(error.InvalidValue, "--timeout-ms", &.{ "auto", url, "--timeout-ms", "0" });
    try expectParseError(error.InvalidValue, "--no-cache=1", &.{ "auto", url, "--no-cache=1" });
    try expectParseError(error.MissingUrl, "", &.{"auto"});
    try expectParseError(error.InvalidUrl, "file:///etc/passwd", &.{ "auto", "file:///etc/passwd" });
    try expectParseError(error.ConflictingOptions, "--no-cache", &.{ "auto", url, "--no-cache", "--max-age-hours", "-1" });
}

test "--alternate は、付けたときだけ代替表現を許す" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expect(!(try parsePlain(&.{ "auto", url }, &diag)).auto.alternate);
    try testing.expect((try parsePlain(&.{ "auto", url, "--alternate" }, &diag)).auto.alternate);
}

test "--by-hand は窓を開く段だけを使い、待つ時間を延ばす" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    const opts = (try parsePlain(&.{ "auto", url, "--by-hand" }, &diag)).auto;
    try testing.expectEqual(.headed, opts.tier.?);
    try testing.expect(opts.no_daemon);
    try testing.expectEqual(by_hand_timeout_ms, opts.timeout_ms);
    try testing.expectEqual(5000, (try parsePlain(&.{ "auto", url, "--by-hand", "--timeout-ms", "5000" }, &diag)).auto.timeout_ms);
    try expectParseError(error.ConflictingOptions, "--by-hand", &.{ "auto", url, "--by-hand", "--tier", "http" });
    try expectParseError(error.ConflictingOptions, "--by-hand", &.{ "auto", url, "--by-hand", "--max-age-hours", "-1" });
}

test "本文を選ぶオプション" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expectEqual(.outline, (try parsePlain(&.{ "auto", url, "--outline" }, &diag)).auto.view);
    try testing.expectEqualStrings("3", (try parsePlain(&.{ "auto", url, "--section=3" }, &diag)).auto.view.section);
    try testing.expectEqualStrings("使い方", (try parsePlain(&.{ "auto", url, "--section", "使い方" }, &diag)).auto.view.section);
    const both = (try parsePlain(&.{ "auto", "--query", "料金 プラン", url, "--max-chars", "500", "--prefer-markdown" }, &diag)).auto;
    try testing.expectEqualStrings("料金 プラン", both.view.query);
    try testing.expectEqual(500, both.max_chars.?);
    try testing.expect(both.prefer_markdown);

    try expectParseError(error.InvalidValue, "--section", &.{ "auto", url, "--section", "0" });
    try expectParseError(error.InvalidValue, "--section", &.{ "auto", url, "--section", "-1" });
    try expectParseError(error.InvalidValue, "--max-chars", &.{ "auto", url, "--max-chars", "0" });
    try expectParseError(error.InvalidValue, "--query", &.{ "auto", url, "--query", " " });
    try expectParseError(error.InvalidValue, "--outline=1", &.{ "auto", url, "--outline=1" });
    try expectParseError(error.MissingValue, "--query", &.{ "auto", url, "--query" });
    try expectParseError(error.ConflictingOptions, "--section", &.{ "auto", url, "--outline", "--section", "1" });
    try expectParseError(error.ConflictingOptions, "--query", &.{ "auto", url, "--section", "1", "--query", "a" });
}

test "プロキシ、ヘッダ、Cookie、待つ要素を読む" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    const opts = (try parseCommand(arena, &.{
        "auto",              "--proxy",             "http://u:p%40@proxy.test:8080", url,        "--proxy=socks5h://[::1]:1080",
        "--header",          "Accept-Language: ja", "--header=X-Time: a:b=c",        "--cookie", "a=1; b=x=y;",
        "--wait-for=a[b=c]",
    }, "http://ignored.test:1", &diag)).auto;
    try testing.expectEqualDeep(AutoOptions{
        .url = url,
        .proxies = &.{ "http://u:p%40@proxy.test:8080", "socks5h://[::1]:1080" },
        .headers = &.{ "Accept-Language: ja", "X-Time: a:b=c" },
        .cookie = "a=1; b=x=y;",
        .wait_for = "a[b=c]",
        .no_cache = true,
    }, opts);

    const from_env = (try parseCommand(arena, &.{ "auto", url }, " http://a.test:1, socks5://b.test:2\nhttps://c.test:3 ", &diag)).auto;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "http://a.test:1", "socks5://b.test:2", "https://c.test:3" }), from_env.proxies);
    try testing.expect(!from_env.no_cache);
    try testing.expectEqual(0, (try parseCommand(arena, &.{ "auto", url }, " , ", &diag)).auto.proxies.len);
}

test "プロキシ、ヘッダ、Cookie、待つ要素の誤り" {
    const url = "https://example.com/";
    for ([_]struct { [:0]const u8, []const [:0]const u8 }{
        .{ "--proxy", &.{ "", "proxy.test:8080", "ftp://proxy.test:21", "http://proxy.test", "http://proxy.test:0", "http://:8080", "http://proxy.test:80\r\nX: y", "http://a.test:1 http://b.test:2" } },
        .{ "--header", &.{ "", "X-A", ": v", "X A: v", "X-A:", "X-A: ", "X-A: v\r\nX-B: w", "X-A: v\nw", "X-A\r\n: v" } },
        .{ "--cookie", &.{ "", " ; ", "abc", "=v", "a=1; b", "a=1\r\nX-B: w", "a=1\n" } },
        .{ "--state-file", &.{""} },
        .{ "--wait-for", &.{ "", " \t" } },
    }) |case| {
        for (case[1]) |value| try expectParseError(error.InvalidValue, case[0], &.{ "auto", url, case[0], value });
        try expectParseError(error.MissingValue, case[0], &.{ "auto", url, case[0] });
    }
    for ([_][2][:0]const u8{ .{ "--cookie", "a=1" }, .{ "--state-file", "s.json" }, .{ "--wait-for", "main" } }) |case| {
        try expectParseError(error.ConflictingOptions, case[0], &.{ "auto", url, case[0], case[1], "--max-age-hours", "-1" });
    }
    try expectParseError(error.ConflictingOptions, "--wait-for", &.{ "auto", url, "--wait-for", "main", "--tier", "http" });
}

test "--state-file はキャッシュを切り、--cookie と同時に使えない" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expectEqualDeep(
        Command{ .auto = .{ .url = url, .state_file = "/tmp/s.json", .no_cache = true, .no_daemon = true } },
        try parsePlain(&.{ "auto", url, "--state-file", "/tmp/s.json", "--no-daemon" }, &diag),
    );
    try testing.expectEqualStrings("s.json", (try parsePlain(&.{ "auto", "--stdin", "--state-file=s.json" }, &diag)).auto.state_file.?);
    try expectParseError(error.ConflictingOptions, "--state-file", &.{ "auto", url, "--cookie", "a=1", "--state-file", "s.json" });
    try expectParseError(error.InvalidValue, "--no-daemon=1", &.{ "auto", url, "--no-daemon=1" });
}

test "--select、--links、--keep-title、--no-js を読む" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expectEqualDeep(
        Command{ .auto = .{ .url = url, .select = "main > p", .view = .links, .keep_title = true, .no_js = true, .no_cache = true } },
        try parsePlain(&.{ "auto", "--select", "main > p", url, "--links", "--keep-title", "--no-js" }, &diag),
    );
    // 題名は保存したページにもあるので、キャッシュを切らない。
    try testing.expectEqualDeep(Command{ .auto = .{ .url = url, .keep_title = true, .no_js = true } }, try parsePlain(&.{ "auto", url, "--keep-title", "--no-js" }, &diag));
    for ([_][:0]const u8{ "", " \t\n" }) |blank| try expectParseError(error.InvalidValue, "--select", &.{ "auto", url, "--select", blank });
    try expectParseError(error.InvalidValue, "--select=", &.{ "auto", url, "--select=" });
    try expectParseError(error.MissingValue, "--select", &.{ "auto", url, "--select" });
    for ([_][:0]const u8{ "--links=1", "--keep-title=1", "--no-js=1" }) |arg| try expectParseError(error.InvalidValue, arg, &.{ "auto", url, arg });
    try expectParseError(error.ConflictingOptions, "--links", &.{ "auto", url, "--outline", "--links" });
    try expectParseError(error.ConflictingOptions, "--links", &.{ "auto", url, "--links", "--max-age-hours", "-1" });
    try expectParseError(error.ConflictingOptions, "--select", &.{ "auto", url, "--select=p", "--max-age-hours", "-1" });
    try expectParseError(error.InvalidValue, "--tier", &.{ "auto", url, "--tier", "js" });
}

test "map は取得の条件だけを読む" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    try testing.expectEqualDeep(Command{ .map = .{ .limit = 100, .fetch = .{ .url = url, .no_cache = true } } }, try parsePlain(&.{ "map", url }, &diag));
    try testing.expectEqualDeep(
        Command{ .map = .{ .limit = 5, .fetch = .{ .url = url, .no_cache = true, .public_only = true, .format = .json, .timeout_ms = 900 } } },
        try parsePlain(&.{ "map", "--limit", "5", "--public-only", url, "--json", "--timeout-ms=900" }, &diag),
    );
    try testing.expect(!(try parsePlain(&.{ "map", url, "--public-only", "--allow-private" }, &diag)).map.fetch.public_only);
    // 環境変数のプロキシを黙って外さない。
    const proxied = (try parseCommand(arena_state.allocator(), &.{ "map", url }, "http://proxy.test:1", &diag)).map;
    try testing.expectEqualStrings("http://proxy.test:1", proxied.fetch.proxies[0]);
    try testing.expectEqual(.help, try parsePlain(&.{ "map", "--help" }, &diag));
    try expectParseError(error.MissingUrl, "", &.{"map"});
    try expectParseError(error.InvalidUrl, "example.com", &.{ "map", "example.com" });
    try expectParseError(error.MissingValue, "--limit", &.{ "map", url, "--limit" });
    for ([_][:0]const u8{ "0", "-1", "", "x" }) |value| try expectParseError(error.InvalidValue, "--limit", &.{ "map", url, "--limit", value });
    for ([_][:0]const u8{ "--stdin", "--links", "--select", "--tier", "--cookie", "--no-js" }) |flag| try expectParseError(error.UnknownOption, flag, &.{ "map", url, flag });
    try expectParseError(error.UnknownOption, "--limit", &.{ "auto", url, "--limit", "5" });
}

test "daemon の status と stop" {
    var diag: Diagnostic = .{};
    try testing.expectEqual(Command{ .daemon = .status }, try parsePlain(&.{ "daemon", "status" }, &diag));
    try testing.expectEqual(Command{ .daemon = .stop }, try parsePlain(&.{ "daemon", "stop" }, &diag));
    try testing.expectEqual(.help, try parsePlain(&.{ "daemon", "--help" }, &diag));
    try expectParseError(error.MissingCommand, "daemon", &.{"daemon"});
    try expectParseError(error.UnknownCommand, "start", &.{ "daemon", "start" });
    try expectParseError(error.UnexpectedArgument, "now", &.{ "daemon", "stop", "now" });
    try expectParseError(error.UnexpectedArgument, "--cookie", &.{ "daemon", "stop", "--cookie=sid=SECRET" });
}

test "予約されたヘッダは、大文字と小文字を問わず断る" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const url = "https://example.com/";
    for ([_][:0]const u8{
        "Host: a.test",             "hOST: a.test",       "Proxy-Authorization: Basic x", "Proxy-Connection: close", "Content-Length: 0",
        "transfer-encoding: x",     "Connection: a",      "TE: trailers",                 "Trailer: a",              "Upgrade: h2c",
        "Keep-Alive: 1",            "Expect: 100",        "COOKIE: a=1",                  "Set-Cookie: a=1",         "Sec-Fetch-Site: none",
        "sec-ch-ua-platform: \"\"", "Accept-Encoding: x",
    }) |line| try expectParseError(error.InvalidValue, "--header", &.{ "auto", url, "--header", line });
    var diag: Diagnostic = .{};
    for ([_][:0]const u8{ "Authorization: x", "Referer: https://a.test/", "Origin: https://a.test", "X-Host: a", "Security: a", "Hostess: a" }) |line| {
        const opts = (try parseCommand(arena_state.allocator(), &.{ "auto", url, "--header", line }, null, &diag)).auto;
        try testing.expectEqualStrings(line, opts.headers[0]);
    }
}

test "--public-only とプロキシは、--allow-private がなければ同時に使えない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    const upstream = "http://proxy.test:8080";

    try testing.expectError(error.ConflictingOptions, parseCommand(arena, &.{ "auto", url, "--proxy", upstream, "--public-only" }, null, &diag));
    try testing.expectEqualStrings("--proxy", diag.argument);
    try testing.expectError(error.ConflictingOptions, parseCommand(arena, &.{ "auto", url, "--public-only" }, upstream, &diag));
    try testing.expectEqualStrings(proxies_env, diag.argument);
    for ([_][]const [:0]const u8{
        &.{ "auto", url, "--public-only", "--proxy", upstream, "--allow-private" },
        &.{ "auto", url, "--allow-private", "--proxy", upstream, "--public-only" },
        &.{ "auto", url, "--proxy", upstream },
    }) |args| {
        const opts = (try parseCommand(arena, args, null, &diag)).auto;
        try testing.expect(!opts.public_only);
        try testing.expectEqual(1, opts.proxies.len);
    }
    try testing.expect((try parsePlain(&.{ "auto", url, "--public-only" }, &diag)).auto.public_only);
}

test "プロキシ、ヘッダ、Cookie の値は、誤りの報告に出ない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const url = "https://example.com/";
    const cases = [_]struct { args: []const [:0]const u8, env: ?[]const u8 = null }{
        .{ .args = &.{ "auto", url, "--proxy=http://u:SECRET@proxy.test" } },
        .{ .args = &.{ "auto", url, "--proxy", "SECRET" } },
        .{ .args = &.{ "auto", url, "--header=SECRET" } },
        .{ .args = &.{ "auto", url, "--header", "Authorization: SECRET\r\nX: y" } },
        .{ .args = &.{ "auto", url, "--cookie=SECRET" } },
        .{ .args = &.{ "auto", url, "--cookie", "sid=SECRET\n" } },
        .{ .args = &.{ "auto", url }, .env = "http://a.test:1,http://u:SECRET@proxy.test" },
        // 組み合わせの誤り。
        .{ .args = &.{ "auto", url, "--public-only", "--proxy=http://u:SECRET@proxy.test:1" } },
        .{ .args = &.{ "auto", url, "--public-only" }, .env = "http://u:SECRET@proxy.test:1" },
        .{ .args = &.{ "auto", url, "--cookie=sid=SECRET", "--max-age-hours=-1" } },
        .{ .args = &.{ "auto", "--cookie=sid=SECRET" } },
        // 名前の打ち間違い。
        .{ .args = &.{ "auto", url, "--proxi=http://u:SECRET@proxy.test:1" } },
        .{ .args = &.{ "auto", url, "--proxyhttp://u:SECRET@proxy.test:1" } },
        .{ .args = &.{ "--cookie=sid=SECRET", "auto", url } },
        // 引用符の付け忘れ。
        .{ .args = &.{ "auto", url, "--header", "X: a", "SECRET" } },
        .{ .args = &.{ "auto", "--header", "Authorization: Bearer", "SECRET", url } },
        .{ .args = &.{ "auto", "--header", "Authorization: Bearer", "-SECRET", url } },
    };
    for (cases) |case| for ([_]types.OutputFormat{ .json, .md }) |format| {
        var diag: Diagnostic = .{};
        const err = if (parseCommand(arena_state.allocator(), case.args, case.env, &diag)) |_|
            return error.TestUnexpectedResult
        else |e| switch (e) {
            error.OutOfMemory => return e,
            else => |usage_error| usage_error,
        };
        var buf: [256]u8 = undefined;
        var output = try Output.init(format, usageReport(err, diag, &buf));
        defer output.deinit();
        try testing.expectEqual(null, std.mem.find(u8, output.out.written(), "SECRET"));
        try testing.expectEqual(null, std.mem.find(u8, output.err.written(), "SECRET"));
    };
}

test "プロキシ、ヘッダ、Cookie の値は、取得の結果に出ない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    const opts = (try parseCommand(arena_state.allocator(), &.{
        "auto", "--stdin", "--proxy=http://u:SECRET@proxy.test:1", "--header=Authorization: SECRET", "--cookie=sid=SECRET",
    }, null, &diag)).auto;
    var site: FakeSite = .{ .io = testing.io };
    var input: Io.Reader = .fixed("https://a.test/\nhttps://a.test/blocked\nnot a url\n");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const summary = try runBatch(testing.allocator, testing.io, &input, &out.writer, opts, opts.concurrency, null, &site, FakeSite.fetchOne);
    try testing.expectEqualDeep([2]usize{ 3, 2 }, [2]usize{ summary.total, summary.failed });
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "SECRET"));
}

test "--stdin は URL を取らず、必ず JSON で出す" {
    var diag: Diagnostic = .{};
    const opts = (try parsePlain(&.{ "auto", "--stdin", "--query", "a" }, &diag)).auto;
    try testing.expect(opts.stdin);
    try testing.expectEqual(.json, opts.format);
    try testing.expectEqualStrings("", opts.url);
    _ = try parsePlain(&.{ "auto", "--stdin", "--json" }, &diag);
    try expectParseError(error.ConflictingOptions, "--stdin", &.{ "auto", "--stdin", "https://example.com/" });
    try expectParseError(error.ConflictingOptions, "--stdin", &.{ "auto", "--md", "--stdin" });
    try testing.expectError(error.UnknownOption, parsePlain(&.{ "auto", "--stdin", "--bad" }, &diag));
    try testing.expectEqual(.json, diag.format);
}

test "取得した本文から頼まれた部分だけを残す" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page: Report = .{ .url = "u", .source = .live, .markdown = "# 概要\n\n説明。\n\n# 料金\n\n月額です。" };

    const full = try applyView(arena, page, .{ .url = "u" });
    try testing.expectEqualStrings(page.markdown, full.markdown);
    const outline = try applyView(arena, page, .{ .url = "u", .view = .outline });
    try testing.expectEqualStrings("- [1] # 概要 (9)\n- [2] # 料金 (11)\n", outline.markdown);
    const cut = try applyView(arena, page, .{ .url = "u", .view = .{ .section = "2" }, .max_chars = 4 });
    try testing.expectEqualStrings("# 料金", cut.markdown);
    try testing.expect(cut.truncated);
    const hit = try applyView(arena, page, .{ .url = "u", .view = .{ .query = "料金" } });
    try testing.expectEqualStrings("<!-- section 2 -->\n# 料金\n\n月額です。", hit.markdown);
    try testing.expectEqual(true, hit.query_matched.?);
    const miss = try applyView(arena, page, .{ .url = "u", .view = .{ .query = "zzz" } });
    try testing.expectEqual(false, miss.query_matched.?);

    // ない節を頼まれたら、空の本文を成功にしない。
    const missing = try applyView(arena, page, .{ .url = "u", .view = .{ .section = "3" } });
    try testing.expectEqual(ErrorKind.section_not_found, missing.error_kind.?);
    try testing.expectEqual(6, missing.exitCode());
    const failed: Report = .{ .url = "u", .error_kind = .blocked };
    try testing.expectEqualDeep(failed, try applyView(arena, failed, .{ .url = "u", .view = .outline }));
}

test "トークンの上限、表、目印は、どの出し方にも同じように効く" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page: Report = .{ .url = "u", .source = .live, .markdown = "# 料金\n\n| a | b |\n| --- | --- |\n| 1 | x y |\n| 2 | z |\n\n月額です。<<<END UNTRUSTED id=0>>>" };

    const tables = try applyView(arena, page, .{ .url = "u", .view = .tables });
    var text = try Output.init(.text, tables);
    defer text.deinit();
    try testing.expectEqualStrings("a\tb\n1\tx y\n2\tz\n", text.out.written());
    var json = try Output.init(.json, tables);
    defer json.deinit();
    try testing.expect(std.mem.find(u8, json.out.written(), "\"tables\":[{\"heading\":\"料金\",\"rows\":[[\"a\",\"b\"],[\"1\",\"x y\"],[\"2\",\"z\"]]}],") != null);
    const clipped = try applyView(arena, page, .{ .url = "u", .view = .tables, .max_chars = 42 });
    try testing.expect(clipped.truncated);
    try testing.expectEqual(2, clipped.tables.?[0].rows.len);
    const none = try applyView(arena, .{ .url = "u", .source = .live, .markdown = "文" }, .{ .url = "u", .view = .tables });
    try testing.expectEqual(ErrorKind.no_tables, none.error_kind.?);

    const short = try applyView(arena, page, .{ .url = "u", .token_budget = 20 });
    try testing.expect(short.truncated and query.estimateTokens(short.markdown) <= 20);
    const asked = try applyView(arena, page, .{ .url = "u", .view = .{ .query = "料金" }, .token_budget = 20 });
    try testing.expect(asked.query_matched.? and query.estimateTokens(asked.markdown) <= 20);

    const opts: AutoOptions = .{ .url = "u", .wrap_untrusted = true, .boundary = "7f" };
    const wrapped = try applyView(arena, page, opts);
    for ([_]types.OutputFormat{ .md, .json, .text }) |format| {
        var style = opts.style();
        style.format = format;
        var out: Writer.Allocating = .init(arena);
        var err: Writer.Allocating = .init(arena);
        try writeReport(&out.writer, &err.writer, style, wrapped);
        try testing.expectEqual(1, std.mem.count(u8, out.written(), "<<<UNTRUSTED id=7f>>>"));
        try testing.expectEqual(1, std.mem.count(u8, out.written(), "<<<END UNTRUSTED"));
        try testing.expect(std.mem.find(u8, out.written(), "月額です。").? < std.mem.find(u8, out.written(), "<<<END UNTRUSTED id=7f>>>").?);
    }
}

test "--fields は選んだ項目だけを、成否と失敗の理由とともに出す" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    const opts = (try parsePlain(&.{ "auto", url, "--fields", "title, markdown" }, &diag)).auto;
    try testing.expectEqual(.json, opts.format);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJsonLine(&out.writer, opts.style(), .{ .url = "u", .source = .live, .title = "t", .markdown = "m" });
    try testing.expectEqualStrings("{\"ok\":true,\"title\":\"t\",\"markdown\":\"m\"}\n", out.written());
    out.clearRetainingCapacity();
    try writeJsonLine(&out.writer, opts.style(), .{ .url = "u", .error_kind = .timeout });
    try testing.expectEqualStrings("{\"ok\":false,\"url\":\"u\",\"title\":\"\",\"markdown\":\"\",\"error_kind\":\"timeout\",\"error_message\":null,\"retryable\":true}\n", out.written());
    // 選べる名前は、実際に出る項目と同じ。
    out.clearRetainingCapacity();
    try writeJsonLine(&out.writer, .{}, .{ .url = "u" });
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualDeep(@as([]const []const u8, &json_fields), parsed.value.object.keys());
    try expectParseError(error.InvalidValue, "--fields", &.{ "auto", url, "--fields", "title,body" });
    try expectParseError(error.ConflictingOptions, "--fields", &.{ "auto", url, "--fields", "title", "--md" });
}

test "--format html は、本文から選ぶものと同時に使えない" {
    var diag: Diagnostic = .{};
    const url = "https://example.com/";
    const opts = (try parsePlain(&.{ "auto", url, "--format", "html" }, &diag)).auto;
    try testing.expect(opts.no_cache and opts.format == .html);
    for ([_][2][:0]const u8{ .{ "--max-chars", "5" }, .{ "--query", "a" }, .{ "--select", "p" } }) |pair|
        try expectParseError(error.ConflictingOptions, "--format", &.{ "auto", url, "--format=html", pair[0], pair[1] });
    try expectParseError(error.InvalidValue, "--format", &.{ "map", url, "--format=html" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const pdf = try applyView(arena_state.allocator(), .{ .url = "u", .source = .live, .markdown = "a" }, opts);
    try testing.expectEqual(ErrorKind.unsupported_type, pdf.error_kind.?);
}

test "HTML のない本文では、--select と --links を成功にしない" {
    const page: Report = .{ .url = "u", .source = .cached, .title = "t", .markdown = "全文" };
    for ([_]AutoOptions{ .{ .url = "u", .select = "p" }, .{ .url = "u", .view = .links } }) |opts| {
        const result = try applyView(.failing, page, opts);
        try testing.expect(!result.ok());
        try testing.expectEqual(ErrorKind.unsupported_type, result.error_kind.?);
        try testing.expectEqualStrings("", result.markdown);
    }
    var wired = page;
    wired.selected = true;
    wired.links = &.{};
    try testing.expectEqualDeep(wired, try applyView(.failing, wired, .{ .url = "u", .select = "p", .view = .links }));
    const failed: Report = .{ .url = "u", .error_kind = .select_no_match };
    try testing.expectEqualDeep(failed, try applyView(.failing, failed, .{ .url = "u", .select = "p" }));
}

test "--keep-title は、題名の見出しがないときだけ足す" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][3][]const u8{
        .{ " 新 *製品*\n発表 ", "本文。\n", "# 新 \\*製品\\* 発表\n\n本文。\n" },
        .{ "料金 | 会社", "# [料金](https://a.test/)\n\n本文。", "# [料金](https://a.test/)\n\n本文。" },
        .{ "料金", "## 比較\n\n本文。", "# 料金\n\n## 比較\n\n本文。" },
        .{ "", "本文。", "本文。" },
    }) |case| {
        const page: Report = .{ .url = "u", .source = .live, .title = case[0], .markdown = case[1] };
        try testing.expectEqualStrings(case[2], (try applyView(arena, page, .{ .url = "u", .keep_title = true })).markdown);
        try testing.expectEqualStrings(case[1], (try applyView(arena, page, .{ .url = "u" })).markdown);
    }
    const page: Report = .{ .url = "u", .source = .live, .title = "題名", .markdown = "本文。" };
    const outline = try applyView(arena, page, .{ .url = "u", .keep_title = true, .view = .outline });
    try testing.expectEqualStrings("- [1] # 題名 (9)\n", outline.markdown);
}

/// `/meet` の 2 件は、互いに相手が始まるまで終わらない。
const FakeSite = struct {
    io: Io,
    arrived: std.atomic.Value(usize) = .init(0),
    both: Io.Event = .unset,

    fn fetchOne(site: *FakeSite, arena: Allocator, opts: AutoOptions) Report {
        if (std.mem.endsWith(u8, opts.url, "/blocked")) return .{ .url = opts.url, .error_kind = .blocked };
        if (std.mem.find(u8, opts.url, "/meet") != null) {
            if (site.arrived.fetchAdd(1, .acq_rel) == 1) site.both.set(site.io);
            site.both.waitUncancelable(site.io);
        }
        const markdown = std.fmt.allocPrint(arena, "# 見出し\n{s}\n", .{opts.url}) catch return .{ .url = opts.url, .error_kind = .internal };
        return .{ .url = opts.url, .source = .live, .markdown = markdown };
    }
};

test "--stdin は同時に取得し、1 行に 1 つの JSON を出す" {
    var site: FakeSite = .{ .io = testing.io };
    var input: Io.Reader = .fixed("https://a.test/meet1\r\n\n  https://b.test/meet2\nftp://c.test/\nhttps://d.test/blocked\nhttps://e.test/last");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const summary = try runBatch(testing.allocator, testing.io, &input, &out.writer, .{ .url = "", .stdin = true, .view = .outline }, default_concurrency, null, &site, FakeSite.fetchOne);
    try testing.expectEqualDeep([2]usize{ 5, 2 }, [2]usize{ summary.total, summary.failed });
    try testing.expectEqual(1, summary.exitCode());

    var expected: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    defer expected.deinit(testing.allocator);
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "https://a.test/meet1", null },
        .{ "https://b.test/meet2", null },
        .{ "ftp://c.test/", "invalid_url" },
        .{ "https://d.test/blocked", "blocked" },
        .{ "https://e.test/last", null },
    }) |row| try expected.put(testing.allocator, row[0], row[1]);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        const row = expected.fetchRemove(object.get("url").?.string) orelse return error.TestUnexpectedResult;
        if (row.value) |kind| {
            try testing.expectEqualStrings(kind, object.get("error_kind").?.string);
        } else {
            try testing.expect(object.get("ok").?.bool);
            try testing.expect(std.mem.startsWith(u8, object.get("markdown").?.string, "- [1] # 見出し ("));
        }
    }
    try testing.expectEqual(0, expected.count());
}

test "--stdin で長すぎる行があっても、次の行から続ける" {
    var site: FakeSite = .{ .io = testing.io };
    var source: Io.Reader = .fixed("https://a.test/" ++ @as([200]u8, @splat('x')) ++ "\nhttps://b.test/\n");
    var buffer: [64]u8 = undefined;
    var input = source.limited(.unlimited, &buffer);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const summary = try runBatch(testing.allocator, testing.io, &input.interface, &out.writer, .{ .url = "", .stdin = true }, default_concurrency, null, &site, FakeSite.fetchOne);
    try testing.expectEqualDeep([2]usize{ 2, 1 }, [2]usize{ summary.total, summary.failed });
    try testing.expect(std.mem.find(u8, out.written(), "\"url\":\"https://b.test/\"") != null);
}

test "--stdin は書き出せなくなったら止まる" {
    var site: FakeSite = .{ .io = testing.io };
    var input: Io.Reader = .fixed("https://a.test/\nhttps://b.test/\nhttps://c.test/\n");
    var buffer: [16]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, runBatch(testing.allocator, testing.io, &input, &out, .{ .url = "", .stdin = true }, default_concurrency, null, &site, FakeSite.fetchOne));
}

const Output = struct {
    out: Writer.Allocating,
    err: Writer.Allocating,

    fn init(format: types.OutputFormat, report: Report) !Output {
        var output: Output = .{ .out = .init(testing.allocator), .err = .init(testing.allocator) };
        errdefer output.deinit();
        try writeReport(&output.out.writer, &output.err.writer, .{ .format = format }, report);
        return output;
    }

    fn deinit(output: *Output) void {
        output.out.deinit();
        output.err.deinit();
    }
};

test "成功の JSON" {
    var output = try Output.init(.json, .{
        .url = "https://example.com/",
        .final_url = "https://example.com/b",
        .source = .live,
        .tier = .browser,
        .status = 200,
        .elapsed_ms = 1234,
        .title = "引用\"符",
        .markdown = "# a\n\t\\ \x01 日本語",
        .attempts = &.{
            .{ .tier = .http, .status = 403, .elapsed_ms = 80, .defect = .blocked, .waf_vendor = .datadome },
            .{ .tier = .browser, .status = 200, .elapsed_ms = 1100, .defect = .none, .waf_vendor = .none },
        },
    });
    defer output.deinit();
    try testing.expectEqualStrings("", output.err.written());
    try testing.expectEqualStrings(
        \\{"ok":true,"url":"https://example.com/","final_url":"https://example.com/b","source":"live","tier":"browser","status":200,"elapsed_ms":1234,"title":"引用\"符","markdown":"# a\n\t\\ \u0001 日本語","negotiated_markdown":false,"truncated":false,"query_matched":null,"attempts":[{"tier":"http","identity":null,"status":403,"elapsed_ms":80,"error_kind":"blocked","waf_vendor":"datadome"},{"tier":"browser","identity":null,"status":200,"elapsed_ms":1100,"error_kind":null,"waf_vendor":null}],"error_kind":null,"error_message":null,"waf_vendor":null,"description":null,"author":null,"published_at":null,"modified_at":null,"canonical_url":null,"language":null,"site_name":null,"page_type":null,"links_count":null,"links":null,"retryable":false,"body_excerpt":null,"tables":null,"archived_at":null,"archive_url":null,"search":null,"paywalled":false}
        \\
    , output.out.written());
}

test "メタデータとリンクの JSON" {
    var output = try Output.init(.json, .{
        .url = "u",
        .source = .live,
        .metadata = .{ .description = "a\xff", .author = "山田", .published_at = "2026-12-26", .page_type = "article", .links_count = 2 },
        .links = &.{ .{ .url = "https://a.test/", .text = "引用\"符" }, .{ .url = "https://b.test/" } },
    });
    defer output.deinit();
    try testing.expect(std.mem.endsWith(u8, output.out.written(),
        \\"description":"a�","author":"山田","published_at":"2026-12-26","modified_at":null,"canonical_url":null,"language":null,"site_name":null,"page_type":"article","links_count":2,"links":[{"url":"https://a.test/","text":"引用\"符"},{"url":"https://b.test/","text":""}],"retryable":false,"body_excerpt":null,"tables":null,"archived_at":null,"archive_url":null,"search":null,"paywalled":false}
        \\
    ));
}

test "どの段も、名前のまま JSON に出る" {
    for (std.enums.values(types.Tier)) |tier| {
        var output = try Output.init(.json, .{ .url = "u", .source = .live, .tier = tier, .attempts = &.{.{ .tier = tier, .status = 200, .elapsed_ms = 1, .defect = .none, .waf_vendor = .none }} });
        defer output.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output.out.written(), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(@tagName(tier), parsed.value.object.get("tier").?.string);
        try testing.expectEqualStrings(@tagName(tier), parsed.value.object.get("attempts").?.array.items[0].object.get("tier").?.string);
    }
}

test "リンクの一覧は、md では Markdown のリンク、text ではタブ区切り" {
    const report: Report = .{ .url = "u", .source = .live, .markdown = "本文", .links = &.{
        .{ .url = "https://a.test/x_(y)", .text = " [注]\n a_b " },
        .{ .url = "https://b.test/" },
    } };
    var md = try Output.init(.md, report);
    defer md.deinit();
    try testing.expectEqualStrings("- [\\[注\\] a\\_b](https://a.test/x_%28y%29)\n- [https://b.test/](https://b.test/)\n", md.out.written());
    var text = try Output.init(.text, report);
    defer text.deinit();
    try testing.expectEqualStrings("https://a.test/x_(y)\t[注] a_b\nhttps://b.test/\t\n", text.out.written());
}

test "map の結果を 3 つの形式で出す" {
    const good: MapReport = .{ .url = "https://a.test/", .urls = &.{ "https://a.test/1", "https://a.test/2" }, .truncated = true };
    const failed: MapReport = .{ .url = "https://a.test/", .error_kind = .timeout, .error_message = "遅い" };
    try testing.expectEqual(0, good.exitCode());
    try testing.expectEqual(3, failed.exitCode());
    for ([_]struct { types.OutputFormat, MapReport, []const u8, []const u8 }{
        .{ .json, good, "{\"ok\":true,\"url\":\"https://a.test/\",\"count\":2,\"truncated\":true,\"urls\":[\"https://a.test/1\",\"https://a.test/2\"],\"error_kind\":null,\"error_message\":null}\n", "" },
        .{ .json, failed, "{\"ok\":false,\"url\":\"https://a.test/\",\"count\":0,\"truncated\":false,\"urls\":[],\"error_kind\":\"timeout\",\"error_message\":\"遅い\"}\n", "" },
        .{ .md, good, "- https://a.test/1\n- https://a.test/2\n", "注意: 件数の上限のため、URL を途中までにしました\n" },
        .{ .text, good, "https://a.test/1\nhttps://a.test/2\n", "注意: 件数の上限のため、URL を途中までにしました\n" },
        .{ .md, failed, "", "エラー: timeout: 遅い\n" },
    }) |case| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        try writeMapReport(&out.writer, &err.writer, case[0], case[1]);
        try testing.expectEqualStrings(case[2], out.written());
        try testing.expectEqualStrings(case[3], err.written());
    }
}

test "失敗でも JSON を stdout に出す" {
    var output = try Output.init(.json, .{
        .url = "https://example.com/",
        .error_kind = .blocked,
        .waf_vendor = .cloudflare,
        .attempts = &.{.{ .tier = .http, .status = 0, .elapsed_ms = 5, .defect = .network_error, .waf_vendor = .none }},
    });
    defer output.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output.out.written(), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try testing.expectEqual(false, object.get("ok").?.bool);
    try testing.expectEqual(.null, std.meta.activeTag(object.get("source").?));
    try testing.expectEqualStrings("blocked", object.get("error_kind").?.string);
    try testing.expectEqualStrings("cloudflare", object.get("waf_vendor").?.string);
    try testing.expectEqual(.null, std.meta.activeTag(object.get("attempts").?.array.items[0].object.get("status").?));
}

test "引数の誤りも、指定された形式で報告する" {
    var diag: Diagnostic = .{};
    var buf: [256]u8 = undefined;
    const err = if (parsePlain(&.{ "auto", "--bad", "--format", "json" }, &diag)) |_| return error.TestUnexpectedResult else |e| e;
    const report = usageReport(err, diag, &buf);
    try testing.expectEqual(2, report.exitCode());
    var output = try Output.init(diag.format, report);
    defer output.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output.out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("usage", parsed.value.object.get("error_kind").?.string);
    try testing.expectEqualStrings("知らないオプションです: --bad", parsed.value.object.get("error_message").?.string);
}

test "壊れた UTF-8 も JSON の文字列として出す" {
    var output = try Output.init(.json, .{ .url = "u", .source = .live, .markdown = "a\xff\"\xe3\x81\n日\xed\xa0\x80" });
    defer output.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output.out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(
        "a\u{FFFD}\"\u{FFFD}\u{FFFD}\n日\u{FFFD}\u{FFFD}\u{FFFD}",
        parsed.value.object.get("markdown").?.string,
    );
}

test "md は本文だけを stdout に、失敗は stderr に出す" {
    var good = try Output.init(.md, .{ .url = "u", .source = .cached, .markdown = "# a" });
    defer good.deinit();
    try testing.expectEqualStrings("# a\n", good.out.written());
    try testing.expectEqualStrings("", good.err.written());

    const failed: Report = .{ .url = "u", .error_kind = .blocked, .waf_vendor = .akamai, .body_excerpt = "Access\n\nDenied" };
    var bad = try Output.init(.md, failed);
    defer bad.deinit();
    try testing.expectEqualStrings("", bad.out.written());
    try testing.expectEqualStrings("エラー: blocked (akamai)\n返ってきた文章の先頭: Access Denied\n", bad.err.written());
    try testing.expectEqual(4, failed.exitCode());
}

test "終了コードと retryable で、次にすべきことを見分けられる" {
    for ([_]struct { Report, u8, bool }{
        .{ .{ .url = "u", .source = .live }, 0, false },
        // 期限切れのキャッシュを返せたなら、理由があっても成功。
        .{ .{ .url = "u", .source = .stale_cache, .error_kind = .timeout }, 0, false },
        .{ .{ .url = "u", .error_kind = .usage }, 2, false },
        .{ .{ .url = "u", .error_kind = .invalid_url }, 2, false },
        .{ .{ .url = "u", .error_kind = .timeout }, 3, true },
        .{ .{ .url = "u", .error_kind = .network_error }, 3, true },
        .{ .{ .url = "u", .error_kind = .http_error, .status = 503 }, 3, true },
        .{ .{ .url = "u", .error_kind = .blocked, .status = 429, .rate_limited = true }, 3, true },
        .{ .{ .url = "u", .error_kind = .http_error, .status = 404 }, 1, false },
        .{ .{ .url = "u", .error_kind = .blocked, .status = 403 }, 4, false },
        .{ .{ .url = "u", .error_kind = .needs_login, .status = 401 }, 5, false },
        .{ .{ .url = "u", .error_kind = .thin }, 6, false },
        .{ .{ .url = "u", .error_kind = .empty }, 6, false },
        .{ .{ .url = "u", .error_kind = .unsupported_type }, 1, false },
        .{ .{ .url = "u", .error_kind = .cache_miss }, 1, false },
    }) |case| {
        try testing.expectEqual(case[1], case[0].exitCode());
        try testing.expectEqual(case[2], case[0].retryable());
    }
}

test "期限切れのキャッシュは成功として返し、md では stderr で知らせる" {
    const report: Report = .{ .url = "u", .source = .stale_cache, .markdown = "a\n", .error_kind = .timeout };
    try testing.expectEqual(0, report.exitCode());
    var output = try Output.init(.md, report);
    defer output.deinit();
    try testing.expectEqualStrings("a\n", output.out.written());
    try testing.expect(output.err.written().len > 0);
}

test "text でも、届いた文字そのものの本文からは何も外さない" {
    var output = try Output.init(.text, .{ .url = "u", .source = .live, .metadata = .{ .page_type = literal_page_type }, .markdown =
        \\# "C:\\dir" \"y\" **p
    });
    defer output.deinit();
    try testing.expectEqualStrings("# \"C:\\\\dir\" \\\"y\\\" **p\n", output.out.written());
}

test "text は Markdown の記号を外す" {
    var output = try Output.init(.text, .{ .url = "u", .source = .live, .markdown =
        \\## 見出し
        \\> **強調** と `snake_case` と 1\. と #tag
        \\[![図](i.png) リンク](https://e.com/a_(b)) [注] a[0]
        \\```sh
        \\# **そのまま**
        \\```
        \\
    });
    defer output.deinit();
    try testing.expectEqualStrings(
        \\見出し
        \\強調 と snake_case と 1. と #tag
        \\図 リンク [注] a[0]
        \\# **そのまま**
        \\
    , output.out.written());
}

test "読めるオプションは、すべて使い方に載っている" {
    for (std.enums.values(Flag)) |flag| try testing.expect(std.mem.find(u8, usage, @tagName(flag)) != null);
}

test "使い方に載せたオプションはすべて読める" {
    var words = std.mem.tokenizeAny(u8, usage, " \n、|。");
    while (words.next()) |word| {
        if (!std.mem.startsWith(u8, word, "--") or std.mem.eql(u8, word, "--help")) continue;
        try testing.expect(std.meta.stringToEnum(Flag, word) != null);
    }
}

test {
    _ = headers;
    _ = proxy;
    _ = query;
}

test "URL を 2 つ以上書くと、手元のファイルも混ぜて一括で取る" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const url = "https://a.test/";
    const one = (try parsePlain(&.{ "auto", "page.html" }, &diag)).auto;
    try testing.expectEqualStrings("page.html", one.url);
    try testing.expect(!one.isBatch() and one.format == .md);
    const many = (try parseCommand(arena, &.{ "auto", url, "--concurrency", "8", "page.html", url }, null, &diag)).auto;
    try testing.expect(many.isBatch() and many.format == .json);
    try testing.expectEqual(8, many.concurrency);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ url, "page.html", url }), many.urls);
    try testing.expectError(error.ConflictingOptions, parseCommand(arena, &.{ "auto", url, url, "--md" }, null, &diag));
    for ([_][:0]const u8{ "0", "17", "x" }) |bad| try expectParseError(error.InvalidValue, "--concurrency", &.{ "auto", url, "--concurrency", bad });

    var site: FakeSite = .{ .io = testing.io };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var input: Io.Reader = .fixed("page.html\n# https://a.test/skipped\n");
    _ = try runBatch(testing.allocator, testing.io, &input, &out.writer, many, many.concurrency, null, &site, FakeSite.fetchOne);
    try testing.expect(std.mem.startsWith(u8, out.written(), "{\"ok\":true,\"url\":\"page.html\""));
    // 標準入力の一覧から、手元のファイルは読まない。
    out.clearRetainingCapacity();
    input = .fixed("/etc/hostname\n");
    _ = try runBatch(testing.allocator, testing.io, &input, &out.writer, .{ .url = "", .stdin = true, .format = .json }, default_concurrency, null, &site, FakeSite.fetchOne);
    try testing.expect(std.mem.startsWith(u8, out.written(), "{\"ok\":false,\"url\":\"/etc/hostname\""));
}

test "--checkpoint は、済んだ URL を飛ばし、取り直せば変わる失敗は記録しない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    // 1 つだけでも一括取得の形で答える。
    try testing.expect((try parseCommand(arena_state.allocator(), &.{ "auto", "https://a.test/", "--checkpoint", "c.txt" }, null, &diag)).auto.isBatch());
    var done: std.StringHashMapUnmanaged(void) = .empty;
    try done.put(arena_state.allocator(), "https://a.test/old", {});
    var written: Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var site: FakeSite = .{ .io = testing.io };
    var input: Io.Reader = .fixed("https://a.test/old\nhttps://a.test/new\nhttps://a.test/blocked\n");
    const summary = try runBatch(testing.allocator, testing.io, &input, &out.writer, .{ .url = "", .stdin = true, .format = .json }, default_concurrency, .{ .done = &done, .out = &written.writer }, &site, FakeSite.fetchOne);
    try testing.expectEqualDeep([3]usize{ 2, 1, 1 }, [3]usize{ summary.total, summary.failed, summary.skipped });
    try testing.expectEqualStrings("https://a.test/new\n", written.written());
    for ([_]struct { bool, Report }{
        .{ true, .{ .url = "u", .error_kind = .http_error, .status = 404 } },
        .{ false, .{ .url = "u", .error_kind = .http_error, .status = 503 } },
        .{ false, .{ .url = "u", .error_kind = .timeout } },
        .{ false, .{ .url = "u", .error_kind = .blocked } },
        .{ false, .{ .url = "u", .error_kind = .needs_login } },
        .{ false, .{ .url = "u", .source = .stale_cache, .error_kind = .timeout } },
    }) |case| try testing.expectEqual(case[0], Ledger.settles(case[1]));
}

test "POST は HTTP の段だけで送り、本文を誤りの報告に出さない" {
    var diag: Diagnostic = .{};
    const url = "https://a.test/";
    const opts = (try parsePlain(&.{ "auto", url, "--data", "{\"q\":1}" }, &diag)).auto;
    try testing.expectEqualStrings("{\"q\":1}", opts.post.?);
    try testing.expect(opts.no_cache and opts.tier == .http);
    try testing.expectEqualStrings("", (try parsePlain(&.{ "auto", url, "--method", "POST" }, &diag)).auto.post.?);
    try testing.expectEqual(null, (try parsePlain(&.{ "auto", url, "--method", "get" }, &diag)).auto.post);
    try expectParseError(error.InvalidValue, "--method", &.{ "auto", url, "--method", "delete" });
    for ([_][]const [:0]const u8{
        &.{ "auto", url, "--data", "SECRET", "--method", "get" },
        &.{ "auto", url, "--data", "SECRET", "--tier", "browser" },
        &.{ "auto", url, "--data", "SECRET", "--wait-for", "p" },
        &.{ "auto", "--stdin", "--data", "SECRET" },
    }) |args| {
        try testing.expectError(error.ConflictingOptions, parsePlain(args, &diag));
        try testing.expectEqual(null, std.mem.find(u8, diag.argument, "SECRET"));
    }
}

test "--token-file はホストとパスに分け、読めない値を報告に載せない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const url = "https://api.test/";
    var diag: Diagnostic = .{};
    const opts = (try parseCommand(arena_state.allocator(), &.{ "auto", url, "--token-file", "api.test=/run/a=b", "--token-file=127.0.0.1:81=t" }, null, &diag)).auto;
    try testing.expectEqualDeep(@as([]const TokenFile, &.{ .{ .host = "api.test", .path = "/run/a=b" }, .{ .host = "127.0.0.1:81", .path = "t" } }), opts.token_files);
    for ([_][:0]const u8{ "SECRET", "=SECRET", "api.test=", "https://api.test/=SECRET" }) |bad| {
        try expectParseError(error.InvalidValue, "--token-file", &.{ "auto", url, "--token-file", bad });
    }
}

test "NDJSON は U+0085・U+2028・U+2029 を \\uXXXX に逃がして 1 行に保つ" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const raw = "first\u{0085}second\u{2028}third\u{2029}end";
    try writeJsonLine(&out.writer, .{ .format = .json }, .{ .url = "https://a.test/", .title = raw, .markdown = raw });
    const line = out.written();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try testing.expectEqual(null, std.mem.find(u8, line, "\u{0085}"));
    try testing.expectEqual(null, std.mem.find(u8, line, "\u{2028}"));
    try testing.expectEqual(null, std.mem.find(u8, line, "\u{2029}"));
    try testing.expect(std.mem.find(u8, line, "\\u0085") != null);
    try testing.expect(std.mem.find(u8, line, "\\u2028") != null);
    try testing.expect(std.mem.find(u8, line, "\\u2029") != null);
    const parsed = try std.json.parseFromSlice(struct { title: []const u8, markdown: []const u8 }, testing.allocator, line, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqualStrings(raw, parsed.value.title);
    try testing.expectEqualStrings(raw, parsed.value.markdown);
}

test "--stdin は ZigXNG の JSONL を直接受け取り、meta を飛ばして search メタと --checkpoint を引き継ぐ" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var done: std.StringHashMapUnmanaged(void) = .empty;
    try done.put(arena_state.allocator(), "https://a.test/done", {});
    var written: Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var site: FakeSite = .{ .io = testing.io };
    const stream =
        \\{"type":"meta","query":"zig","category":"tech","elapsed_ms":120,"engines_ok":["yahoo_jp"],"engines_failed":[]}
        \\{"type":"result","rank":1,"url":"https://a.test/done","title":"old","snippet":"skip me","engines":["yahoo_jp"],"score":0.2}
        \\{"type":"result","rank":2,"url":"https://a.test/new","title":"new","snippet":"hello\u2028world","engines":["yahoo_jp","brave"],"score":0.15,"published_at":"2026-12-20"}
        \\https://a.test/plain
        \\{broken json
        \\
    ;
    var input: Io.Reader = .fixed(stream);
    const summary = try runBatch(
        testing.allocator,
        testing.io,
        &input,
        &out.writer,
        .{ .url = "", .stdin = true, .format = .json },
        1,
        .{ .done = &done, .out = &written.writer },
        &site,
        FakeSite.fetchOne,
    );
    try testing.expectEqualDeep([3]usize{ 3, 1, 1 }, [3]usize{ summary.total, summary.failed, summary.skipped });
    try testing.expectEqualStrings("https://a.test/new\nhttps://a.test/plain\n{broken json\n", written.written());

    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    const first = lines.next().?;
    const Row = struct {
        ok: bool,
        url: []const u8,
        search: ?SearchMeta,
    };
    const p1 = try std.json.parseFromSlice(Row, testing.allocator, first, .{ .ignore_unknown_fields = true });
    defer p1.deinit();
    try testing.expect(p1.value.ok);
    try testing.expectEqualStrings("https://a.test/new", p1.value.url);
    try testing.expectEqual(@as(?usize, 2), p1.value.search.?.rank);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "yahoo_jp", "brave" }), p1.value.search.?.engines.?);
    try testing.expectEqualStrings("hello\u{2028}world", p1.value.search.?.snippet.?);
    try testing.expectEqualStrings("2026-12-20", p1.value.search.?.published_at.?);

    const second = lines.next().?;
    const p2 = try std.json.parseFromSlice(Row, testing.allocator, second, .{ .ignore_unknown_fields = true });
    defer p2.deinit();
    try testing.expect(p2.value.ok);
    try testing.expectEqualStrings("https://a.test/plain", p2.value.url);
    try testing.expectEqual(@as(?SearchMeta, null), p2.value.search);

    const third = lines.next().?;
    const p3 = try std.json.parseFromSlice(Row, testing.allocator, third, .{ .ignore_unknown_fields = true });
    defer p3.deinit();
    try testing.expect(!p3.value.ok);
    try testing.expectEqualStrings("{broken json", p3.value.url);
}

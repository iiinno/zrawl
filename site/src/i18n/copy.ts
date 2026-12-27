import { fact, numbers, say } from '../lib/facts';

export type Lang = 'ja' | 'en';

/** `/` は行を分けてよい所（画面では <wbr>）、バッククォートの中はコード。Phrase.astro が組む */
export interface Copy {
  meta: { title: string; description: string; ogAlt: string };
  nav: { label: string; skip: string; other: string; home: string };
  hero: {
    title: string[];
    lead: string;
    start: string;
    source: string;
    press: string;
    release: string;
    parts: { head: string; menu: string; toc: string; footer: string; script: string };
    credit: { before: string; title: string; after: string };
    result: string;
  };
  film: { title: string; open: string };
  steps: {
    title: string;
    text: string;
    ask: string;
    names: { name: string; detail?: string }[];
    /** 渡すもの、止まる段、その説明 */
    cases: { label: string; stop: number; note: string }[];
    count: string | null;
  };
  reads: { title: string; rows: string[] };
  failure: {
    title: string;
    text: string;
    came: string;
    returned: string;
    rows: { kind: string; page: string; meaning: string }[];
    count: string | null;
  };
  part: {
    title: string;
    ask: string;
    options: { id: 'outline' | 'section' | 'query' | 'select'; flag: string; use: string }[];
    credit: string;
  };
  guard: { title: string; text: string; from: string };
  results: {
    title: string;
    note: string;
    rows: { value: string; unit: string; label: string }[];
    f1: { title: string; note: string; bars: { name: string; value: string; share: number }[] } | null;
  };
  pipe: { title: string; text: string; button: string; urls: string; texts: string };
  start: {
    title: string;
    text: string;
    needs: { title: string; items: string[] };
    steps: { title: string; code: string }[];
    copy: string;
    copied: string;
    docs: { title: string; links: { label: string; path: string }[] };
  };
  footer: { license: string; sections: string; credit: string; fonts: string };
}

const rest = numbers.pages_total - numbers.pages_read;
/** 比べた相手より高いときだけ「次に高い」と言える */
const leads = numbers.article_f1 !== null && numbers.article_f1_next !== null && numbers.article_f1 > numbers.article_f1_next;

function rows(lang: Lang): Copy['results']['rows'] {
  const ja = lang === 'ja';
  const all: { value: string | null; unit: string; label: string | null }[] = [
    { value: fact('median_s'), unit: ja ? '秒' : 's', label: ja ? '1 ページの時間の中央値' : 'median time per page' },
    { value: fact('median_mib'), unit: 'MiB', label: ja ? 'メモリの中央値' : 'median memory' },
    {
      value: fact('pages_read'),
      unit: say`/ ${'pages_total'}` ?? '',
      label: ja ? '日常のページを読めた数' : 'everyday pages read',
    },
    { value: fact('false_success'), unit: ja ? '件' : '', label: ja ? '偽の成功' : 'false successes' },
    {
      value: fact('batch_s'),
      unit: ja ? '秒' : 's',
      label: ja ? say`${'batch_urls'} 件の URL を 1 回で渡したとき` : say`for ${'batch_urls'} URLs in one run`,
    },
    { value: fact('binary_mib'), unit: 'MiB', label: ja ? '実行ファイルの大きさ' : 'size of the binary' },
  ];
  return all.filter((r): r is Copy['results']['rows'][number] => r.value !== null && r.label !== null);
}

function f1(lang: Lang): Copy['results']['f1'] {
  const own = fact('article_f1');
  if (own === null) return null;
  const ja = lang === 'ja';
  const next = say`${'article_f1_next_name'}`;
  const bars = [{ name: 'Zrawl', value: own, share: numbers.article_f1! }];
  if (leads && next) bars.push({ name: next, value: fact('article_f1_next')!, share: numbers.article_f1_next! });
  const base = ja
    ? 'article-extraction-benchmark の 181 記事で採点した F1 です。1 が満点です。'
    : 'F1 score on the 181 articles of article-extraction-benchmark. A perfect score is 1.';
  const compared = ja
    ? `${base}比べた中で次に高いのは ${next} でした。`
    : `${base} ${next} was the next best we compared.`;
  return {
    title: ja ? '本文の取り出しの/正確さ' : 'Main-text extraction',
    note: bars.length > 1 ? compared : base,
    bars,
  };
}

const kindsJa = { blocked: '確認画面などで断られた', thin: '本文がほとんどなかった' };
const kindsEn = { blocked: 'Refused, for example by a challenge page', thin: 'Almost no text on the page' };

const build = (repoUrl: string, repo: string) => ({
  get: `git clone ${repoUrl}\ncd ${repo}`,
  libs: './scripts/fetch-zig-deps.sh --build-no-idn2',
  build: './scripts/zig-safe build -Doptimize=ReleaseFast',
  run: './zig-out/bin/zrawl auto https://example.com/',
});

const tools = '`git`, `curl`, `cmake`, `make`, `cc`, `ninja`, `perl`, `patch`, `unzip`, `bzip2`, `openssl`, `flock`, `nm`, `objcopy`';

/** 英数字と、すぐ後ろの助詞や助数詞を離さない（「1」と「つ」、「Zrawl」と「は」が別の行にならない） */
const tie = (text: string) => text.replace(/(\d) (?=[^\x00-\x7f])|([A-Za-z_)`]) (?=[ぁ-ん])/g, '$1$2\u00a0');
const tieAll = <T,>(value: T): T => {
  if (typeof value === 'string') return tie(value) as T;
  if (Array.isArray(value)) return value.map(tieAll) as T;
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, tieAll(v)])) as T;
  return value;
};

export function copy(lang: Lang, repoUrl: string, repo: string): Copy {
  const cmd = build(repoUrl, repo);
  if (lang === 'ja') {
    return tieAll<Copy>({
      meta: {
        title: 'Zrawl: URL を Markdown にするコマンド',
        description:
          'Web ページ、PDF、Office のファイル、X や Reddit の投稿を、Markdown、テキスト、JSON にする Linux 用のコマンド。ログインも API キーもいりません。',
        ogAlt: 'URL を渡すと本文だけ返ってくる。Zrawl',
      },
      nav: { label: 'メイン', skip: '本文へ移動', other: 'English', home: 'Zrawl の最初の画面' },
      hero: {
        title: ['URL を', '渡すと', '本文だけ', '返ってくる'],
        lead: 'Zrawl は、Web ページや PDF を Markdown にするコマンドです。たいていのページは、ブラウザを開かずに読みます。',
        start: '使い始める',
        source: 'GitHub で見る',
        press: '本文だけにする',
        release: '元のページに戻す',
        parts: { head: 'ページの設定', menu: 'メニュー', toc: '目次', footer: 'フッター', script: 'スクリプト' },
        credit: {
          before: '出典: React の公式文書',
          title: 'コンポーネントを純粋に保つ',
          after: '（CC BY 4.0）。Zrawl が返した Markdown の先頭です。',
        },
        result: 'Zrawl が返した本文',
      },
      film: { title: 'ZigXNG と Zrawl の動画', open: '動画を見る' },
      steps: {
        title: '軽い方法から/順に試す',
        text: '本文が全部取れたら、そこで止まります。足りないときだけ次の方法へ進むので、ブラウザを使うページは少なくて済みます。',
        ask: '渡すページを選ぶと、止まる段が変わります',
        names: [
          { name: '公開 API' },
          { name: 'HTTP' },
          { name: 'JavaScript', detail: '組み込みの QuickJS-NG' },
          { name: 'ブラウザ' },
          { name: '画面付きのブラウザ' },
        ],
        cases: [
          { label: 'X のポスト', stop: 1, note: '公開 API で読めたので、ここで終わり。' },
          { label: 'PDF', stop: 2, note: 'HTTP で受け取って本文にする。ここで終わり。' },
          { label: 'スクリプトが本文を描くページ', stop: 3, note: 'ページのスクリプトを、ブラウザなしで動かして読む。' },
          { label: 'ブラウザが要るページ', stop: 4, note: 'ここで初めて Chrome を使う。' },
        ],
        count: say`日常の ${'pages_total'} ページのうち、Chrome を使ったのは ${'chrome_pages'} ページでした。`,
      },
      reads: {
        title: 'ログインも /API\u00a0キーもなしで/読めるもの',
        rows: ['Web ページ', 'PDF', 'Word、Excel、/PowerPoint', 'X、Bluesky、/Reddit', 'YouTube、/Stack\u00a0Exchange'],
      },
      failure: {
        title: '読めなかったときは/失敗として返す',
        text: '確認画面や空の本文を「成功」として返すと、AI エージェントはそれを本文だと思って読みます。Zrawl は種類を付けて、失敗として返します。',
        came: '届いたページ',
        returned: 'Zrawl が返すもの',
        rows: [
          { kind: 'blocked', page: '確認中です。/しばらくお待ちください', meaning: kindsJa.blocked },
          { kind: 'thin', page: '読み込んでいます', meaning: kindsJa.thin },
        ],
        count:
          rest > 0
            ? say`${'pages_total'} ページのうち ${'pages_read'} ページを読み、残りは種類の付いた失敗でした。偽の成功は ${'false_success'} 件です。`
            : say`${'pages_total'} ページのうち ${'pages_read'} ページを読みました。偽の成功は ${'false_success'} 件です。`,
      },
      part: {
        title: '長いページは/必要な所だけ/取り出せる',
        ask: '指定を選ぶと、返ってくる所が変わります',
        options: [
          { id: 'outline', flag: '--outline', use: '見出しの一覧だけを返す' },
          { id: 'section', flag: '--section 3', use: '番号で選んだ節を返す' },
          { id: 'query', flag: '--query "純関数"', use: '言葉に関係する節を返す' },
          { id: 'select', flag: '--select "main pre"', use: 'CSS セレクターに合う要素を返す' },
        ],
        credit: '最初の画面と同じ、React の公式文書（CC BY 4.0）を読んだ結果です。長い節は途中まで載せています。',
      },
      guard: {
        title: '手元の/ネットワークには/触らせない',
        text: '検索結果や AI エージェントから来た URL は、行き先が分かりません。`--public-only` を付けると、手元のネットワークへの接続を断ります。',
        from: '外から来た URL',
      },
      results: { title: '自分の PC で/測った結果', note: 'Linux の PC 1 台で測りました。', rows: rows('ja'), f1: f1('ja') },
      pipe: {
        title: '読むページは /ZigXNG で探せる',
        text: 'URL がまだ決まっていないときは、ZigXNG の検索結果をそのまま渡せます。',
        button: 'ZigXNG を見る',
        urls: 'ZigXNG が見つけた URL',
        texts: 'Zrawl が読んだページ',
      },
      start: {
        title: '実行ファイル /1 つで動く',
        text: 'Zig 0.17.1 で書いた、Linux x86_64 用の実行ファイル 1 つです。配布用の実行ファイルはまだないので、手元でビルドしてください。',
        needs: {
          title: '用意するもの',
          items: [
            'Zig 0.17.1。`~/.local/bin/zig` に置くか、`ZIG_BIN` で場所を渡す',
            tools,
            'ブラウザが必要なページのために、Chrome、Chromium、Brave のどれか',
          ],
        },
        steps: [
          { title: '手元に持ってくる', code: cmd.get },
          { title: 'C のライブラリを作る', code: cmd.libs },
          { title: 'ビルドする', code: cmd.build },
          { title: '読む', code: cmd.run },
        ],
        copy: 'コピー',
        copied: 'コピーしました',
        docs: {
          title: '文書',
          links: [
            { label: '使い方（README）', path: 'README.ja.md' },
            { label: '設計と測定の文書', path: 'docs/README.md' },
            { label: '守っているものと報告先（英語）', path: 'SECURITY.md' },
          ],
        },
      },
      footer: {
        license: 'ライセンスは BSD-3-Clause です。',
        sections: '節へのリンク',
        credit: 'SQLite の文書はパブリックドメインです。',
        fonts: '書体（OFL-1.1）:',
      },
    });
  }
  return {
    meta: {
      title: 'Zrawl: turn a URL into Markdown',
      description:
        'A Linux command that turns web pages, PDFs, Office files and posts on X or Reddit into Markdown, text or JSON. No login, no API key.',
      ogAlt: 'Give it a URL, get the text back. Zrawl',
    },
    nav: { label: 'Main', skip: 'Skip to content', other: '日本語', home: 'Zrawl, top of page' },
    hero: {
      title: ['Give it', 'a URL,', 'get the', 'text back'],
      lead: 'Zrawl is a command that turns web pages and PDFs into Markdown. It reads most pages without opening a browser.',
      start: 'Set it up',
      source: 'View on GitHub',
      press: 'Keep only the text',
      release: 'Show the whole page',
      parts: { head: 'Page settings', menu: 'Menu', toc: 'Contents', footer: 'Footer', script: 'Scripts' },
      credit: {
        before: 'Source: ',
        title: 'Keeping Components Pure',
        after: ', React docs (CC BY 4.0). This is the start of the Markdown Zrawl returned.',
      },
      result: 'The text Zrawl returned',
    },
    film: { title: 'A film about ZigXNG and Zrawl', open: 'Watch the film' },
    steps: {
      title: 'It tries the light way first',
      text: 'Zrawl stops as soon as it has the whole body. It moves to the next step only when something is missing, so most pages never start a browser.',
      ask: 'Pick a page to see where Zrawl stops',
      names: [
        { name: 'Public API' },
        { name: 'HTTP' },
        { name: 'JavaScript', detail: 'built-in QuickJS-NG' },
        { name: 'Browser' },
        { name: 'Headed browser' },
      ],
      cases: [
        { label: 'A post on X', stop: 1, note: 'The public API has the post, so Zrawl stops here.' },
        { label: 'A PDF', stop: 2, note: 'Zrawl fetches the file over HTTP, reads it and stops.' },
        { label: 'A page drawn by scripts', stop: 3, note: 'Zrawl runs the page’s own scripts without a browser.' },
        { label: 'A page that needs a browser', stop: 4, note: 'Only now does Zrawl use Chrome.' },
      ],
      count: say`Chrome ran for ${'chrome_pages'} of ${'pages_total'} everyday pages.`,
    },
    reads: {
      title: 'What it reads without a login or an API key',
      rows: ['Web pages', 'PDF', 'Word, Excel, PowerPoint', 'X, Bluesky, Reddit', 'YouTube, Stack\u00a0Exchange'],
    },
    failure: {
      title: 'When it cannot read a page, it tells you why',
      text: 'If a challenge page or an empty body comes back as a success, an AI agent will read it as the article. Zrawl returns a failure with a type.',
      came: 'What arrived',
      returned: 'What Zrawl returns',
      rows: [
        { kind: 'blocked', page: 'Checking your browser. Please wait', meaning: kindsEn.blocked },
        { kind: 'thin', page: 'Loading', meaning: kindsEn.thin },
      ],
      count:
        rest > 0
          ? say`It read ${'pages_read'} of ${'pages_total'} pages and returned typed failures for the rest. False successes: ${'false_success'}.`
          : say`It read ${'pages_read'} of ${'pages_total'} pages. False successes: ${'false_success'}.`,
    },
    part: {
      title: 'Take only the part you need',
      ask: 'Pick an option to see what comes back',
      options: [
        { id: 'outline', flag: '--outline', use: 'Return the list of headings' },
        { id: 'section', flag: '--section 3', use: 'Return one section by its number' },
        { id: 'query', flag: '--query "pure function"', use: 'Return the sections related to a phrase' },
        { id: 'select', flag: '--select "main pre"', use: 'Return the elements that match a CSS selector' },
      ],
      credit: 'Output for the same page of the React docs (CC BY 4.0) as at the top. Long sections are cut short here.',
    },
    guard: {
      title: 'Keep unknown URLs out of your network',
      text: 'You do not know where a URL from a search or an agent leads. With `--public-only`, Zrawl refuses to connect to your local network.',
      from: 'URLs from outside',
    },
    results: { title: 'Measured on one PC', note: 'Measured on one Linux PC.', rows: rows('en'), f1: f1('en') },
    pipe: {
      title: 'Find the pages with ZigXNG',
      text: 'If you do not have the URLs yet, pipe in the search results from ZigXNG.',
      button: 'See ZigXNG',
      urls: 'URLs that ZigXNG found',
      texts: 'Pages that Zrawl read',
    },
    start: {
      title: 'One binary, nothing else to run',
      text: 'Zrawl is a single Linux x86_64 binary written in Zig 0.17.1. There is no prebuilt binary yet, so build it from source.',
      needs: {
        title: 'What you need',
        items: [
          'Zig 0.17.1 at `~/.local/bin/zig`, or its path in `ZIG_BIN`',
          tools,
          'Chrome, Chromium or Brave, for the pages that need a browser',
        ],
      },
      steps: [
        { title: 'Get the source', code: cmd.get },
        { title: 'Prepare the C libraries', code: cmd.libs },
        { title: 'Build', code: cmd.build },
        { title: 'Read a page', code: cmd.run },
      ],
      copy: 'Copy',
      copied: 'Copied',
      docs: {
        title: 'Documents',
        links: [
          { label: 'How to use it (README)', path: 'README.md' },
          { label: 'Design and measurements (Japanese)', path: 'docs/README.md' },
          { label: 'Security and how to report', path: 'SECURITY.md' },
        ],
      },
    },
    footer: {
      license: 'Zrawl is released under BSD-3-Clause.',
      sections: 'Sections',
      credit: 'The SQLite documentation is in the public domain.',
      fonts: 'Typefaces (OFL-1.1):',
    },
  };
}

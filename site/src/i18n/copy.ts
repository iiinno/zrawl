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
  footer: { license: string; sections: string; credit: string; fonts: string; author: string };
}

const rest = numbers.pages_total - numbers.pages_read;
/** 比べた相手より高いときだけ「次に高い」と言える */
const leads = numbers.article_f1 !== null && numbers.article_f1_next !== null && numbers.article_f1 > numbers.article_f1_next;

function rows(lang: Lang): Copy['results']['rows'] {
  const ja = lang === 'ja';
  const all: { value: string | null; unit: string; label: string | null }[] = [
    { value: fact('median_s'), unit: ja ? '秒' : 's', label: ja ? '1 ページの処理時間（中央値）' : 'median time per page' },
    { value: fact('median_mib'), unit: 'MiB', label: ja ? 'メモリ使用量（中央値）' : 'median memory' },
    {
      value: fact('pages_read'),
      unit: say`/ ${'pages_total'}` ?? '',
      label: ja ? '日常的に使うページの取得成功数' : 'everyday pages read',
    },
    { value: fact('false_success'), unit: ja ? '件' : '', label: ja ? '偽の成功' : 'false successes' },
    {
      value: fact('batch_s'),
      unit: ja ? '秒' : 's',
      label: ja ? say`${'batch_urls'} 件の URL を一括取得した時間` : say`for ${'batch_urls'} URLs in one run`,
    },
    { value: fact('binary_mib'), unit: 'MiB', label: ja ? '実行ファイルのサイズ' : 'size of the binary' },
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
    ? 'article-extraction-benchmark の 181 記事で評価した F1 スコアです（最大値は 1）。'
    : 'F1 score on the 181 articles of article-extraction-benchmark. A perfect score is 1.';
  const compared = ja
    ? `${base}比較対象の中で次に高い値は ${next} でした。`
    : `${base} ${next} was the next best we compared.`;
  return {
    title: ja ? '本文抽出の/精度' : 'Main-text extraction',
    note: bars.length > 1 ? compared : base,
    bars,
  };
}

const kindsJa = { blocked: 'Bot 確認画面などで拒否された', thin: '本文がほとんどない' };
const kindsEn = { blocked: 'Refused, for example by a challenge page', thin: 'Almost no text on the page' };

const archive = 'zrawl-v0.1.1-linux-x86_64';
const install = (repoUrl: string) => ({
  get: `curl -LO ${repoUrl}/releases/download/v0.1.1/${archive}.tar.gz`,
  unpack: `tar xzf ${archive}.tar.gz\ncd ${archive}`,
  run: './zrawl auto https://example.com/',
});

/** 英数字と、すぐ後ろの助詞や助数詞を離さない（「1」と「つ」、「Zrawl」と「は」が別の行にならない） */
const tie = (text: string) => text.replace(/(\d) (?=[^\x00-\x7f])|([A-Za-z_)`]) (?=[ぁ-ん])/g, '$1$2\u00a0');
const tieAll = <T,>(value: T): T => {
  if (typeof value === 'string') return tie(value) as T;
  if (Array.isArray(value)) return value.map(tieAll) as T;
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, tieAll(v)])) as T;
  return value;
};

export function copy(lang: Lang, repoUrl: string, repo: string): Copy {
  const cmd = install(repoUrl);
  if (lang === 'ja') {
    return tieAll<Copy>({
      meta: {
        title: 'Zrawl: URL を Markdown にするコマンド',
        description:
          'Web ページ、PDF、Office 文書、X や Reddit の投稿を、Markdown・テキスト・JSON で出力するコマンドラインツール。ログインや API キーは不要です。',
        ogAlt: 'URL を渡すと本文だけ返ってくる。Zrawl',
      },
      nav: { label: 'メイン', skip: '本文へ移動', other: 'English', home: 'Zrawl のトップ' },
      hero: {
        title: ['URL を', '渡すと', '本文だけ', '返ってくる'],
        lead: 'Zrawl は、Web ページや PDF を Markdown にするコマンドラインツールです。ほとんどのページをブラウザなしで取得できます。',
        start: '使い始める',
        source: 'GitHub で見る',
        press: '本文だけにする',
        release: '元のページに戻す',
        parts: { head: 'ページの設定', menu: 'メニュー', toc: '目次', footer: 'フッター', script: 'スクリプト' },
        credit: {
          before: '出典: React の公式ドキュメント',
          title: 'コンポーネントを純粋に保つ',
          after: '（CC BY 4.0）。Zrawl が返した Markdown の先頭です。',
        },
        result: 'Zrawl が返した本文',
      },
      film: { title: 'ZigXNG と Zrawl の動画', open: '動画を見る' },
      steps: {
        title: '軽い方法から/順に試す',
        text: '本文がそろった段階で停止します。足りないときだけ次の段階へ進むので、ほとんどのページではブラウザを起動しません。',
        ask: 'ページの種類を選ぶと、停止する段階が変わります',
        names: [
          { name: '公開API' },
          { name: 'HTTP' },
          { name: 'JavaScript', detail: '組み込みの QuickJS-NG' },
          { name: 'ブラウザ' },
          { name: '画面付きブラウザ' },
        ],
        cases: [
          { label: 'X の投稿', stop: 1, note: '公開API から取得して、ここで停止します。' },
          { label: 'PDF', stop: 2, note: 'HTTP で取得し、本文に変換して停止します。' },
          { label: 'JavaScript で本文を描画するページ', stop: 3, note: 'ページのスクリプトを、ブラウザなしで実行します。' },
          { label: 'ブラウザが必要なページ', stop: 4, note: 'ここで初めてヘッドレス Chrome を起動します。' },
        ],
        count: say`日常的に使う ${'pages_total'} ページのうち、Chrome を起動したのは ${'chrome_pages'} ページでした。`,
      },
      reads: {
        title: 'ログインも /API\u00a0キーもなしで/取得できるもの',
        rows: ['Web ページ', 'PDF', 'Word、Excel、/PowerPoint', 'X、Bluesky、/Reddit', 'YouTube、/Stack\u00a0Exchange'],
      },
      failure: {
        title: '失敗を/成功として/扱わない',
        text: 'Bot 確認画面や空の本文を「成功」として返すと、AI エージェントはそれを本文として読んでしまいます。Zrawl は種別付きのエラーを返します。',
        came: 'サイトの応答',
        returned: 'Zrawl の結果',
        rows: [
          { kind: 'blocked', page: '確認中です。/しばらくお待ちください', meaning: kindsJa.blocked },
          { kind: 'thin', page: '読み込んでいます', meaning: kindsJa.thin },
        ],
        count:
          rest > 0
            ? say`${'pages_total'} ページのうち ${'pages_read'} ページを取得し、残りは種別付きエラーでした。偽の成功は ${'false_success'} 件です。`
            : say`${'pages_total'} ページのうち ${'pages_read'} ページを取得しました。偽の成功は ${'false_success'} 件です。`,
      },
      part: {
        title: '長いページから/必要な箇所だけ/取り出せる',
        ask: 'オプションを選ぶと、出力が変わります',
        options: [
          { id: 'outline', flag: '--outline', use: '見出しの一覧を出力' },
          { id: 'section', flag: '--section 3', use: '番号で指定したセクションを抽出' },
          { id: 'query', flag: '--query "純関数"', use: 'キーワードに関連する箇所を抽出' },
          { id: 'select', flag: '--select "main pre"', use: 'CSS セレクターに一致する要素を抽出' },
        ],
        credit: 'ページ冒頭と同じ、React の公式ドキュメント（CC BY 4.0）の取得結果です。長いセクションは途中で省略しています。',
      },
      guard: {
        title: 'プライベート/ネットワークへの/接続を遮断',
        text: '検索結果や AI エージェントから受け取った URL は、接続先が安全とは限りません。`--public-only` を付けると、プライベートネットワークへの接続を遮断します。',
        from: '外部から受け取った URL',
      },
      results: { title: '1 台の PC での/計測結果', note: 'Linux の PC 1 台で計測しました。', rows: rows('ja'), f1: f1('ja') },
      pipe: {
        title: '検索は ZigXNG、/本文の取得は Zrawl',
        text: 'ZigXNG が見つけた URL を、パイプでそのまま Zrawl に渡せます。検索から本文の取得まで 1 行で済みます。',
        button: 'ZigXNG を見る',
        urls: 'ZigXNG が見つけた URL',
        texts: 'Zrawl が取得したページ',
      },
      start: {
        title: 'ダウンロードして/すぐ使える',
        text: 'Zig 製の実行ファイルを配布しています。コマンドは Linux の例です。macOS と Windows の手順は README にあります。',
        needs: {
          title: '動作環境',
          items: [
            'Linux x86_64、macOS 13 以降、Windows 10 以降のいずれか',
            'ブラウザが必要なページでは、Chrome、Chromium、Brave、Edge のいずれか',
          ],
        },
        steps: [
          { title: 'ダウンロード', code: cmd.get },
          { title: '展開', code: cmd.unpack },
          { title: '実行', code: cmd.run },
        ],
        copy: 'コピー',
        copied: 'コピーしました',
        docs: {
          title: 'ドキュメント',
          links: [
            { label: '使い方（README）', path: 'README.ja.md' },
            { label: '設計と計測結果', path: 'docs/README.md' },
            { label: 'セキュリティ方針と脆弱性の報告（英語）', path: 'SECURITY.md' },
          ],
        },
      },
      footer: {
        license: 'ライセンスは BSD-3-Clause です。',
        sections: 'セクションへのリンク',
        credit: 'SQLite のドキュメントはパブリックドメインです。',
        fonts: 'フォント（OFL-1.1）:',
        author: '作者のポートフォリオ',
      },
    });
  }
  return {
    meta: {
      title: 'Zrawl: turn a URL into Markdown',
      description:
        'A command-line tool that turns web pages, PDFs, Office files and posts on X or Reddit into Markdown, text or JSON. No login, no API key.',
      ogAlt: 'Give it a URL, get the text back. Zrawl',
    },
    nav: { label: 'Main', skip: 'Skip to content', other: '日本語', home: 'Zrawl, top of page' },
    hero: {
      title: ['Give it', 'a URL,', 'get the', 'text back'],
      lead: 'Zrawl is a command-line tool that turns web pages and PDFs into Markdown. It fetches most pages without a browser.',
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
      title: 'It tries the lightest way first',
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
        { label: 'A page that needs a browser', stop: 4, note: 'Only now does Zrawl start headless Chrome.' },
      ],
      count: say`Chrome ran for ${'chrome_pages'} of ${'pages_total'} everyday pages.`,
    },
    reads: {
      title: 'What it reads without a login or an API key',
      rows: ['Web pages', 'PDF', 'Word, Excel, PowerPoint', 'X, Bluesky, Reddit', 'YouTube, Stack\u00a0Exchange'],
    },
    failure: {
      title: 'Never reports a failure as a success',
      text: 'If a challenge page or an empty body comes back as a success, an AI agent will read it as the article. Zrawl returns a typed failure instead.',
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
      title: 'Block access to your private network',
      text: 'You do not know where a URL from a search or an agent leads. With `--public-only`, Zrawl refuses to connect to private networks.',
      from: 'URLs from outside',
    },
    results: { title: 'Measured on one PC', note: 'Measured on one Linux PC.', rows: rows('en'), f1: f1('en') },
    pipe: {
      title: 'ZigXNG finds the pages. Zrawl reads them.',
      text: 'Pipe the URLs ZigXNG finds straight into Zrawl. One line takes you from a search to the text.',
      button: 'See ZigXNG',
      urls: 'URLs that ZigXNG found',
      texts: 'Pages that Zrawl read',
    },
    start: {
      title: 'Download it and run it',
      text: 'Zrawl comes as a binary written in Zig. These are the commands for Linux. The README has the steps for macOS and Windows.',
      needs: {
        title: 'What you need',
        items: [
          'Linux x86_64, macOS 13 or later, or Windows 10 or later',
          'Chrome, Chromium, Brave or Edge, for the pages that need a browser',
        ],
      },
      steps: [
        { title: 'Download', code: cmd.get },
        { title: 'Unpack', code: cmd.unpack },
        { title: 'Run', code: cmd.run },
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
      author: 'Author’s portfolio',
    },
  };
}

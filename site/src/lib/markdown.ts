/** Zrawl が返した Markdown を、記号を残したまま組むための部品 */
export type Span = { text: string; kind: 'text' | 'mark' | 'strong' | 'code' };
export type Line = { kind: 'h1' | 'h2' | 'p' | 'li' | 'code'; mark: string; spans: Span[] };

const inline = /(\*\*|\*|`|\[|\]\([^)]*\))/;

function spans(source: string): Span[] {
  const out: Span[] = [];
  let strong = false;
  let code = false;
  for (const text of source.split(inline)) {
    if (!text) continue;
    if (inline.test(text)) {
      if (text === '**') strong = !strong;
      if (text === '`') code = !code;
      out.push({ text, kind: 'mark' });
    } else {
      out.push({ text, kind: code ? 'code' : strong ? 'strong' : 'text' });
    }
  }
  return out;
}

export function parse(markdown: string): Line[] {
  const lines: Line[] = [];
  let fence: string[] | null = null;
  for (const line of markdown.split('\n')) {
    if (line.startsWith('```')) {
      if (fence) lines.push({ kind: 'code', mark: '```', spans: [{ text: fence.join('\n'), kind: 'text' }] });
      fence = fence ? null : [];
    } else if (fence) {
      fence.push(line);
    } else if (line.trim()) {
      const [, mark, rest] = line.match(/^(#+ |- )?(.*)$/)!;
      const kind = !mark ? 'p' : mark === '- ' ? 'li' : mark === '# ' ? 'h1' : 'h2';
      lines.push({ kind, mark: (mark ?? '').trim(), spans: spans(rest) });
    }
  }
  return lines;
}

/** `zrawl --outline` の 1 行 */
export type Section = { id: number; row: string; body: Line[] };

/** 見出しの一覧と本文を突き合わせて、節ごとに分ける。一覧の番号がそのまま `--section` の番号になる */
export function sections(markdown: string, outline: string): Section[] {
  const rows = outline.trim().split('\n');
  const chunks: string[][] = [[]];
  let fenced = false;
  for (const line of markdown.split('\n')) {
    if (line.startsWith('```')) fenced = !fenced;
    if (!fenced && /^#+ /.test(line)) chunks.push([]);
    chunks.at(-1)!.push(line);
  }
  // 先頭は空、その次は --keep-title で足した題名。一覧の 1 番は、題名の下の見出しのない文
  const bodies = chunks.slice(1);
  if (bodies.length !== rows.length) throw new Error(`節の数が合わない: 本文 ${bodies.length}、一覧 ${rows.length}`);
  return rows.map((row, i) => ({ id: i + 1, row, body: parse(bodies[i].join('\n')).filter((l) => l.kind !== 'h1') }));
}

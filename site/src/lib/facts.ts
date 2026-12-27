import facts from '../data/facts.json';

const raw = facts.zrawl;
type Key = keyof typeof raw;

/** 表示の桁。ここにない項目は、JSON の値をそのまま出す */
const digits: Partial<Record<Key, number>> = {
  median_s: 2,
  median_mib: 1,
  batch_s: 1,
  article_f1: 4,
  article_f1_next: 4,
};

/** 値を画面の文字にする。測定待ち（null）は null のまま返す */
export function fact(key: Key): string | null {
  const value: string | number | null = raw[key];
  if (value === null) return null;
  return typeof value === 'number' ? value.toFixed(digits[key] ?? 0) : value;
}

/** 文の中の数字を組み立てる。1 つでも測定待ちなら、その文ごと null にする */
export function say(parts: TemplateStringsArray, ...keys: Key[]): string | null {
  const values = keys.map(fact);
  if (values.includes(null)) return null;
  return parts.reduce((text, part, i) => text + part + (values[i] ?? ''), '');
}

export const numbers = raw;

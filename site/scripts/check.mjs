// 本番ビルドを base つきで配り、実際のブラウザで確かめる: npm run check
// 6 つの幅 × 日英: 横のはみ出し、切れた文字、小さい押す所、コンソールのエラー、外部への通信、リンク切れ、絞った書体にない文字
// --shots を付けると、shots/ に 1440px と 390px の全体を撮る
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { base, site } from '../site.config.mjs';
import { serve } from './serve.mjs';
import { open } from './browser.mjs';

const dir = path.resolve(import.meta.dirname, '..');
const { server, url } = await serve();
const browser = await open();
const stop = () => { browser.close(); server.close(); };
setTimeout(() => { console.error('55 秒で終わらなかった'); stop(); process.exit(1); }, 55_000).unref();

const probe = `
  const box = (e) => e.getBoundingClientRect();
  const seen = (e) => e.checkVisibility() && !e.closest('.vh, .skip, [aria-hidden]');
  const name = (e) => (e.textContent.trim() || e.getAttribute('aria-label') || e.tagName).slice(0, 24);
  const bad = [];
  if (document.documentElement.scrollWidth > innerWidth) bad.push('横にはみ出す ' + document.documentElement.scrollWidth);
  for (const e of document.querySelectorAll('h1, h2, h3, p, li, dt, dd, span, b, a, button, code, pre, label, small')) {
    if (!seen(e) || !e.textContent.trim()) continue;
    const range = document.createRange(); range.selectNodeContents(e); const r = range.getBoundingClientRect();
    if (r.width && (r.right > innerWidth + 1 || r.left < -1)) bad.push('画面の外の文字 ' + name(e));
    const s = getComputedStyle(e);
    if (e.scrollWidth > e.clientWidth + 2 && e.clientWidth && s.display !== 'inline') bad.push('枠から出る文字 ' + name(e));
    if (parseFloat(s.fontSize) < 13) bad.push('小さい文字 ' + s.fontSize + ' ' + name(e));
  }
  for (const e of document.querySelectorAll('a, button, label, summary')) {
    if (!seen(e) || e.closest('p') && e.tagName === 'A') continue;
    if (box(e).height < 44 || box(e).width < 44) bad.push('小さい押す所 ' + name(e) + ' ' + Math.round(box(e).width) + 'x' + Math.round(box(e).height));
  }
  const levels = [...document.querySelectorAll('h1, h2, h3')].map((h) => +h.tagName[1]);
  if (levels.filter((n) => n === 1).length !== 1 || levels.some((n, i) => i && n > levels[i - 1] + 1)) bad.push('見出しの順序 ' + levels);
  const chars = new Set(document.body.innerText + document.title);
  return { bad: [...new Set(bad)], chars: [...chars].filter((c) => c > '\\u2E7F').join(''), links: [...document.querySelectorAll('a[href], link[href], img[src], video[src]')].map((e) => e.href || e.src), ids: [...document.querySelectorAll('[id]')].map((e) => e.id) };`;

const known = new Set(readFileSync(path.join(dir, 'src/fonts/chars.txt'), 'utf8'));
const shots = process.argv.includes('--shots');
if (shots) mkdirSync(path.join(dir, 'shots'), { recursive: true });
let failed = 0;
const jobs = ['ja', 'en', '404'].flatMap((lang) => [320, 390, 768, 1024, 1440, 1920].map((width) => ({ lang, width })));
await Promise.all(Array.from({ length: 5 }, async () => {
  for (let job = jobs.shift(); job; job = jobs.shift()) {
    const { lang, width } = job;
    const page = await browser.page({ width, height: width < 700 ? 844 : 900, reduced: true });
    await page.go(url + { ja: '', en: 'en/', 404: 'no-such-page/' }[lang]);
    const { bad, chars, links, ids } = await page.run(probe);
    const origin = new URL(url).origin;
    bad.push(...page.problems.filter((p) => !(lang === '404' && p.includes('404'))));
    bad.push(...page.requests.filter((r) => !r.startsWith(origin) && !r.startsWith('data:')).map((r) => `外部への通信 ${r}`));
    const missing = [...chars].filter((c) => !known.has(c)).join('');
    if (missing) bad.push(`書体にない文字 ${missing}（scripts/fonts.sh を実行する）`);
    for (const link of new Set(links)) {
      const { pathname, hash, origin: from } = new URL(link);
      if (from !== origin && !(from === site && pathname.startsWith(base))) continue;
      const file = path.join(dir, 'dist', decodeURIComponent(pathname.slice(base.length)));
      if (!pathname.startsWith(base) || !existsSync(file)) bad.push(`リンク切れ ${link}`);
      if (hash && !ids.includes(hash.slice(1))) bad.push(`行き先のないリンク ${hash}`);
    }
    failed += bad.length;
    console.log(`${bad.length ? 'NG' : 'ok'} ${lang} ${width}px${bad.map((b) => `\n   ${b}`).join('')}`);
    if (shots && lang !== '404' && (width === 1440 || width === 390)) writeFileSync(path.join(dir, `shots/${lang}-${width}.png`), await page.shot(true));
    await page.close();
  }
}));
stop();
console.log(failed ? `${failed} 件` : '問題なし');
process.exit(failed ? 1 : 0);

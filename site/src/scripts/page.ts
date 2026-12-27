const still = matchMedia('(prefers-reduced-motion: reduce)');
const token = (name: string) => getComputedStyle(document.documentElement).getPropertyValue(name).trim();
// ビルドで 480ms が .48s に縮むので、単位を見てミリ秒にする
const ms = (name: string) => parseFloat(token(name)) * (token(name).endsWith('ms') ? 1 : 1000);

// 最初の画面: 開いて少しあとに 1 回だけ縮む。その後は押したときだけ
const pile = document.getElementById('pile')!;
const toggle = pile.querySelector<HTMLButtonElement>('.cmd .btn')!;
function setPile(state: 'before' | 'after') {
  pile.dataset.state = state;
  toggle.textContent = (state === 'after' ? toggle.dataset.release : toggle.dataset.press)!;
}
let first = 0;
if (pile.dataset.state === 'before') {
  setPile('before');
  first = window.setTimeout(() => setPile('after'), 1300);
}
requestAnimationFrame(() => requestAnimationFrame(() => pile.setAttribute('data-ready', '')));
toggle.addEventListener('click', () => {
  clearTimeout(first);
  setPile(pile.dataset.state === 'after' ? 'before' : 'after');
});

// 必要な所だけ: 選び直したら、外れた節を上から押して線にし、残る節を送る。高さは CSS が決める
const items = [...document.querySelectorAll<HTMLElement>('#parts > li')];
const options = document.querySelectorAll<HTMLInputElement>('#part input[name="part"]');
const measure = () => items.map((item) => ({ top: item.offsetTop, height: item.offsetHeight }));
let before: ReturnType<typeof measure> | undefined;
function moveParts() {
  const after = measure();
  if (before && !still.matches) {
    const was = before;
    const timing = { duration: ms('--d-5'), easing: token('--ease-press') };
    items.forEach((item, i) => {
      item.getAnimations().forEach((a) => a.cancel());
      const y = was[i].top - after[i].top;
      const grew = after[i].height > was[i].height;
      const scale = was[i].height / after[i].height;
      const from = grew
        ? { transform: `translateY(${y}px)`, clipPath: `inset(0 0 ${after[i].height - was[i].height}px 0)` }
        : { transform: `translateY(${y}px) scaleY(${item.offsetHeight > 8 ? 1 : scale})`, clipPath: 'inset(0)' };
      item.animate([from, { transform: 'none', clipPath: 'inset(0)' }], timing);
    });
  }
  before = after;
}
options.forEach((option) => option.addEventListener('change', moveParts));
// 選ぶ前の位置は、欄に触れたときに測る（読み込みの途中で、画面の外の節を組ませないため）
const picks = document.querySelector('#part .pick')!;
for (const type of ['pointerdown', 'focusin', 'keydown']) picks.addEventListener(type, () => { before = measure(); });

// コピー。できたことは、ボタンの文字と読み上げの両方で知らせる
const said = document.getElementById('said')!;
document.querySelectorAll<HTMLButtonElement>('[data-copy]').forEach((button) => {
  const label = button.querySelector('span')!;
  const idle = label.textContent!;
  let timer = 0;
  button.addEventListener('click', async () => {
    await navigator.clipboard.writeText(button.dataset.copy!);
    label.textContent = said.textContent = button.dataset.done!;
    button.dataset.ok = '';
    clearTimeout(timer);
    timer = window.setTimeout(() => {
      label.textContent = idle;
      said.textContent = '';
      delete button.dataset.ok;
    }, 1800);
  });
});

// 動画: 押したら開いて再生する。帯の中の無音の動きは、指しているあいだだけ
const film = document.querySelector<HTMLDetailsElement>('#film details');
if (film) {
  const video = film.querySelector<HTMLVideoElement>('.film')!;
  const summary = film.querySelector('summary')!;
  const loop = summary.querySelector<HTMLVideoElement>('.loop');
  film.addEventListener('toggle', () => {
    if (!film.open) return;
    loop?.pause();
    video.dataset.open = '';
    video.focus();
    video.play().catch(() => {}); // 自動再生を断る設定では、再生ボタンが残る
  });
  if (loop && !still.matches) {
    const play = () => loop.play().then(() => { summary.dataset.live = ''; }, () => {});
    const stop = () => { loop.pause(); delete summary.dataset.live; };
    summary.addEventListener('pointerenter', play);
    summary.addEventListener('pointerleave', stop);
    summary.addEventListener('focus', play);
    summary.addEventListener('blur', stop);
  }
}

// 後回しにした節（base.css の content-visibility）を、読み込みのあとの空き時間に 1 つずつ組む
const waiting = [...document.querySelectorAll<HTMLElement>('main .sec')];
const later = window.requestIdleCallback ?? ((work: () => void) => setTimeout(work, 50));
const layNext = () => {
  const next = waiting.shift();
  if (!next) return;
  next.style.contentVisibility = 'visible';
  later(layNext);
};
addEventListener('load', () => later(layNext));

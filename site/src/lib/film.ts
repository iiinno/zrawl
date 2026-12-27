import { existsSync } from 'node:fs';
import type { Lang } from '../i18n/copy';
import { asset } from './links';

const has = (name: string) => existsSync(new URL(`file://${process.cwd()}/public/film/${name}`));

/** 動画とポスターがそろった言語だけ、場所を出す。loop-*.mp4 はなくてもよい */
export function film(lang: Lang) {
  const video = `film-${lang}.mp4`;
  const poster = `poster-${lang}.jpg`;
  const loop = `loop-${lang}.mp4`;
  if (!has(video) || !has(poster)) return null;
  return {
    video: asset(`film/${video}`),
    poster: asset(`film/${poster}`),
    loop: has(loop) ? asset(`film/${loop}`) : null,
  };
}

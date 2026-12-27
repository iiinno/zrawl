import { base, blob, site } from '../../site.config.mjs';
import type { Lang } from '../i18n/copy';

/** public/ のファイルの場所。base を付ける */
export const asset = (path: string) => `${base}${path}`;
export const pagePath = (lang: Lang) => (lang === 'ja' ? base : `${base}en/`);
export const pageUrl = (lang: Lang) => new URL(pagePath(lang), site).href;
export const absolute = (path: string) => new URL(asset(path), site).href;
export const blobLicense = blob('LICENSE');

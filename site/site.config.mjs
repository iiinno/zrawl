// 公開先はここだけで決める。持ち主、リポジトリ名、配信の場所を変えるときは、この 1 か所を直す。
const owner = 'iiinno';
const repo = 'zrawl';
const siblingRepo = 'zigxng';
const branch = 'main';

export const site = `https://${owner}.github.io`;
export const base = `/${repo}/`;
export const repoName = repo;
export const repoUrl = `https://github.com/${owner}/${repo}`;
/** リポジトリの中のファイルの場所。例: blob('docs/STATUS.md') */
export const blob = (path) => `${repoUrl}/blob/${branch}/${path}`;
export const tree = (path) => `${repoUrl}/tree/${branch}/${path}`;
/** 相方の公式サイト。日本語は直下、英語は en/ */
export const siblingSite = `${site}/${siblingRepo}/`;
/** 作者のポートフォリオ */
export const authorSite = 'https://portfolio.inoino.workers.dev';

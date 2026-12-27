import { pageUrl } from '../lib/links';

const langs = ['ja', 'en'] as const;

export const GET = () => {
  const links = langs.map((l) => `<xhtml:link rel="alternate" hreflang="${l}" href="${pageUrl(l)}"/>`).join('');
  const urls = langs.map((l) => `<url><loc>${pageUrl(l)}</loc>${links}</url>`).join('');
  const body = `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">${urls}</urlset>\n`;
  return new Response(body, { headers: { 'Content-Type': 'application/xml' } });
};

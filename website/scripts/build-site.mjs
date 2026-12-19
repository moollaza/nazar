// Builds the deployable site into dist/: compiles Tailwind, writes the first
// catalog page into index.html for crawlers that skip JavaScript, and
// generates the /services/ directory. Workers Builds runs this through the
// `build.command` in wrangler.jsonc.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const ROOT = new URL('../../', import.meta.url).pathname;
const SITE = `${ROOT}website/`;
const OUT = `${ROOT}dist/`;
const ORIGIN = 'https://usenazar.com';
const DESKTOP_PAGE_SIZE = 30;
const MOBILE_PAGE_SIZE = 12;

const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const host = (u) => { try { return new URL(u).hostname.replace(/^www\./, ''); } catch { return ''; } };
const roundedTotal = (n) => `${(Math.floor(n / 100) * 100).toLocaleString('en-US')}+`;

rmSync(OUT, { recursive: true, force: true });
cpSync(SITE, OUT, {
  recursive: true,
  filter: (src) => !/\/website\/(scripts|tests|site\.src\.css|\.gitignore|\.nojekyll)$/.test(src),
});

execFileSync(`${ROOT}node_modules/.bin/tailwindcss`, ['-i', `${SITE}site.src.css`, '-o', `${OUT}site.css`, '--minify'], {
  cwd: SITE,
  stdio: ['ignore', 'ignore', 'inherit'],
});

const catalog = JSON.parse(readFileSync(`${SITE}catalog.json`, 'utf8')).sort((a, b) => a.name.localeCompare(b.name));

// The page script renders the same markup from catalog.json on load; the class
// strings come from it so the two cannot drift.
const indexHtml = readFileSync(`${SITE}index.html`, 'utf8');
const constant = (name) => {
  const m = indexHtml.match(new RegExp(`const ${name} = '([^']+)'`));
  if (!m) throw new Error(`${name} not found in index.html`);
  return m[1];
};
const CHIP_CLASS = constant('CHIP_CLASS');
const CARD_CLASS = constant('CARD_CLASS');

const counts = {};
for (const s of catalog) counts[s.category] = (counts[s.category] || 0) + 1;
const categories = Object.entries(counts).sort((a, b) => b[1] - a[1]);

const blocks = {
  chips: categories
    .map(([c, n]) => `<button type="button" data-category="${esc(c)}" class="${CHIP_CLASS}" aria-pressed="false">${esc(c)} <span class="ml-1 opacity-60">${n}</span></button>`)
    .join(''),
  cards: catalog
    .slice(0, DESKTOP_PAGE_SIZE)
    .map((s, i) =>
      `<li${i >= MOBILE_PAGE_SIZE ? ' class="max-sm:hidden"' : ''}><a href="${esc(s.base_url)}" target="_blank" rel="noopener noreferrer" class="${CARD_CLASS}" data-fathom-event="services.status_page.click"><span class="flex min-w-0 flex-1 items-baseline gap-2"><span class="truncate text-sm font-medium text-text-primary">${esc(s.name)}</span><span class="truncate text-xs text-text-tertiary">${esc(host(s.base_url))}</span></span><span class="shrink-0 text-xs text-text-tertiary">${esc(s.category)}</span></a></li>`)
    .join(''),
  showing: `Showing ${DESKTOP_PAGE_SIZE} of ${roundedTotal(catalog.length)} services`,
  pages: `Page 1 of ${Math.ceil(catalog.length / DESKTOP_PAGE_SIZE)}`,
};
let index = indexHtml;
for (const [name, html] of Object.entries(blocks)) {
  const marker = new RegExp(`(<!-- prerender:${name} -->)(<!-- /prerender:${name} -->)`);
  if (!marker.test(index)) throw new Error(`marker prerender:${name} missing from index.html`);
  index = index.replace(marker, (_, open, close) => `${open}${html}${close}`);
}
writeFileSync(`${OUT}index.html`, index);

// /services/: every service by category, each name linked to the service's own
// site where one is known. Status page URLs stay on the homepage cards only.
const homepages = JSON.parse(readFileSync(`${SITE}scripts/service-homepages.json`, 'utf8'));
const byCategory = new Map();
for (const s of catalog) {
  if (!byCategory.has(s.category)) byCategory.set(s.category, []);
  byCategory.get(s.category).push(s);
}
const sections = [...byCategory.keys()]
  .sort((a, b) => a.localeCompare(b))
  .map((cat) => {
    const items = byCategory
      .get(cat)
      .map((s) => {
        const url = homepages[s.id];
        return `          <li>${url ? `<a href="${esc(url)}" rel="noopener noreferrer">${esc(s.name)}</a>` : esc(s.name)}</li>`;
      })
      .join('\n');
    return `        <section>\n          <h2>${esc(cat)}</h2>\n          <ul>\n${items}\n          </ul>\n        </section>`;
  })
  .join('\n');

const total = roundedTotal(catalog.length);
const template = readFileSync(`${SITE}scripts/services.template.html`, 'utf8');
const directory = template
  .replaceAll('{{total}}', total)
  .replace('{{sections}}', sections)
  .replace('{{canonical}}', `${ORIGIN}/services/`);
mkdirSync(`${OUT}services`, { recursive: true });
writeFileSync(`${OUT}services/index.html`, directory);

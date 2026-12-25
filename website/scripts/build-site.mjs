// Builds the deployable site into dist/: copies in the app's catalog, compiles
// Tailwind, writes the first catalog page into index.html for crawlers that
// skip JavaScript, generates the /services/ directory, and adds analytics to
// every page. Workers Builds runs this through the `build.command` in wrangler.jsonc.
import { cpSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('../../', import.meta.url));
const SITE = `${ROOT}website/`;
const OUT = `${ROOT}dist/`;
const CATALOG = `${ROOT}Resources/catalog.json`;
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
cpSync(CATALOG, `${OUT}catalog.json`);

execFileSync(`${ROOT}node_modules/.bin/tailwindcss`, ['-i', `${SITE}site.src.css`, '-o', `${OUT}site.css`, '--minify'], {
  cwd: SITE,
  stdio: ['ignore', 'ignore', 'inherit'],
});

const catalog = JSON.parse(readFileSync(CATALOG, 'utf8')).sort((a, b) => a.name.localeCompare(b.name));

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

const chips = categories
  .map(([c, n]) => `<button type="button" data-category="${esc(c)}" class="${CHIP_CLASS}" aria-pressed="false">${esc(c)} <span class="ml-1 opacity-80">${n}</span></button>`)
  .join('');
const cards = catalog
  .slice(0, DESKTOP_PAGE_SIZE)
  .map((s, i) =>
    `<li${i >= MOBILE_PAGE_SIZE ? ' class="max-sm:hidden"' : ''}><a href="${esc(s.base_url)}" target="_blank" rel="noopener noreferrer" class="${CARD_CLASS}" data-fathom-event="services.status_page.click"><span class="flex min-w-0 flex-1 items-baseline gap-2"><span class="truncate text-sm font-medium text-text-primary">${esc(s.name)}</span><span class="truncate text-xs text-text-tertiary">${esc(host(s.base_url))}</span></span><span class="shrink-0 text-xs text-text-tertiary">${esc(s.category)}</span></a></li>`)
  .join('');

// Each edit must match exactly once, so a markup change in index.html fails
// the build instead of shipping a page without the prerender.
const replaceOnce = (html, from, to) => {
  const count = html.split(from).length - 1;
  if (count !== 1) throw new Error(`expected one match in index.html, found ${count}: ${from}`);
  return html.replace(from, () => to);
};
// The page size depends on the screen width, so the pager and the "Showing N"
// count wait for the page script.
let index = indexHtml;
for (const [from, to] of [
  ['aria-pressed="true">All</button>', `aria-pressed="true">All</button>${chips}`],
  ['<div id="catalog-loading" class="py-16', '<div id="catalog-loading" class="hidden py-16'],
  ['<ul id="catalog-list" class="hidden grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3"></ul>', `<ul id="catalog-list" class="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3" data-prerendered>${cards}</ul>`],
  ['<span id="catalog-showing" aria-live="polite">Showing all services</span>', `<span id="catalog-showing" aria-live="polite">${roundedTotal(catalog.length)} services</span>`],
]) index = replaceOnce(index, from, to);
writeFileSync(`${OUT}index.html`, index);

// /services/: every service by category, each name linked to the service's own
// site where one is known. Status page URLs stay on the homepage cards only.
const homepages = JSON.parse(readFileSync(`${SITE}scripts/service-homepages.json`, 'utf8'));
const unknown = Object.keys(homepages).filter((id) => !catalog.some((s) => s.id === id));
if (unknown.length) throw new Error(`service-homepages.json has ids missing from catalog.json: ${unknown.join(', ')}`);
const byCategory = new Map();
for (const s of catalog) {
  if (!byCategory.has(s.category)) byCategory.set(s.category, []);
  byCategory.get(s.category).push(s);
}
const slug = (cat) => cat.toLowerCase().replace(/&/g, 'and').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
const categoryNames = [...byCategory.keys()].sort((a, b) => a.localeCompare(b));
const categoryIndex = categoryNames
  .map((cat) => `        <a class="chip" href="#${slug(cat)}">${esc(cat)} <span>${byCategory.get(cat).length}</span></a>`)
  .join('\n');
const sections = categoryNames
  .map((cat) => {
    const items = byCategory
      .get(cat)
      .map((s) => {
        const url = homepages[s.id];
        return `            <li>${url ? `<a href="${esc(url)}" rel="noopener noreferrer">${esc(s.name)}</a>` : `<span>${esc(s.name)}</span>`}</li>`;
      })
      .join('\n');
    return `        <section id="${slug(cat)}">\n          <h2>${esc(cat)}</h2>\n          <ul>\n${items}\n          </ul>\n          <a class="to-top" href="#main">Back to top</a>\n        </section>`;
  })
  .join('\n');

const total = roundedTotal(catalog.length);
const template = readFileSync(`${SITE}scripts/services.template.html`, 'utf8');
const directory = template
  .replaceAll('{{total}}', total)
  .replace('{{index}}', () => categoryIndex)
  .replace('{{sections}}', () => sections);
if (directory.includes('{{')) throw new Error('unfilled placeholder in services.template.html');
mkdirSync(`${OUT}services`, { recursive: true });
writeFileSync(`${OUT}services/index.html`, directory);

// Every page gets PostHog and Fathom here, so a new page cannot miss them.
const analytics = readFileSync(`${SITE}scripts/analytics.partial.html`, 'utf8');
for (const file of readdirSync(OUT, { recursive: true }).filter((f) => f.endsWith('.html'))) {
  const html = readFileSync(`${OUT}${file}`, 'utf8');
  if (/metrics\.js|usefathom\.com\/script/.test(html)) throw new Error(`${file} has its own analytics tag; the build adds it`);
  if (html.split('</head>').length !== 2) throw new Error(`${file} needs exactly one </head>`);
  writeFileSync(`${OUT}${file}`, html.replace('</head>', () => `${analytics.trimStart()}  </head>`));
}

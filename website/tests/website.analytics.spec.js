const { readdirSync } = require('node:fs');
const { expect, test } = require('@playwright/test');

const FATHOM_STUB = 'window.fathomEvents = []; window.fathom = { trackEvent: (name) => window.fathomEvents.push(name) };';

test('every page loads PostHog and Fathom, and both count download clicks', async ({ page }) => {
  const loaded = new Set();
  await page.route('https://z.usenazar.com/**', (route) => {
    loaded.add('PostHog');
    return route.abort();
  });
  await page.route('https://cdn.usefathom.com/script.js', (route) => {
    loaded.add('Fathom');
    return route.fulfill({ contentType: 'application/javascript', body: FATHOM_STUB });
  });

  const pages = readdirSync('dist', { recursive: true }).filter((file) => file.endsWith('.html'));
  expect(pages).toEqual(expect.arrayContaining(['index.html', '404.html', 'privacy.html', 'services/index.html']));

  for (const file of pages) {
    await test.step(file, async () => {
      loaded.clear();
      await page.goto(`/${file}`);
      await expect.poll(() => [...loaded].sort(), file).toEqual(['Fathom', 'PostHog']);

      const counts = await page.evaluate(() => {
        document.addEventListener('click', (event) => event.preventDefault());
        const links = [...document.querySelectorAll('a[href="/download"]')];
        links.forEach((link) => link.click());
        return {
          links: links.length,
          fathom: window.fathomEvents.filter((name) => name.endsWith('.download.click')).length,
          // PostHog queues calls in this array until its library loads.
          posthog: window.posthog.filter(([method, event]) => method === 'capture' && event === 'download_clicked').length,
        };
      });
      expect(counts, file).toEqual({ links: counts.links, fathom: counts.links, posthog: counts.links });
    });
  }
});

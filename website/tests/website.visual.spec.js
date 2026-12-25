const fs = require('fs');
const path = require('path');
const { expect, test } = require('@playwright/test');
const { argosScreenshot } = require('@argos-ci/playwright');

// The page renders counts and the first grid page from catalog.json, so the
// screenshot tests serve this frozen copy. Catalog edits then move no pixels.
// Refresh it only with a deliberate baseline change:
//   cp Resources/catalog.json website/tests/fixture-catalog.json
const FIXTURE = path.join(__dirname, 'fixture-catalog.json');

// The built index.html ships the first catalog page prerendered from the real
// catalog, marked data-prerendered; the page script drops the mark when it
// renders.
async function openCatalog(page, url) {
  await page.goto(url);
  await expect(page.locator('#catalog-list[data-prerendered]')).toHaveCount(0);
  await expect(page.locator('#catalog-list a').first()).toBeVisible();
}

async function capture(page, testInfo, name) {
  await page.evaluate(() => window.scrollTo(0, 0));
  await argosScreenshot(page, `${testInfo.project.name}-${name}`, {
    fullPage: true,
    ariaSnapshot: true,
  });
}

test.describe('Nazar website', () => {
  test.beforeEach(async ({ page }) => {
    await page.route('**/catalog.json', (route) =>
      route.fulfill({ path: FIXTURE, contentType: 'application/json' }),
    );
  });

  test('homepage and service catalog render', async ({ page }, testInfo) => {
    await openCatalog(page, '/');

    await expect(page.getByRole('heading', { name: 'Know when the services you rely on go down.' })).toBeVisible();
    await expect(page.getByText('No accounts. Open-Source. Requires macOS 14 or later.')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Browse the list of supported services' })).toBeVisible();
    // Guards the copy pass: no unverifiable claims may return to the page.
    await expect(page.getByText('No app telemetry')).toHaveCount(0);
    await expect(page.getByText('proxy server')).toHaveCount(0);
    await expect(page.getByText('Failed to load catalog')).toHaveCount(0);
    await expect(page.locator('#catalog-list a').first()).toBeVisible();
    const initialCatalogCount = testInfo.project.name === 'mobile' ? 12 : 30;
    await expect(page.locator('#catalog-list a')).toHaveCount(initialCatalogCount);
    await expect(page.locator('#catalog-showing')).toContainText(`Showing ${initialCatalogCount} of `);
    await expect(page.locator('#catalog-pager')).toBeVisible();
    await expect(page.locator('#catalog-prev')).toBeDisabled();
    await expect(page.locator('#catalog-next')).toBeEnabled();

    await capture(page, testInfo, 'homepage');
  });

  test('every Download button links /download', async ({ page }) => {
    await page.goto('/');
    const hrefs = await page
      .getByRole('link', { name: /download/i })
      .evaluateAll((links) => links.map((link) => link.getAttribute('href')));
    // scripts/check-download-redirect.py checks where /download goes.
    expect(new Set(hrefs)).toEqual(new Set(['/download']));
  });

  test('FAQ structured data matches the visible copy', async ({ page }) => {
    await page.goto('/');
    const blocks = await page.locator('script[type="application/ld+json"]').allTextContents();
    const faq = blocks.map((b) => JSON.parse(b)).find((d) => d['@type'] === 'FAQPage');
    expect(faq, 'FAQPage JSON-LD is present').toBeTruthy();

    const details = page.locator('#faq details');
    await expect(details).toHaveCount(faq.mainEntity.length);

    const norm = (s) => s.replace(/\s+/g, ' ').trim().replace(/\s*\+$/, '').trim();
    for (const [i, entry] of faq.mainEntity.entries()) {
      const item = details.nth(i);
      expect(norm(await item.locator('summary').textContent())).toBe(norm(entry.name));
      expect(norm(await item.locator('div').textContent())).toBe(norm(entry.acceptedAnswer.text));
    }
  });

  test('GitHub form links point at templates that exist', async ({ page }) => {
    await page.goto('/');
    const hrefs = await page
      .locator('a[href*="issues/new?template="]')
      .evaluateAll((links) => links.map((a) => a.href));
    const templates = new Set(hrefs.map((href) => new URL(href).searchParams.get('template')));
    expect([...templates].sort()).toEqual(['service_problem.yml', 'service_request.yml']);
    for (const name of templates) {
      const file = path.join(__dirname, '../../.github/ISSUE_TEMPLATE', name);
      expect(fs.existsSync(file), `${name} exists`).toBe(true);
    }
  });

  test('catalog search empty state renders', async ({ page }, testInfo) => {
    await openCatalog(page, '/#services');

    await page.locator('#catalog-search').fill('service-that-does-not-exist-argos-check');
    await expect(page.getByText('No services match.')).toBeVisible();
    await expect(page.locator('#catalog-empty-submit')).toBeVisible();

    await capture(page, testInfo, 'catalog-empty-state');
  });

  test('catalog service result opens its status page', async ({ page }, testInfo) => {
    await openCatalog(page, '/#services');

    await page.locator('#catalog-search').fill('GitHub');
    const github = page.locator('#catalog-list a', { hasText: 'GitHub' }).first();
    await expect(github).toBeVisible();
    await expect(github).toHaveAttribute('href', 'https://www.githubstatus.com');

    await capture(page, testInfo, 'catalog-service-result');

    const [popup] = await Promise.all([
      page.waitForEvent('popup'),
      github.click(),
    ]);
    await expect(popup).toHaveURL('https://www.githubstatus.com/');
    await popup.close();
  });
});

test('real catalog loads and renders', async ({ page }, testInfo) => {
  await openCatalog(page, '/#services');
  await expect(page.getByText('Failed to load catalog')).toHaveCount(0);
  const initialCatalogCount = testInfo.project.name === 'mobile' ? 12 : 30;
  await expect(page.locator('#catalog-list a')).toHaveCount(initialCatalogCount);
  await expect(page.locator('#catalog-total')).toHaveText(/^\d[\d,]*\+$/);

  await page.locator('#catalog-search').fill('GitHub');
  await expect(page.locator('#catalog-list a', { hasText: 'GitHub' }).first()).toBeVisible();
});

const chipFor = (page, category) => page.locator(`#catalog-categories [data-category="${category}"]`);

test('a filter picked before catalog.json arrives applies once it does', async ({ page }) => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  await page.route('**/catalog.json', async (route) => {
    await held;
    await route.continue();
  });
  await page.goto('/', { waitUntil: 'domcontentloaded' });

  const chip = page.locator('#catalog-categories .category-chip').nth(3);
  const category = await chip.getAttribute('data-category');
  await chip.press('Enter');
  await expect(page.locator('#catalog-list[data-prerendered] a').first()).toBeVisible();
  await expect(page.locator('#catalog-empty')).toBeHidden();
  await expect(page.locator('#catalog-pager')).toBeHidden();

  release();
  await expect(page.locator('#catalog-list[data-prerendered]')).toHaveCount(0);
  await expect(page.locator('#catalog-categories [aria-pressed="true"]')).toHaveAttribute('data-category', category);
  await expect(chipFor(page, category)).toBeFocused();
  const shown = await page.locator('#catalog-list a > span:last-child').allTextContents();
  expect(new Set(shown)).toEqual(new Set([category]));
});

test('a focused service keeps focus when catalog.json arrives', async ({ page }) => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  await page.route('**/catalog.json', async (route) => {
    await held;
    await route.continue();
  });
  await page.goto('/', { waitUntil: 'domcontentloaded' });

  const card = page.locator('#catalog-list a').nth(5);
  const href = await card.getAttribute('href');
  await card.focus();
  release();
  await expect(page.locator('#catalog-list[data-prerendered]')).toHaveCount(0);
  await expect(page.locator('#catalog-list a').nth(5)).toBeFocused();
  await expect(page.locator('#catalog-list a').nth(5)).toHaveAttribute('href', href);
});

test('focus moves to search when an early filter removes the focused service', async ({ page }) => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  await page.route('**/catalog.json', async (route) => {
    await held;
    await route.continue();
  });
  await page.goto('/', { waitUntil: 'domcontentloaded' });

  const card = page.locator('#catalog-list a').first();
  const category = await card.locator('> span:last-child').textContent();
  await page.locator(`#catalog-categories .category-chip:not([data-category="all"]):not([data-category="${category}"])`).first().click();
  await card.focus();
  release();
  await expect(page.locator('#catalog-list[data-prerendered]')).toHaveCount(0);
  await expect(page.locator('#catalog-search')).toBeFocused();
});

test('focus moves to the retry button when a failed load hides the focused control', async ({ page }) => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  await page.route('**/catalog.json', async (route) => {
    await held;
    await route.abort();
  });
  await page.goto('/', { waitUntil: 'domcontentloaded' });

  await page.locator('#catalog-search').focus();
  release();
  await expect(page.locator('#catalog-search')).toBeHidden();
  await expect(page.locator('#catalog-retry')).toBeFocused();
});

test('a failed catalog load keeps the prerendered services and can be retried', async ({ page }) => {
  let respond = (route) => route.abort();
  await page.route('**/catalog.json', (route) => respond(route));
  await page.goto('/');

  const notice = page.locator('#catalog-error');
  const retry = page.locator('#catalog-retry');
  const expectFailed = async () => {
    await expect(notice).toBeVisible();
    await expect(page.locator('#catalog-list a').first()).toBeVisible();
    await expect(page.locator('#catalog-footer a[href="/services/"]')).toBeVisible();
    await expect(page.locator('#catalog-search')).toBeHidden();
    await expect(page.locator('#catalog-pager')).toBeHidden();
  };
  await expectFailed();

  // Crossing the mobile breakpoint re-renders, which must not empty the list.
  const { width, height } = page.viewportSize();
  await page.setViewportSize({ width: width < 640 ? 1000 : 400, height });
  await expectFailed();
  await page.setViewportSize({ width, height });

  let release;
  const held = new Promise((resolve) => { release = resolve; });
  respond = async (route) => { await held; await route.abort(); };
  await retry.press('Enter');
  await expect(retry).toHaveText('Trying again…');
  await expect(retry).toHaveAttribute('aria-disabled', 'true');
  await expectFailed();
  release();
  await expect(retry).toHaveText('Try again');
  await expect(retry).toBeFocused();
  await expectFailed();

  respond = (route) => route.continue();
  await retry.press('Enter');
  await expect(page.locator('#catalog-list[data-prerendered]')).toHaveCount(0);
  await expect(notice).toBeHidden();
  await expect(page.locator('#catalog-search')).toBeFocused();
  await expect(page.locator('#catalog-pager')).toBeVisible();
});

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false });

  test('the first catalog page is in the HTML', async ({ page }) => {
    await page.goto('/');
    await expect(page.locator('#catalog-list a')).toHaveCount(30);
    await expect(page.locator('#catalog-showing')).toHaveText(/^\d[\d,]*\+ services$/);
    await expect(page.locator('#catalog-categories .category-chip')).not.toHaveCount(1);
    await expect(page.locator('#catalog-loading')).toBeHidden();
  });
});

test('the page script renders the same markup as the prerender', async ({ browser, page, baseURL }, testInfo) => {
  test.skip(testInfo.project.name === 'mobile', 'markup does not depend on the viewport');
  const items = '#catalog-list li:nth-child(-n+12)';
  const chips = '#catalog-categories .category-chip:not([data-category="all"])';
  const read = (p) => Promise.all([
    p.locator(items).evaluateAll((els) => els.map((el) => el.outerHTML)),
    p.locator(chips).evaluateAll((els) => els.map((el) => el.outerHTML)),
  ]);

  const staticContext = await browser.newContext({ javaScriptEnabled: false, baseURL });
  const staticPage = await staticContext.newPage();
  await staticPage.goto('/');
  const prerendered = await read(staticPage);
  await staticContext.close();

  await openCatalog(page, '/');
  expect(prerendered[0]).toHaveLength(12);
  expect(await read(page)).toEqual(prerendered);
});

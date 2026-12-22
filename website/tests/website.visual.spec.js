const fs = require('fs');
const path = require('path');
const { expect, test } = require('@playwright/test');
const { argosScreenshot } = require('@argos-ci/playwright');

// The page renders counts and the first grid page from catalog.json, so the
// screenshot tests serve this frozen copy. Catalog edits then move no pixels.
// Refresh it only with a deliberate baseline change:
//   cp website/catalog.json website/tests/fixture-catalog.json
const FIXTURE = path.join(__dirname, 'fixture-catalog.json');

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
    await page.goto('/');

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
    await page.goto('/#services');
    await expect(page.locator('#catalog-list a').first()).toBeVisible();

    await page.locator('#catalog-search').fill('service-that-does-not-exist-argos-check');
    await expect(page.getByText('No services match.')).toBeVisible();
    await expect(page.locator('#catalog-empty-submit')).toBeVisible();

    await capture(page, testInfo, 'catalog-empty-state');
  });

  test('catalog service result opens its status page', async ({ page }, testInfo) => {
    await page.goto('/#services');
    await expect(page.locator('#catalog-list a').first()).toBeVisible();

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
  await page.goto('/#services');
  await expect(page.locator('#catalog-list a').first()).toBeVisible();
  await expect(page.getByText('Failed to load catalog')).toHaveCount(0);
  const initialCatalogCount = testInfo.project.name === 'mobile' ? 12 : 30;
  await expect(page.locator('#catalog-list a')).toHaveCount(initialCatalogCount);
  await expect(page.locator('#catalog-total')).toHaveText(/^\d[\d,]*\+$/);

  await page.locator('#catalog-search').fill('GitHub');
  await expect(page.locator('#catalog-list a', { hasText: 'GitHub' }).first()).toBeVisible();
});

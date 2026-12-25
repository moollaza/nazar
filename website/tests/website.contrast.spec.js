const { expect, test } = require('@playwright/test');
const { default: AxeBuilder } = require('@axe-core/playwright');

// axe can't measure text over a gradient, so the hero glow becomes a flat fill
// of its strongest colour. Transitions are off so colours are final when read.
const MEASURABLE = `
  [class*="radial-gradient"] { background: rgb(99 102 241 / 0.12) !important; }
  * { transition: none !important; }
`;

async function open(page, path) {
  await page.goto(path);
  await page.addStyleTag({ content: MEASURABLE });
}

async function expectReadable(page) {
  const { violations, incomplete } = await new AxeBuilder({ page })
    .withRules(['color-contrast', 'link-in-text-block', 'target-size'])
    .analyze();
  const failures = [...violations, ...incomplete].flatMap(({ id, nodes }) =>
    nodes.map((node) => `${id} ${node.target}: ${node.any[0]?.message ?? node.failureSummary}`));
  expect(failures).toEqual([]);
}

for (const colorScheme of ['light', 'dark']) {
  test.describe(`text contrast in ${colorScheme} mode`, () => {
    test.use({ colorScheme });

    for (const path of ['/', '/services/', '/404.html', '/privacy.html']) {
      test(path, async ({ page }) => {
        await open(page, path);
        await expectReadable(page);
      });
    }

    test('hovered, selected, and focused controls', async ({ page }) => {
      for (const path of ['/404.html', '/']) {
        await open(page, path);
        await page.locator('a[href="/download"]').first().hover();
        await expectReadable(page);
      }

      const chip = page.locator('#catalog-categories .category-chip').nth(2);
      await chip.click();
      await expect(chip).toHaveAttribute('aria-pressed', 'true');
      await expectReadable(page);

      const skipLink = page.getByRole('link', { name: 'Skip to content' });
      await skipLink.focus();
      await expect(skipLink).toBeInViewport();
      await expectReadable(page);

      // Text that starts out hidden: FAQ answers and the empty search result.
      await page.locator('#faq details').evaluateAll((items) => items.forEach((item) => { item.open = true; }));
      await page.locator('#catalog-search').fill('service-that-does-not-exist');
      await expect(page.locator('#catalog-empty-submit')).toBeVisible();
      await expectReadable(page);
    });
  });
}

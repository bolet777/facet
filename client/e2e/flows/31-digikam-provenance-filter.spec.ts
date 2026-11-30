import { test, expect, cardNames, folderUrl } from '../fixtures';

const FOLDER = ['DK_100.jpg', 'DK_101.jpg', 'DK_102.jpg', 'DK_103.jpg', 'DK_104.jpg'];
const DIGIKAM_ARCHITECTURE = ['DK_100.jpg', 'DK_102.jpg'];
const AI_ARCHITECTURE = ['DK_101.jpg', 'DK_102.jpg'];
const CATALOG = ['DK_100.jpg', 'DK_102.jpg', 'DK_103.jpg', 'DK_104.jpg'];
const PLACES_WITH_CHILDREN = ['DK_103.jpg', 'DK_104.jpg'];

// Tag options count the whole library. The status under the title counts the filtered folder.
async function architectureTagCount(page: import('@playwright/test').Page): Promise<number> {
  await page.getByRole('combobox', { name: 'Tag', exact: true }).click();
  const option = page.getByRole('option', { name: /^architecture \(\d+\)$/ });
  await expect(option).toBeVisible();
  const count = Number(/\((\d+)\)/.exec(await option.innerText())?.[1]);
  await page.locator('.cdk-overlay-backdrop').click({ position: { x: 8, y: 8 } });
  await expect(option).toBeHidden();
  return count;
}

async function activeCriteriaCount(page: import('@playwright/test').Page): Promise<number> {
  const name = await page.getByRole('button', { name: /^Filters, \d+ active$/ }).innerText();
  return Number(/(\d+)/.exec(name)?.[1]);
}

async function choose(page: import('@playwright/test').Page, combobox: string, option: string): Promise<void> {
  const box = page.getByRole('combobox', { name: combobox, exact: true });
  // The overlay moves while the gallery reloads, so a positional click never becomes stable on a
  // slow runner. Dispatch the option's own click once it is visible, and repeat if the panel closed.
  await expect(async () => {
    await box.click();
    const item = page.getByRole('option', { name: option, exact: true });
    await expect(item).toBeVisible();
    await item.evaluate((el: HTMLElement) => el.click());
  }).toPass();
  await expect(page.getByRole('listbox')).toBeHidden();
}

test('digiKam provenance filters the gallery without borrowing the AI tag or the library counters', async ({ page }) => {
  test.setTimeout(120_000);
  await test.step('1. The folder starts with its five photos; the tag count is the whole library', async () => {
    await page.goto(folderUrl('digikam'));
    await expect(page.getByRole('status').filter({ hasText: '5 photos' })).toBeVisible();
    expect(await cardNames(page)).toEqual(FOLDER);
    await page.getByRole('button', { name: /^Filters/ }).click();
    await page.getByRole('button', { name: 'What the counts mean', exact: true }).click();
    const help = page.locator('[data-context-help]');
    await expect(help).toContainText('do not narrow with the current search, folder, album or other filters');
    await expect(help).toContainText('badges count active criteria, not photos');
    await expect(help).toContainText('Matching photos and displayed items are shown above the gallery');
    await page.getByRole('dialog').getByRole('button', { name: 'Close', exact: true }).click();
    expect(await architectureTagCount(page)).toBe(3);
    expect(await activeCriteriaCount(page)).toBe(1);
  });

  await test.step('2. DigiKam → Catalog A → Architecture keeps digiKam and digiKam+AI, and drops AI-only', async () => {
    await choose(page, 'Tag source', 'DigiKam catalog only');
    await choose(page, 'DigiKam catalog', 'Catalog A');
    await choose(page, 'DigiKam tag', 'Architecture');
    await expect.poll(() => cardNames(page)).toEqual(DIGIKAM_ARCHITECTURE);
    await expect(page.getByRole('status').filter({ hasText: '2 photos' })).toBeVisible();
    expect(await architectureTagCount(page)).toBe(3);
    expect(await activeCriteriaCount(page)).not.toBe(2);
    const criteria = page.getByRole('group', { name: 'Active criteria' });
    await expect(criteria).toContainText('DigiKam catalog only');
    await expect(criteria).toContainText('Catalog A');
    await expect(criteria).toContainText('Architecture');
  });

  await test.step('3. AI tags only, with the architecture tag, is the other pair', async () => {
    await choose(page, 'Tag source', 'AI tags only');
    await choose(page, 'Tag', 'architecture (3)');
    await expect.poll(() => cardNames(page)).toEqual(AI_ARCHITECTURE);
    await expect(page.getByRole('status').filter({ hasText: '2 photos' })).toBeVisible();
    expect(await architectureTagCount(page)).toBe(3);
  });

  await test.step('4. Places|Architecture is the homonym, not the root Architecture photos', async () => {
    await page.getByRole('button', { name: 'Remove Tag', exact: true }).click();
    await choose(page, 'Tag source', 'DigiKam catalog only');
    await choose(page, 'DigiKam catalog', 'Catalog A');
    await choose(page, 'DigiKam tag', 'Places|Architecture');
    await expect.poll(() => cardNames(page)).toEqual(['DK_103.jpg']);
    await expect(page.getByRole('checkbox', { name: 'Include sub-tags', exact: true })).toBeChecked();
  });

  await test.step('5. Places includes its child while sub-tags are on, and only itself when they are off', async () => {
    await choose(page, 'DigiKam tag', 'Places');
    await expect.poll(() => cardNames(page)).toEqual(PLACES_WITH_CHILDREN);
    await page.getByRole('checkbox', { name: 'Include sub-tags', exact: true }).click();
    await expect.poll(() => cardNames(page)).toEqual(['DK_104.jpg']);
    await expect(page.getByRole('button', { name: 'Remove Include sub-tags', exact: true })).toBeVisible();
    await page.getByRole('button', { name: 'Remove Include sub-tags', exact: true }).click();
    await expect.poll(() => cardNames(page)).toEqual(PLACES_WITH_CHILDREN);
    await expect(page.getByRole('checkbox', { name: 'Include sub-tags', exact: true })).toBeChecked();
  });

  await test.step('6. Removing the chips returns the folder, and the library counter is unchanged', async () => {
    await page.getByRole('button', { name: 'Remove DigiKam tag', exact: true }).click();
    await expect.poll(() => cardNames(page)).toEqual(CATALOG);
    await page.getByRole('button', { name: 'Remove DigiKam catalog', exact: true }).click();
    await expect.poll(() => cardNames(page)).toEqual(CATALOG);
    await page.getByRole('button', { name: 'Remove Tag source', exact: true }).click();
    await expect.poll(() => cardNames(page)).toEqual(FOLDER);
    await expect(page.getByRole('status').filter({ hasText: '5 photos' })).toBeVisible();
    expect(await architectureTagCount(page)).toBe(3);
    expect(await activeCriteriaCount(page)).toBe(1);
    await expect(page.getByRole('group', { name: 'Active criteria' })).not.toContainText('Catalog A');
  });
});

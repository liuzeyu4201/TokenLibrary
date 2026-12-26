import { test, expect } from '@playwright/test';

const original = 'Keyboard route\n\nBody stays here.\n';
async function openSource(page) {
  await page.goto('/');
  await page.waitForFunction(() => window.tlEditorReady);
  await page.evaluate(text => {
    window.tlSetMarkdown(text);
    window.changes = [];
    window.addEventListener('tl-change', event => window.changes.push(event.detail));
  }, original);
  await page.getByRole('radio', {name:'源码'}).check();
  const source = page.getByRole('textbox', { name: 'Markdown 源码' });
  await source.focus();
  await page.keyboard.press('ControlOrMeta+End');
  return source;
}

test('source keyboard Tab indents but Shift-Tab leaves without editing', async ({ page }) => {
  const source = await openSource(page);
  await page.keyboard.press('Tab');
  await expect(source).toBeFocused();
  await expect(source).toHaveValue(original + '    ');
  await page.keyboard.press('Shift+Tab');
  await expect(source).not.toBeFocused();
  await expect(page.locator('#insert-menu summary')).toBeFocused();
  await expect(source).toHaveValue(original + '    ');
  expect(await page.evaluate(() => window.changes)).toEqual([original + '    ']);
});

test('source keyboard Escape then Tab exits forward once and preserves the draft', async ({ page }) => {
  const source = await openSource(page);
  await page.keyboard.press('Escape');
  await page.keyboard.press('Tab');
  await expect(source).not.toBeFocused();
  await expect(source).toHaveValue(original);
  expect(await page.evaluate(() => window.changes)).toEqual([]);
  await source.focus();
  await expect(source).toBeFocused();
  await page.keyboard.press('Tab');
  await expect(source).toBeFocused();
  await expect(source).toHaveValue(original + '    ');
});

test('source keyboard escape is cleared by typing, blur, mode changes, remote updates and reopening', async ({ page }) => {
  for (const reset of ['typing', 'blur', 'mode', 'remote', 'reopen']) {
    let source = await openSource(page);
    await page.keyboard.press('Escape');
    let expected = original;
    if (reset === 'typing') {
      await page.keyboard.type('x'); expected += 'x';
    } else if (reset === 'blur') {
      await page.getByRole('radio',{name:'源码'}).focus();
      await source.focus();
    } else if (reset === 'mode') {
      await page.getByRole('radio', {name:'阅读'}).check();
      await page.getByRole('radio', {name:'源码'}).check();
      await source.focus();
    } else if (reset === 'remote') {
      expected = original.replace('Keyboard route', 'Remote keyboard route');
      expect(await page.evaluate(text => window.tlAcceptUpdate(text), expected)).toBe(true);
    } else {
      source = await openSource(page);
    }
    // No extra key after Escape/reset that could mask a stale one-shot flag.
    await page.keyboard.press('Tab');
    await expect(source, reset).toBeFocused();
    await expect(source, reset).toHaveValue(expected + '    ');
  }
});

test('source keyboard Escape during composition remains available to the input method', async ({ page }) => {
  const source = await openSource(page);
  await source.evaluate(element => {
    window.escapePrevented = null;
    window.addEventListener('keydown', event => {
      if (event.key === 'Escape') window.escapePrevented = event.defaultPrevented;
    });
    element.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
  });
  // Composition state is a protocol fixture; Escape itself is a real browser
  // keypress. This is not a claim about a physical macOS/iOS IME session.
  await page.keyboard.press('Escape');
  expect(await page.evaluate(() => window.escapePrevented)).toBe(false);
  await expect(source).toHaveValue(original);
  await source.evaluate(element => element.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '' })));
  await page.keyboard.press('Tab');
  await expect(source).toBeFocused();
  await expect(source).toHaveValue(original + '    ');
});

test('source has no footer instructions and the toolbar status persists in reading mode', async ({ page }) => {
  const source = await openSource(page);
  await expect(source).toHaveAccessibleDescription('');
  await expect(page.locator('footer, #source-keyboard-help')).toHaveCount(0);
  const status = page.locator('.editor-toolbar #status');
  await expect(status).toHaveText('预览未保存');
  await expect(status).toBeVisible();
  await page.getByRole('radio', {name:'阅读'}).check();
  await expect(status).toBeVisible();
  expect(await page.evaluate(() => window.tlGetMarkdown())).toBe(original);
  expect(await page.evaluate(() => window.changes)).toEqual([]);
});

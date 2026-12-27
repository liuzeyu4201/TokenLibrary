import { test, expect } from '@playwright/test';

async function load(page, markdown) {
  await page.setViewportSize({width:1200, height:800});
  await page.goto('/');
  await page.waitForFunction(() => window.tlEditorReady);
  await page.evaluate(value => {
    window.tlSetMarkdown(value);
    window.changes = [];
    window.addEventListener('tl-change', e => changes.push(e.detail));
  }, markdown);
  await expect(page.locator('.milkdown-block-handle')).toBeAttached();
}

async function handleAt(page, block) {
  const box = await block.boundingBox();
  await page.mouse.move(box.x + 90, box.y + box.height / 2);
  const handle = page.locator('.milkdown-block-handle');
  await expect(handle).toHaveAttribute('data-show', 'true');
  await expect.poll(async () => {
    const grip = await handle.boundingBox();
    return grip.y + grip.height / 2 >= box.y && grip.y + grip.height / 2 <= box.y + box.height;
  }).toBe(true);
  return handle.locator('.operation-item');
}

async function pickUp(page, block) {
  const buttons = await handleAt(page, block);
  const grip = await buttons.last().boundingBox();
  await page.mouse.move(grip.x + grip.width / 2, grip.y + grip.height / 2);
  await page.mouse.down();
}

async function moveTo(page, block, after) {
  const box = await block.boundingBox();
  await page.mouse.move(box.x + 90, box.y + box.height * (after ? 0.8 : 0.2));
  await expect(page.locator('.tl-block-drop')).toBeVisible();
}

test('fast hover places the handle at the latest paragraph by the next paint', async ({page}) => {
  await load(page, '第一段\n\n第二段\n\n第三段');
  const offset = await page.evaluate(async () => {
    const rows = document.querySelectorAll('.ProseMirror > p');
    for (const p of rows) {
      const rect = p.getBoundingClientRect();
      p.dispatchEvent(new PointerEvent('pointermove', {
        bubbles:true, pointerType:'mouse', clientX:rect.left + 90, clientY:rect.top + rect.height / 2,
      }));
    }
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    const grip = document.querySelector('.milkdown-block-handle').getBoundingClientRect();
    const last = rows[2].getBoundingClientRect();
    return Math.abs(grip.top + grip.height / 2 - last.top - last.height / 2);
  });
  expect(offset).toBeLessThan(2);
});

test('six-dot drag previews without editing, moves rich text once, and undoes in one step', async ({page}) => {
  const note = '开头\n\n**重点**和[原文](https://example.com)\n\n中间\n\n结尾';
  await load(page, note);
  const blocks = page.locator('.ProseMirror > p');
  await pickUp(page, blocks.nth(1));
  await moveTo(page, blocks.last(), true);
  await expect(page.locator('.tl-block-preview')).toHaveText('重点和原文');
  await expect(blocks).toHaveText(['开头', '重点和原文', '中间', '结尾']);
  expect(await page.evaluate(() => window.tlGetMarkdown())).toBe(note);
  expect(await page.evaluate(() => changes)).toHaveLength(0);
  await page.mouse.up();
  await expect(page.locator('.tl-block-preview')).toHaveCount(0);
  await expect(blocks).toHaveText(['开头', '中间', '结尾', '重点和原文']);
  await expect(blocks.last().locator('strong')).toHaveText('重点');
  await expect(blocks.last().locator('a')).toHaveAttribute('href', 'https://example.com');
  await expect.poll(() => page.evaluate(() => changes.length)).toBe(1);
  await page.keyboard.press('ControlOrMeta+z');
  await expect(blocks).toHaveText(['开头', '重点和原文', '中间', '结尾']);
});

test('heading moves upward and the adjacent plus button still opens the insert menu', async ({page}) => {
  await load(page, '上段\n\n## 实用技巧\n\n下段');
  await pickUp(page, page.locator('.ProseMirror > h2'));
  await moveTo(page, page.locator('.ProseMirror > p').first(), false);
  await page.mouse.up();
  await expect(page.locator('.ProseMirror > h2 + p')).toHaveText('上段');
  const buttons = await handleAt(page, page.locator('.ProseMirror > p').first());
  await buttons.first().click();
  await expect(page.locator('.milkdown-slash-menu')).toBeVisible();
});

test('drag cancellation, a no-op drop and an incoming edit all leave the note intact', async ({page}) => {
  const note = '甲\n\n乙\n\n丙';
  await load(page, note);
  const blocks = page.locator('.ProseMirror > p');
  await pickUp(page, blocks.first());
  await moveTo(page, blocks.last(), true);
  await page.keyboard.press('Escape');
  await page.mouse.up();
  await expect(page.locator('.tl-block-preview, .tl-block-drop')).toHaveCount(0);
  await pickUp(page, blocks.first());
  await moveTo(page, blocks.last(), true);
  const origin = await blocks.first().boundingBox();
  await page.mouse.move(origin.x + 80, origin.y + 6);
  await page.mouse.up();
  expect(await page.evaluate(() => window.tlGetMarkdown())).toBe(note);
  await pickUp(page, blocks.first());
  await moveTo(page, blocks.last(), true);
  expect(await page.evaluate(value => window.tlAcceptUpdate(value), '新段落\n\n' + note)).toBe(true);
  await page.mouse.up();
  await expect(page.locator('.tl-block-preview, .tl-block-drop')).toHaveCount(0);
  expect(await page.evaluate(() => window.tlGetMarkdown())).toBe('新段落\n\n' + note);
  expect(await page.evaluate(() => changes)).toHaveLength(0);
});

test('long notes track the latest row without scanning every block and scroll at the edge', async ({page}) => {
  await load(page, Array.from({length:1000}, (_,i) => '第' + i + '段').join('\n\n'));
  const blocks = page.locator('.ProseMirror > p');
  await handleAt(page, blocks.first());
  const row = await blocks.nth(8).boundingBox();
  await page.evaluate(() => {
    window.measurements = 0;
    const rect = Element.prototype.getBoundingClientRect;
    Element.prototype.getBoundingClientRect = function() {
      if (this.parentElement?.classList.contains('ProseMirror')) measurements++;
      return rect.call(this);
    };
  });
  await pickUp(page, blocks.nth(2));
  await page.mouse.move(row.x + 60, row.y + row.height - 3);
  const line = page.locator('.tl-block-drop');
  await expect(line).toBeVisible();
  const box = await line.boundingBox();
  expect(Math.abs(box.y + box.height / 2 - row.y - row.height)).toBeLessThan(2);
  expect(await page.evaluate(() => measurements)).toBeLessThan(100);
  await page.mouse.move(row.x + 60, 793);
  await expect.poll(() => page.evaluate(() => scrollY)).toBeGreaterThan(70);
  await expect(page.locator('.tl-block-preview')).toBeInViewport({ratio:1});
  await page.keyboard.press('Escape');
  await page.mouse.up();
  await expect(line).toHaveCount(0);
  expect(await page.evaluate(() => changes)).toHaveLength(0);
});

test('drag the focused empty paragraph beside a heading', async ({page}) => {
  await load(page, '感受对方\n\n## 实用技巧\n\n保持热情');
  const blocks = page.locator('.ProseMirror > p');
  await blocks.first().click();
  await page.keyboard.press('End');
  await page.keyboard.press('Enter');
  const blank = blocks.nth(1);
  await expect(blank).toHaveText('');
  await page.evaluate(() => { window.tlGetMarkdown(); window.changes = []; });
  await pickUp(page, blank);
  await moveTo(page, blocks.last(), true);
  await expect(page.locator('.tl-block-preview')).toHaveText('空段落');
  await page.mouse.up();
  await expect(blocks).toHaveText(['感受对方','保持热情','']);
  await page.keyboard.press('ControlOrMeta+z');
  await expect(blocks).toHaveText(['感受对方','','保持热情']);
});

import { test, expect } from '@playwright/test';

async function load(page, note) {
  await page.goto('/');
  await page.waitForFunction(() => window.tlEditorReady);
  await page.evaluate(text => {
    window.changes = [];
    window.addEventListener('tl-change', e => window.changes.push(e.detail));
    window.tlSetMarkdown(text);
  }, note);
}

async function select(page, selector, start = 0, end) {
  const node = page.locator('.ProseMirror ' + selector);
  await node.evaluate((item, [start, end]) => {
    const editor = item.closest('.ProseMirror');
    editor.focus();
    const range = document.createRange();
    if (end == null) range.selectNodeContents(item);
    else {
      range.setStart(item.firstChild, start);
      range.setEnd(item.firstChild, end);
    }
    getSelection().removeAllRanges();
    getSelection().addRange(range);
  }, [start,end]);
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
}

const open = page => page.getByRole('button', {name:'文字颜色', exact:true}).click();
const swatches = page => page.locator('#color-swatches button');
const colored = page => page.locator('.ProseMirror [data-tl-color]');
const body = page => page.evaluate(() => window.tlGetMarkdown());

test('color, recolor, undo and clear affect only selected text', async ({page}) => {
  await load(page, '第一段标注文字。');
  await select(page, 'p', 3, 5);
  await open(page);
  await expect(swatches(page)).toHaveCount(5);
  await swatches(page).first().click();
  await expect(colored(page)).toHaveText('标注');
  await expect(colored(page)).toHaveCSS('color', 'rgb(207, 57, 75)');
  expect(await body(page)).toContain('第一段<span style="color:#CF394B">标注</span>文字。');
  await open(page);
  await expect(swatches(page).first()).toHaveAttribute('aria-pressed','true');
  await swatches(page).nth(2).click();
  await expect(colored(page)).toHaveAttribute('data-tl-color','#13845F');
  await page.keyboard.press('ControlOrMeta+z');
  await expect(colored(page)).toHaveAttribute('data-tl-color','#CF394B');
  await open(page);
  await page.getByRole('button', {name:'默认文字颜色'}).click();
  await expect(colored(page)).toHaveCount(0);
  expect((await body(page)).trim()).toBe('第一段标注文字。');
});

test('color works at a caret and clears for subsequent input without changing earlier text', async ({page}) => {
  await load(page,'笔记');
  await select(page,'p',2,2);
  await open(page);
  await swatches(page).nth(4).click();
  expect(await body(page)).toBe('笔记');
  await page.keyboard.insertText('想法');
  await expect(colored(page)).toHaveText('想法');
  await open(page);
  await page.locator('#clear-color').click();
  await page.keyboard.insertText('下文');
  expect((await body(page)).trim()).toBe('笔记<span style="color:#8750C3">想法</span>下文');
});

test('rich marks, book links and colors survive save, fresh load, preview and source', async ({page}) => {
  const url = 'tokenlibrary://document/book-1?page=7';
  await load(page, '> **重点**，*斜体* 和 [原文](' + url + ')');
  await select(page, 'blockquote p');
  await open(page);
  await swatches(page).nth(3).click();
  const saved = await body(page);
  expect(saved).toContain('#3069D6');
  expect(await page.evaluate(() => changes)).toEqual([saved]);
  await load(page, saved);
  await expect(page.locator('.ProseMirror strong')).toHaveText('重点');
  await expect(page.locator('.ProseMirror em')).toHaveText('斜体');
  await expect(page.locator('.ProseMirror a')).toHaveAttribute('href',url);
  await expect(page.locator('.ProseMirror strong span, .ProseMirror span strong')).toHaveCSS('color','rgb(48, 105, 214)');
  await page.getByRole('radio',{name:'阅读'}).check();
  await expect(page.locator('#preview strong')).toHaveCSS('color','rgb(48, 105, 214)');
  await expect(page.locator('#preview a')).toHaveCSS('color','rgb(48, 105, 214)');
  await page.getByRole('radio',{name:'源码'}).check();
  await expect(page.locator('#color-trigger')).toBeHidden();
  await expect(page.locator('#source')).toHaveValue(saved);
  await page.getByRole('radio',{name:'排版'}).check();
  expect(await page.evaluate(() => changes)).toEqual([]);
});

test('each swatch can be tuned independently and stored without recoloring old text', async ({page}) => {
  const note = '<span style="color:#3069D6">已标注</span>和新文字';
  await load(page,note);
  await select(page,'p');
  await open(page);
  await page.locator('#edit-palette').click();
  const wheel = page.locator('#color-wheel');
  const rect = await wheel.boundingBox();
  const hex = page.locator('#color-hex');
  for (let i=0; i<5; i++) {
    await swatches(page).nth(i).click();
    const before = await hex.inputValue();
    await page.mouse.move(rect.x + rect.width/2, rect.y + rect.height/2);
    await page.mouse.down();
    await page.mouse.move(rect.x + 0.82*rect.width, rect.y + rect.height/2, {steps:3});
    await page.mouse.up();
    await expect(hex).not.toHaveValue(before);
    await hex.fill('#12345' + i);
  }
  await page.locator('#color-value').press('ArrowLeft');
  await hex.fill('bad');
  await expect(page.locator('#color-apply')).toBeDisabled();
  await hex.fill('123454');
  expect(await body(page)).toBe(note);
  await page.locator('#color-apply').click();
  await expect(colored(page)).toHaveText('已标注和新文字');
  await expect(colored(page)).toHaveAttribute('data-tl-color','#123454');
  await load(page,note);
  await expect(colored(page)).toHaveAttribute('data-tl-color','#3069D6');
  await open(page);
  for (let i=0; i<5; i++) await expect(swatches(page).nth(i)).toHaveAccessibleName('颜色 ' + (i+1) + ' #12345' + i);
  await page.locator('#edit-palette').click();
  await page.locator('#reset-palette').click();
  await page.locator('#color-cancel').click();
  await expect(swatches(page).first()).toHaveAccessibleName('颜色 1 #123450');
  await page.keyboard.press('Escape');
  await expect(page.locator('#color-panel')).toBeHidden();
  expect(await page.evaluate(() => changes)).toEqual([]);
});

test('native palette bridge handles narrow screens, discards invalid values and closes on archive', async ({page}) => {
  await page.setViewportSize({width:320,height:568});
  await page.emulateMedia({colorScheme:'dark'});
  await page.addInitScript(() => {
    window.palettes = [];
    window.webkit = {messageHandlers:{tlTextPalette:{postMessage:p => palettes.push(p)}}};
  });
  await load(page, '小屏幕');
  const values = ['#111111','#222222','#333333','#444444','#555555'];
  await page.evaluate(colors => {
    window.tlSetTextPalette(colors);
    window.tlSetTextPalette(['#ABCxyz',...colors.slice(1)]);
  },values);
  await open(page);
  await expect(swatches(page).first()).toHaveAccessibleName('颜色 1 #111111');
  await page.locator('#edit-palette').click();
  await expect(page.locator('#color-panel')).toBeInViewport({ratio:1});
  await expect(page.locator('#color-apply')).toBeInViewport({ratio:1});
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  await page.locator('#color-hex').fill('#DE7654');
  await page.locator('#color-apply').click();
  expect(await page.evaluate(() => palettes)).toEqual([['#DE7654',...values.slice(1)]]);
  await open(page);
  await page.evaluate(() => window.tlSetReadOnly(true));
  await expect(page.locator('#color-panel')).toBeHidden();
  expect(await body(page)).toBe('小屏幕');
});

test('only matched, valid color spans are interpreted and code stays literal', async ({page}) => {
  const literal = '<span style="color:#CF394B">文字</span>';
  const note = '`' + literal + '`\n\n<span style="color:#CF394B;position:fixed">不是色标</span>\n\n<span style="color:#112233">未完';
  await load(page, note);
  await expect(colored(page)).toHaveCount(0);
  await expect(page.locator('.ProseMirror code')).toHaveText(literal);
  expect(await body(page)).toBe(note);
  expect(await page.evaluate(() => window.tlAcceptUpdate('中间' + '<span style="color:#112233">正文</span>后面'))).toBe(true);
  await expect(colored(page)).toHaveText('正文');
  expect(await page.evaluate(() => changes)).toHaveLength(0);
});

test('coloring the end of a bold or italic phrase preserves adjacent Chinese text', async ({page}) => {
  for (const [marker,tag] of [['**','strong'],['*','em']]) {
    await load(page,'前' + marker + '中间' + marker + '后');
    await select(page, tag, 1, 2);
    await open(page);
    await swatches(page).first().click();
    const saved = await body(page);
    await load(page,saved);
    await expect(page.locator('.ProseMirror p')).toHaveText('前中间后');
    await expect(page.locator('.ProseMirror ' + tag)).toHaveText('中间');
    await expect(colored(page)).toHaveText('间');
    await page.getByRole('radio',{name:'阅读'}).check();
    await expect(page.locator('#preview p')).toHaveText('前中间后');
    await expect(page.locator('#preview ' + tag)).toHaveText('中间');
  }
});

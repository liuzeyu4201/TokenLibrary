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
const slots = page => page.locator('#color-swatches button:not(#default-color)');
const checked = page => page.locator('#color-swatches [aria-pressed=true]');
const colored = page => page.locator('.ProseMirror [data-tl-color]');
const body = page => page.evaluate(() => window.tlGetMarkdown());

test('color, recolor, undo and clear affect only selected text', async ({page}) => {
  await load(page, '第一段标注文字。');
  await select(page, 'p', 3, 5);
  await open(page);
  const buttons = page.locator('#color-swatches button');
  await expect(buttons).toHaveCount(6);
  await expect(buttons.first()).toHaveAccessibleName('默认文字颜色');
  await expect(checked(page)).toHaveId('default-color');
  expect(await buttons.first().evaluate(b=>getComputedStyle(b,'::before').backgroundColor)).toBe('rgb(0, 0, 0)');
  expect(await slots(page).first().evaluate(b=>getComputedStyle(b,'::before').content)).toBe('"Aa"');
  await slots(page).first().click();
  await expect(colored(page)).toHaveText('标注');
  await expect(colored(page)).toHaveCSS('color', 'rgb(207, 57, 75)');
  expect(await body(page)).toContain('第一段<span style="color:#CF394B">标注</span>文字。');
  await open(page);
  await expect(slots(page).first()).toHaveAttribute('aria-pressed','true');
  await slots(page).nth(2).click();
  await expect(colored(page)).toHaveAttribute('data-tl-color','#13845F');
  await page.keyboard.press('ControlOrMeta+z');
  await expect(colored(page)).toHaveAttribute('data-tl-color','#CF394B');
  await open(page);
  await page.getByRole('button', {name:'默认文字颜色'}).click();
  await expect(colored(page)).toHaveCount(0);
  expect((await body(page)).trim()).toBe('第一段标注文字。');
  await open(page);
  await expect(checked(page)).toHaveId('default-color');
});

test('color works at a caret and clears for subsequent input without changing earlier text', async ({page}) => {
  await load(page,'笔记');
  await select(page,'p',2,2);
  await open(page);
  await slots(page).nth(4).click();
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
  await slots(page).nth(3).click();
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

test('adjusting the wheel from default applies one undoable color without changing the black slot', async ({page}) => {
  await load(page, '第一段标注文字。');
  await select(page,'p',3,5);
  await open(page);
  await page.locator('#edit-palette').click();
  await expect(checked(page)).toHaveId('default-color');
  await expect(page.locator('#color-hex, #color-apply, #color-cancel, .color-sample')).toHaveCount(0);
  const rect = await page.locator('#color-wheel').boundingBox();
  await page.mouse.move(rect.x+rect.width/2,rect.y+rect.height/2);
  await page.mouse.down();
  await page.mouse.move(rect.x+rect.width/2,rect.y+rect.height*.9,{steps:12});
  await expect(slots(page).first()).toHaveAttribute('aria-pressed','true');
  await expect(page.locator('#rich')).toHaveAttribute('style',/--selection-ink:/);
  expect(await body(page)).toBe('第一段标注文字。');
  await page.mouse.up();
  const color = (await checked(page).getAttribute('aria-label')).slice(-7);
  expect(color).not.toBe('#CF394B');
  await expect(colored(page)).toHaveText('标注');
  await expect(colored(page)).toHaveAttribute('data-tl-color',color);
  await expect(page.locator('#color-wheel')).toBeVisible();
  expect(await page.evaluate(()=>JSON.parse(localStorage.getItem('tl.textPalette')))).toEqual(
    [color,'#B9620B','#13845F','#3069D6','#8750C3']);
  await page.keyboard.press('ControlOrMeta+z');
  await expect(colored(page)).toHaveCount(0);
  await expect(checked(page)).toHaveId('default-color');
  await page.keyboard.press('Escape');
  await open(page);
  await expect(checked(page)).toHaveId('default-color');
});

test('dragging brightness retains the text selection for further edits and undo', async ({page}) => {
  await load(page,'第二段文字');
  await select(page,'p',1,3);
  await open(page);
  await page.locator('#edit-palette').click();
  const rect = await page.locator('#color-value').boundingBox();
  await page.mouse.move(rect.x+rect.width*.8,rect.y+rect.height/2);
  await page.mouse.down();
  await page.mouse.move(rect.x+rect.width*.5,rect.y+rect.height/2,{steps:6});
  await page.mouse.up();
  await expect(colored(page)).toHaveText('二段');
  await expect(page.locator('#color-panel')).toBeVisible();
  await expect(page.locator('.ProseMirror')).toBeFocused();
  expect(await page.evaluate(()=>getSelection().toString())).toBe('二段');
  await page.keyboard.press('ControlOrMeta+z');
  await expect(colored(page)).toHaveCount(0);
});

test('five slots update independently, persist on dismissal and leave earlier text unchanged', async ({page}) => {
  const note = '<span style="color:#3069D6">已标注</span>\n\n新文字';
  await load(page,note);
  await select(page,'p:last-of-type');
  await open(page);
  await page.locator('#edit-palette').click();
  const wheel = page.locator('#color-wheel');
  const rect = await wheel.boundingBox();
  const names = [];
  for (let i=0; i<5; i++) {
    const slot = slots(page).nth(i);
    await slot.click();
    const before = await slot.getAttribute('aria-label');
    await wheel.click({position:{x:rect.width*.5,y:rect.height*(.2+.12*i)}});
    const name = await slot.getAttribute('aria-label');
    names.push(name);
    expect(name).not.toBe(before);
    await expect(colored(page).last()).toHaveAttribute('data-tl-color',name.slice(-7));
    await expect(colored(page).first()).toHaveAttribute('data-tl-color','#3069D6');
  }
  await page.keyboard.press('Escape');
  await expect(page.locator('#color-panel')).toBeHidden();
  const saved = await body(page);
  await load(page,saved);
  await open(page);
  for (let i=0; i<5; i++) await expect(slots(page).nth(i)).toHaveAccessibleName(names[i]);
  await page.locator('#edit-palette').click();
  await page.locator('#reset-palette').click();
  await expect(slots(page).first()).toHaveAccessibleName('颜色 1 #CF394B');
  expect(await body(page)).toBe(saved);
  expect(await page.evaluate(() => changes)).toEqual([]);
  await load(page,saved);
  await open(page);
  await expect(slots(page).last()).toHaveAccessibleName('颜色 5 #8750C3');
});

test('keyboard tuning keeps focus, and black restores plain text inside the expanded picker', async ({page}) => {
  await load(page,'键盘调色');
  await select(page,'p');
  await page.locator('#color-trigger').press('Enter');
  await expect(page.locator('#default-color')).toBeFocused();
  await page.locator('#edit-palette').press('Enter');
  const wheel = page.locator('#color-wheel');
  await wheel.press('Shift+ArrowRight');
  await expect(wheel).toBeFocused();
  await expect(colored(page)).toHaveText('键盘调色');
  const value = page.locator('#color-value');
  await value.press('End');
  await expect(value).toBeFocused();
  await expect(colored(page)).toHaveAttribute('data-tl-color',(await checked(page).getAttribute('aria-label')).slice(-7));
  await page.locator('#default-color').press('Enter');
  expect((await body(page)).trim()).toBe('键盘调色');
  await expect(page.locator('#color-panel')).toBeHidden();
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
  await expect(checked(page)).toHaveId('default-color');
  await expect(slots(page).first()).toHaveAccessibleName('颜色 1 #111111');
  await page.locator('#edit-palette').click();
  await expect(page.locator('#color-panel')).toBeInViewport({ratio:1});
  await expect(page.locator('#color-value')).toBeInViewport({ratio:1});
  expect(await page.locator('#color-swatches button').evaluateAll(buttons =>
    buttons.every(b=>b.offsetHeight>=44 && b.offsetWidth>=44))).toBe(true);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  await page.locator('#color-value').press('End');
  expect(await page.evaluate(() => palettes)).toEqual([['#FFFFFF',...values.slice(1)]]);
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
    await slots(page).first().click();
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

import { isColor } from './text-color.js';

const defaults = ['#CF394B', '#B9620B', '#13845F', '#3069D6', '#8750C3'];
const storageKey = 'tl.textPalette';
const trigger = document.getElementById('color-trigger');
const panel = document.getElementById('color-panel');
const swatches = document.getElementById('color-swatches');
const clear = document.getElementById('clear-color');
const edit = document.getElementById('edit-palette');
const reset = document.getElementById('reset-palette');
const custom = document.getElementById('color-custom');
const wheel = document.getElementById('color-wheel');
const brightness = document.getElementById('color-value');
const hex = document.getElementById('color-hex');
const apply = document.getElementById('color-apply');
let palette = defaults, draft, index = 0, current = null;
let hue, saturation, value;

// HSV. Angle follows the conic gradient clockwise from the right edge.
// The center is neutral, and the slider controls the full white-to-black range.
function toHex(h, s, v) {
  const channel = n => {
    const k = (n + h / 60) % 6;
    return Math.round(255 * v * (1 - s * Math.max(0, Math.min(k, 4 - k, 1))))
      .toString(16).padStart(2, '0');
  };
  return ('#' + channel(5) + channel(3) + channel(1)).toUpperCase();
}

function fromHex(color) {
  const [r,g,b] = color.slice(1).match(/../g).map(c => parseInt(c, 16) / 255);
  const v = Math.max(r,g,b), delta = v - Math.min(r,g,b);
  const sector = !delta ? 0 : v === r ? (g-b)/delta : v === g ? (b-r)/delta + 2 : (r-g)/delta + 4;
  return [(sector * 60 + 360) % 360, v ? delta / v : 0, v];
}

function renderSwatches() {
  const colors = draft ?? palette;
  for (const [i, button] of [...swatches.children].entries()) {
    const label = '颜色 ' + (i + 1) + ' ' + colors[i];
    button.title = label;
    button.setAttribute('aria-label', label);
    button.setAttribute('aria-pressed', String(draft ? index === i : colors[i] === current));
    button.style.setProperty('--swatch', colors[i]);
  }
  clear.setAttribute('aria-pressed', String(current === null));
}

function renderWheel(keepInput = false) {
  const color = toHex(hue, saturation, value);
  draft[index] = color;
  const angle = hue * Math.PI / 180;
  wheel.firstElementChild.style.left = (50 + 50 * Math.cos(angle) * saturation) + '%';
  wheel.firstElementChild.style.top = (50 + 50 * Math.sin(angle) * saturation) + '%';
  wheel.style.setProperty('--brightness', value);
  wheel.setAttribute('aria-valuenow', Math.round(hue) % 360);
  wheel.setAttribute('aria-valuetext', '色相 ' + Math.round(hue) + ' 度，饱和度 ' + Math.round(saturation * 100) + '%');
  brightness.value = value * 100;
  brightness.style.setProperty('--light', toHex(hue, saturation, 1));
  custom.style.setProperty('--sample', color);
  if (!keepInput) hex.value = color;
  hex.removeAttribute('aria-invalid');
  apply.disabled = false;
  renderSwatches();
}

function selectSlot(i) {
  index = i;
  [hue, saturation, value] = fromHex(draft[i]);
  renderWheel();
}

function place() {
  if (panel.hidden) return;
  const anchor = trigger.getBoundingClientRect();
  const top = trigger.closest('header').getBoundingClientRect().bottom + 6;
  panel.style.top = top + 'px';
  panel.style.maxHeight = Math.max(100, window.innerHeight - top - 8) + 'px';
  const left = anchor.left + (anchor.width - panel.offsetWidth) / 2;
  panel.style.left = Math.max(8, Math.min(left, window.innerWidth - panel.offsetWidth - 8)) + 'px';
}

function customize(enabled) {
  draft = enabled ? [...palette] : null;
  edit.hidden = clear.hidden = enabled;
  reset.hidden = custom.hidden = !enabled;
  document.getElementById('color-title').textContent = enabled ? '编辑色板' : '文字颜色';
  if (enabled) selectSlot(index);
  else renderSwatches();
  place();
}

export function closeColors() {
  panel.hidden = true;
  trigger.setAttribute('aria-expanded', 'false');
  draft = null;
}

export function updateColor(color) {
  if (current === color) return;
  current = color;
  document.getElementById('color-indicator').style.stroke = isColor(color) ? color : '';
  if (!panel.hidden && !draft) renderSwatches();
}

export function bindColors(setColor) {
  window.tlSetTextPalette = colors => {
    if (Array.isArray(colors) && colors.length === 5 && colors.every(isColor)) {
      palette = colors.map(c => c.toUpperCase());
      renderSwatches();
    }
  };
  // The native editor uses an ephemeral WKWebView. Its host persists only
  // the five hex values. Standalone web previews use origin-local storage.
  const bridge = window.webkit?.messageHandlers?.tlTextPalette;
  if (!bridge) {
    try { window.tlSetTextPalette(JSON.parse(localStorage.getItem(storageKey))); }
    catch { /* Storage can be unavailable in a private web view. */ }
  }
  function choose(color) {
    closeColors();
    setColor(color);
  }
  for (let i = 0; i < defaults.length; i++) {
    const button = document.createElement('button');
    button.type = 'button';
    button.addEventListener('click', () => {
      if (draft) return selectSlot(i);
      index = i;
      choose(palette[i]);
    });
    swatches.append(button);
  }
  trigger.addEventListener('mousedown', event => event.preventDefault());
  panel.addEventListener('mousedown', event => {
    if (!event.target.closest('input')) event.preventDefault();
  });
  trigger.addEventListener('click', event => {
    if (!panel.hidden) return closeColors();
    if (palette.includes(current)) index = palette.indexOf(current);
    trigger.setAttribute('aria-expanded', 'true');
    panel.hidden = false;
    customize(false);
    if (!event.detail) swatches.children[index].focus();
  });
  clear.addEventListener('click', () => choose(null));
  edit.addEventListener('click', event => {
    customize(true);
    if (!event.detail) swatches.children[index].focus();
  });
  reset.addEventListener('click', () => { draft = [...defaults]; selectSlot(index); });
  document.getElementById('color-cancel').addEventListener('click', () => {
    customize(false);
    edit.focus({preventScroll:true});
  });
  apply.addEventListener('click', () => {
    palette = draft;
    if (bridge) bridge.postMessage(palette);
    else {
      try { localStorage.setItem(storageKey, JSON.stringify(palette)); }
      catch { /* Keep this session's palette in memory. */ }
    }
    choose(palette[index]);
  });

  function point(event) {
    const rect = wheel.getBoundingClientRect();
    const x = (event.clientX - rect.left) * 2 / rect.width - 1;
    const y = (event.clientY - rect.top) * 2 / rect.height - 1;
    hue = (Math.atan2(y, x) * 180 / Math.PI + 360) % 360;
    saturation = Math.min(1, Math.hypot(x, y));
    renderWheel();
  }
  wheel.addEventListener('pointerdown', event => {
    if (event.button || !event.isPrimary) return;
    event.preventDefault();
    wheel.setPointerCapture(event.pointerId);
    point(event);
  });
  wheel.addEventListener('pointermove', event => {
    if (draft && wheel.hasPointerCapture(event.pointerId)) point(event);
  });
  wheel.addEventListener('keydown', event => {
    const step = event.shiftKey ? 10 : 1;
    if (event.key === 'ArrowLeft') hue = (hue - step + 360) % 360;
    else if (event.key === 'ArrowRight') hue = (hue + step) % 360;
    else if (event.key === 'ArrowUp') saturation = Math.min(1, saturation + step / 100);
    else if (event.key === 'ArrowDown') saturation = Math.max(0, saturation - step / 100);
    else return;
    event.preventDefault();
    renderWheel();
  });
  brightness.addEventListener('input', () => { value = brightness.value / 100; renderWheel(); });
  hex.addEventListener('input', () => {
    const color = hex.value.startsWith('#') ? hex.value : '#' + hex.value;
    if (!isColor(color)) {
      hex.setAttribute('aria-invalid','true');
      apply.disabled = true;
      return;
    }
    [hue,saturation,value] = fromHex(color);
    renderWheel(true);
  });
  hex.addEventListener('keydown', event => {
    if (event.key === 'Enter' && !event.isComposing) apply.click();
  });
  function dismiss(event) {
    if (!panel.hidden && !panel.contains(event.target) && !trigger.contains(event.target)) closeColors();
  }
  document.addEventListener('pointerdown', dismiss, true);
  document.addEventListener('focusin', dismiss);
  document.addEventListener('keydown', event => {
    if (!panel.hidden && event.key === 'Escape' && !event.isComposing) {
      event.preventDefault();
      event.stopPropagation();
      closeColors();
      trigger.focus({preventScroll:true});
    }
  }, true);
  window.addEventListener('resize', place);
}

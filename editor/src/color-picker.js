import { isColor } from './text-color.js';

const defaults = ['#CF394B', '#B9620B', '#13845F', '#3069D6', '#8750C3'];
const storageKey = 'tl.textPalette';
const trigger = document.getElementById('color-trigger');
const indicator = document.getElementById('color-indicator');
const panel = document.getElementById('color-panel');
const heading = document.getElementById('color-heading');
const options = document.getElementById('color-options');
const swatches = document.getElementById('color-swatches');
const normal = document.getElementById('default-color');
const edit = document.getElementById('edit-palette');
const reset = document.getElementById('reset-palette');
const custom = document.getElementById('color-custom');
const wheel = document.getElementById('color-wheel');
const brightness = document.getElementById('color-value');
const rich = document.getElementById('rich');
// The first (black) button clears the mark. Only the five following slots are stored.
let palette = defaults, index = -1, current = null, preview = null;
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
  normal.setAttribute('aria-pressed', String(index === -1 && current === null));
  palette.forEach((stored, i) => {
    const button = swatches.children[i + 1];
    const color = i === index && preview ? preview : stored;
    const label = '颜色 ' + (i + 1) + ' ' + color;
    button.title = label;
    button.setAttribute('aria-label', label);
    button.setAttribute('aria-pressed', String(index === i));
    button.style.setProperty('--swatch', color);
    // Light custom inks need dark paper and a dark check mark.
    const [r,g,b] = color.slice(1).match(/../g).map(pair => {
      const c = parseInt(pair, 16) / 255;
      return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4;
    });
    const luminance = .2126*r + .7152*g + .0722*b;
    button.style.setProperty('--contrast', luminance > .22 ? '#0B1327' : '#FFFFFF');
  });
}

function renderWheel() {
  const angle = hue * Math.PI / 180;
  wheel.firstElementChild.style.left = (50 + 50 * Math.cos(angle) * saturation) + '%';
  wheel.firstElementChild.style.top = (50 + 50 * Math.sin(angle) * saturation) + '%';
  wheel.style.setProperty('--brightness', value);
  wheel.setAttribute('aria-valuenow', Math.round(hue) % 360);
  wheel.setAttribute('aria-valuetext', '色相 ' + Math.round(hue) + ' 度，饱和度 ' + Math.round(saturation * 100) + '%');
  brightness.value = value * 100;
  brightness.style.setProperty('--light', toHex(hue, saturation, 1));
  custom.style.setProperty('--sample', toHex(hue, saturation, value));
}

function selectSlot(i) {
  index = i;
  if (!custom.hidden) {
    // From default text the first adjustment edits the first customizable slot.
    [hue, saturation, value] = fromHex(palette[Math.max(0, i)]);
    renderWheel();
  }
  renderSwatches();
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
  options.hidden = enabled;
  heading.hidden = custom.hidden = !enabled;
  document.getElementById('color-title').textContent = enabled ? '编辑色板' : '文字颜色';
  selectSlot(palette[index] === current ? index : palette.indexOf(current));
  place();
}

function clearPreview() {
  preview = null;
  rich.style.removeProperty('--selection-ink');
  indicator.style.stroke = isColor(current) ? current : '';
}

export function closeColors() {
  if (preview) clearPreview();
  panel.hidden = true;
  trigger.setAttribute('aria-expanded', 'false');
}

export function updateColor(color) {
  if (current === color) return;
  current = color;
  indicator.style.stroke = isColor(color) ? color : '';
  if (!panel.hidden && !preview && color !== palette[index]) selectSlot(palette.indexOf(color));
}

export function bindColors(setColor) {
  window.tlSetTextPalette = colors => {
    if (Array.isArray(colors) && colors.length === defaults.length && colors.every(isColor)) {
      palette = colors.map(c => c.toUpperCase());
      selectSlot(palette.indexOf(current));
    }
  };
  // The native editor uses an ephemeral WKWebView. Its host persists only
  // the five hex values. Standalone web previews use origin-local storage.
  const bridge = window.webkit?.messageHandlers?.tlTextPalette;
  function savePalette(colors) {
    palette = colors;
    if (bridge) bridge.postMessage(palette);
    else {
      try { localStorage.setItem(storageKey, JSON.stringify(palette)); }
      catch { /* Keep this session's palette in memory. */ }
    }
  }
  function choose(color) {
    closeColors();
    setColor(color);
  }
  normal.addEventListener('click', () => choose(null));
  document.getElementById('clear-color').addEventListener('click', () => choose(null));
  for (let i = 0; i < defaults.length; i++) {
    const button = document.createElement('button');
    button.type = 'button';
    button.addEventListener('click', () => {
      if (!custom.hidden) return selectSlot(i);
      index = i;
      choose(palette[i]);
    });
    swatches.append(button);
  }
  if (!bridge) {
    try { window.tlSetTextPalette(JSON.parse(localStorage.getItem(storageKey))); }
    catch { /* Storage can be unavailable in a private web view. */ }
  }
  trigger.addEventListener('mousedown', event => event.preventDefault());
  panel.addEventListener('mousedown', event => {
    if (!event.target.closest('input')) event.preventDefault();
  });
  trigger.addEventListener('click', event => {
    if (!panel.hidden) return closeColors();
    trigger.setAttribute('aria-expanded', 'true');
    panel.hidden = false;
    customize(false);
    if (!event.detail) swatches.children[index + 1].focus();
  });
  edit.addEventListener('click', event => {
    customize(true);
    if (!event.detail) swatches.children[index + 1].focus();
  });
  reset.addEventListener('click', () => {
    savePalette(defaults);
    selectSlot(palette.indexOf(current));
  });

  // Preview continuously, then write one mark and one palette per gesture.
  function previewColor() {
    if (panel.hidden || custom.hidden) return;
    index = Math.max(0, index);
    preview = toHex(hue, saturation, value);
    rich.style.setProperty('--selection-ink', preview);
    indicator.style.stroke = preview;
    renderWheel();
    renderSwatches();
  }
  function commitColor() {
    if (!preview) return;
    const color = preview;
    if (color !== palette[index]) savePalette(palette.with(index, color));
    // Restore the editor selection after a pointer drag, but keep keyboard
    // users on their slider so they can continue tuning with arrow keys.
    if (color !== current) setColor(color, {focus:!panel.querySelector(':focus-visible')});
    clearPreview();
  }
  function point(event) {
    const rect = wheel.getBoundingClientRect();
    const x = (event.clientX - rect.left) * 2 / rect.width - 1;
    const y = (event.clientY - rect.top) * 2 / rect.height - 1;
    hue = (Math.atan2(y, x) * 180 / Math.PI + 360) % 360;
    saturation = Math.min(1, Math.hypot(x, y));
    previewColor();
  }
  wheel.addEventListener('pointerdown', event => {
    if (event.button || !event.isPrimary) return;
    event.preventDefault();
    wheel.setPointerCapture(event.pointerId);
    point(event);
  });
  wheel.addEventListener('pointermove', event => {
    if (wheel.hasPointerCapture(event.pointerId)) point(event);
  });
  wheel.addEventListener('lostpointercapture', commitColor);
  wheel.addEventListener('keydown', event => {
    const step = event.shiftKey ? 10 : 1;
    if (event.key === 'ArrowLeft') hue = (hue - step + 360) % 360;
    else if (event.key === 'ArrowRight') hue = (hue + step) % 360;
    else if (event.key === 'ArrowUp') saturation = Math.min(1, saturation + step / 100);
    else if (event.key === 'ArrowDown') saturation = Math.max(0, saturation - step / 100);
    else return;
    event.preventDefault();
    previewColor();
    commitColor();
  });
  brightness.addEventListener('input', () => { value = brightness.value / 100; previewColor(); });
  brightness.addEventListener('change', commitColor);
  function dismiss(event) {
    if (event.type === 'focusin' && preview && rich.contains(event.target)) return;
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

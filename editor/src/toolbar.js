import { $prose, callCommand } from '@milkdown/kit/utils';
import { Plugin } from '@milkdown/kit/prose/state';
import { editorViewCtx } from '@milkdown/kit/core';
import { applyTextColor, selectionColor } from './text-color.js';
import { bindColors, closeColors, updateColor } from './color-picker.js';
import {
  toggleStrongCommand, toggleEmphasisCommand, wrapInHeadingCommand,
  wrapInBulletListCommand, liftListItemCommand,
} from '@milkdown/kit/preset/commonmark';

const modePicker = document.getElementById('mode-picker');
const modes = modePicker.querySelectorAll('input');
const editMode = modePicker.querySelector('[value="edit"]');
const formatTools = document.getElementById('format-tools');
const buttons = formatTools.querySelectorAll('[data-command]');
const insertMenu = document.getElementById('insert-menu');

function activeFormats(state) {
  const { $from, from, to, empty } = state.selection;
  const marked = mark => empty
    ? Boolean(mark.isInSet(state.storedMarks ?? $from.marks()))
    : state.doc.rangeHasMark(from, to, mark);
  let list = false;
  for (let depth = $from.depth; depth > 0; depth--) {
    const type = $from.node(depth).type.name;
    if (type === 'ordered_list') break;
    if (type === 'bullet_list') { list = true; break; }
  }
  return {
    bold: marked(state.schema.marks.strong),
    italic: marked(state.schema.marks.emphasis),
    heading: $from.parent.type.name === 'heading' && $from.parent.attrs.level === 2,
    list,
  };
}

function updateFormats(state) {
  const active = activeFormats(state);
  updateColor(selectionColor(state));
  for (const button of buttons) {
    const pressed = String(active[button.dataset.command]);
    if (button.getAttribute('aria-pressed') !== pressed) button.setAttribute('aria-pressed', pressed);
  }
}

export function observeRichEditor(editor, onEdit) {
  bindColors((color, options) => {
    if (!editMode.checked || editMode.disabled) return;
    editor.action(ctx => applyTextColor(ctx.get(editorViewCtx), color, options));
  });
  editor.use($prose(() => new Plugin({
    view(view) {
      if (editMode.checked) updateFormats(view.state);
      return {
        update(view, previous) {
          if (view.state === previous) return;
          if (view.state.doc !== previous.doc) onEdit();
          if (editMode.checked) updateFormats(view.state);
        },
      };
    },
  })));
}

export function showMode(mode, readOnly, editor) {
  for (const input of modes) {
    input.checked = input.value === mode;
    input.disabled = readOnly;
  }
  formatTools.hidden = mode === 'read';
  document.getElementById('color-trigger').hidden = mode !== 'edit';
  closeColors();
  insertMenu.open = false;
  // In source mode these buttons insert Markdown syntax, not toggle marks.
  if (mode === 'edit' && editor) {
    editor.action(ctx => updateFormats(ctx.get(editorViewCtx).state));
  } else {
    for (const button of buttons) button.removeAttribute('aria-pressed');
  }
}

export function applyFormat(editor, name) {
  const view = editor.action(ctx => ctx.get(editorViewCtx));
  const active = activeFormats(view.state);
  const commands = {
    bold: toggleStrongCommand, italic: toggleEmphasisCommand, heading: wrapInHeadingCommand,
    list: active.list ? liftListItemCommand : wrapInBulletListCommand,
  };
  editor.action(callCommand(commands[name].key, name === 'heading' ? (active.heading ? 0 : 2) : undefined));
  view.focus();
}

export function bindToolbar(switchMode, format) {
  modePicker.addEventListener('change', event => switchMode(event.target.value));
  for (const button of buttons) {
    button.addEventListener('mousedown', event => event.preventDefault());
    button.addEventListener('click', () => format(button.dataset.command));
  }
  document.addEventListener('click', event => {
    if (!insertMenu.contains(event.target) || event.target.closest('button')) insertMenu.open = false;
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && insertMenu.open) {
      insertMenu.open = false;
      insertMenu.querySelector('summary').focus();
    }
  });
}

import { $markSchema, $remark } from '@milkdown/kit/utils';
import { remarkStringifyOptionsCtx } from '@milkdown/kit/core';
import { closeHistory } from '@milkdown/kit/prose/history';

export const isColor = value => typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value);
const opening = /^<span\s+style=(["'])color:\s*(#[0-9a-f]{6});?\1\s*>$/i;

// Pair inline HTML tokens in the same Markdown parent. Do not interpret raw
// HTML, unmatched delimiters, or literal span syntax in code as text colors.
function parseColors(parent) {
  if (!parent.children) return;
  const stack = [], result = [];
  for (const child of parent.children) {
    parseColors(child);
    if (child.type === 'html') {
      if (/^<span(?:\s|>)/i.test(child.value)) {
        stack.push({index:result.length, color:opening.exec(child.value)?.[2]});
      } else if (/^<\/span>$/i.test(child.value) && stack.length) {
        const {index, color} = stack.pop();
        if (color && index + 1 < result.length) {
          const children = result.splice(index + 1);
          result[index] = {type:'textColor', color:color.toUpperCase(), children};
          continue;
        }
      }
    }
    result.push(child);
  }
  parent.children = result;
}

const textColor = $markSchema('textColor', () => ({
  attrs:{ color:{validate:'string'} },
  priority:40,
  parseDOM:[{
    tag:'span[data-tl-color]',
    getAttrs:element => isColor(element.dataset.tlColor) ? {color:element.dataset.tlColor.toUpperCase()} : false,
  }],
  toDOM:({attrs:{color}}) => ['span', {'data-tl-color':color, style:'color:' + color}, 0],
  parseMarkdown:{
    match:node => node.type === 'textColor',
    runner(state, node, type) {
      state.openMark(type, {color:node.color});
      state.next(node.children);
      state.closeMark(type);
    },
  },
  toMarkdown:{
    match:mark => mark.type.name === 'textColor',
    runner(state, mark) {
      state.withMark(mark, 'textColor', undefined, {color:mark.attrs.color});
    },
  },
}));

function writeColor(node, _parent, state, info) {
  const content = state.containerPhrasing(node, {...info, before:'>', after:'<'});
  return '<span style="color:' + node.color + '">' + content + '</span>';
}
writeColor.peek = () => '<';

// CommonMark won't close ** or * between </span> and a letter (including
// Chinese). Use the Markdown writer's character-reference handling at that
// boundary only. Leave uncolored notes and their original delimiters alone.
function colorBoundary(write) {
  return (node, parent, state, info) => {
    const result = write(node, parent, state, info);
    if (node.children.at(-1)?.type === 'textColor' && /^[\p{L}\p{N}\p{M}]/u.test(info.after)) {
      state.attentionEncodeSurroundingInfo = {after:true};
    }
    return result;
  };
}

export function configureTextColor(editor) {
  editor.use(textColor).use($remark('tokenlibrary-text-color', () => () => parseColors))
    .config(ctx => {
      ctx.update(remarkStringifyOptionsCtx, options => ({
        ...options,
        handlers:{
          ...options.handlers, textColor:writeColor,
          strong:colorBoundary(options.handlers.strong),
          emphasis:colorBoundary(options.handlers.emphasis),
        },
      }));
    });
}

// null means ordinary text. A mixed selection has no single active swatch.
export function selectionColor(state) {
  const type = state.schema.marks.textColor;
  const {empty, $from, from, to} = state.selection;
  const color = marks => type.isInSet(marks)?.attrs.color ?? null;
  if (empty) return color(state.storedMarks ?? $from.marks());
  let value;
  state.doc.nodesBetween(from, to, node => {
    if (value === 'mixed') return false;
    if (node.isText) {
      const next = color(node.marks);
      value = value === undefined || value === next ? next : 'mixed';
    }
  });
  return value ?? null;
}

export function applyTextColor(view, color, {focus = true} = {}) {
  if (!view.editable || view.composing || (color !== null && !isColor(color))) return;
  const {state} = view, {empty, $from, from, to} = state.selection;
  const type = state.schema.marks.textColor;
  const mark = color && type.create({color});
  const tr = closeHistory(state.tr);
  if (empty) {
    if (!$from.parent.type.allowsMarkType(type)) return;
    if (mark) tr.addStoredMark(mark);
    else tr.removeStoredMark(type);
  } else {
    // Keep links, emphasis, media and non-text inline nodes intact.
    state.doc.nodesBetween(from, to, (node, pos, parent) => {
      if (!node.isText || !parent.type.allowsMarkType(type)) return;
      const start = Math.max(from, pos), end = Math.min(to, pos + node.nodeSize);
      if (mark) tr.addMark(start, end, mark);
      else tr.removeMark(start, end, type);
    });
  }
  view.dispatch(tr);
  if (focus) view.focus();
}

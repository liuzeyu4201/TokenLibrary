import { editorViewCtx } from '@milkdown/kit/core';
import { NodeSelection } from '@milkdown/kit/prose/state';
import { closeHistory } from '@milkdown/kit/prose/history';

// Use pointer capture for ordinary mouse reordering. Leave the + button,
// modified drags, nested lists, media and touch to Milkdown's native handlers.
export function blockDrag() {
  let active;
  return {
    getPosition({active: block}) {
      active = block;
      return block.el.getBoundingClientRect();
    },
    install(editor) {
      const view = editor.action(ctx => ctx.get(editorViewCtx));
      const root = view.dom.parentElement;
      root.addEventListener('pointerdown', event => {
        if (event.pointerType !== 'mouse' || event.button !== 0 || !event.isPrimary ||
            event.altKey || event.ctrlKey || event.metaKey || event.shiftKey ||
            !view.editable || view.composing || !active ||
            !['paragraph','heading'].includes(active.node.type.name) || active.$pos.depth) return;
        const grip = event.target.closest('.milkdown-block-handle .operation-item:last-child');
        if (!grip) return;
        const {doc} = view.state;
        const from = active.$pos.pos;
        if (active.$pos.doc !== doc || view.nodeDOM(from) !== active.el) return;
        // Ignore the virtual cursor and other ProseMirror decorations.
        const blocks = view.dom.querySelectorAll(':scope > :not(.ProseMirror-widget, .prosemirror-virtual-cursor)');
        if (blocks.length !== doc.childCount || blocks[active.$pos.index()] !== active.el) return;
        startDrag(view, active, blocks, grip, event);
      }, true);
    },
  };
}

// The editor is a vertical sequence. Hit-test only log(n) boxes, even when
// scrolling, rather than sorting and measuring every paragraph on each move.
function insertionSlot(blocks, y) {
  let low = 0, high = blocks.length;
  while (low < high) {
    const mid = (low + high) >> 1;
    const rect = blocks[mid].getBoundingClientRect();
    if (y < (rect.top + rect.bottom) / 2) high = mid;
    else low = mid + 1;
  }
  return low;
}

function startDrag(view, active, blocks, grip, down) {
  const {node, el, $pos} = active;
  const {doc} = view.state;
  const from = $pos.pos, to = from + node.nodeSize, origin = $pos.index();
  const toolbar = document.querySelector('.editor-toolbar');
  const owner = new AbortController();
  const options = {capture:true, signal:owner.signal};
  let x = down.clientX, y = down.clientY, frame, preview, indicator, previousTime;
  down.preventDefault();
  grip.setPointerCapture(down.pointerId);

  function begin() {
    preview = document.createElement('div');
    preview.className = 'tl-block-preview';
    preview.textContent = node.textContent.trim().slice(0, 90) || (node.childCount ? '段落' : '空段落');
    indicator = document.createElement('div');
    indicator.className = 'tl-block-drop';
    for (const element of [preview, indicator]) element.setAttribute('aria-hidden','true');
    document.body.append(indicator, preview);
    view.dom.dataset.dragging = 'true';
  }

  function valid() {
    return !view.isDestroyed && view.editable && !view.composing && view.state.doc === doc &&
      view.dom.isConnected && !view.dom.closest('[hidden]') && el.parentElement === view.dom;
  }

  function target(elapsed) {
    const top = toolbar.getBoundingClientRect().bottom;
    const bottom = window.innerHeight;
    if (x < 0 || x > window.innerWidth || y < top || y > bottom) return null;
    // Scroll before measuring so the painted line and release point agree.
    if (elapsed) {
      const speed = Math.max(0, 1 - (bottom - y) / 48) - Math.max(0, 1 - (y - top) / 48);
      if (speed) {
        const old = window.scrollY;
        window.scrollBy(0, Math.sign(speed) * Math.ceil(Math.abs(speed) * elapsed * 0.8));
        if (window.scrollY !== old) queue();
      }
    }
    const index = insertionSlot(blocks, y);
    if (index === origin || index === origin + 1) return null;
    const before = blocks[index - 1]?.getBoundingClientRect();
    const after = blocks[index]?.getBoundingClientRect();
    const line = before && after ? (before.bottom + after.top) / 2 : before?.bottom ?? after.top;
    return {index, line, box: after ?? before};
  }

  function queue() {
    if (frame == null) frame = requestAnimationFrame(paint);
  }

  function paint(time) {
    frame = null;
    if (!valid()) return cancel();
    const elapsed = previousTime == null ? 16 : Math.min(time - previousTime, 32);
    previousTime = time;
    const slot = target(elapsed);
    const left = Math.min(x + 12, window.innerWidth - preview.offsetWidth - 8);
    const top = y + 10 + preview.offsetHeight > window.innerHeight ? y - 10 - preview.offsetHeight : y + 10;
    preview.style.transform = `translate3d(${left}px, ${top}px, 0)`;
    indicator.hidden = !slot;
    if (!slot) return;
    indicator.style.width = slot.box.width + 'px';
    indicator.style.transform = `translate3d(${slot.box.left}px, ${Math.round(slot.line - 1)}px, 0)`;
  }

  function cancel() {
    owner.abort();
    cancelAnimationFrame(frame);
    if (grip.hasPointerCapture(down.pointerId)) grip.releasePointerCapture(down.pointerId);
    if (!preview) return;
    preview.remove();
    indicator.remove();
    view.dom.dataset.dragging = 'false';
    grip.closest('.milkdown-block-handle')?.setAttribute('data-show', 'false');
  }

  function finish(event) {
    if (event.pointerId !== down.pointerId) return;
    x = event.clientX;
    y = event.clientY;
    if (!valid()) return cancel();
    const slot = preview && target();
    cancel();
    if (!preview) {
      view.dispatch(view.state.tr.setSelection(NodeSelection.create(doc, from)));
      view.focus();
    }
    if (!slot) return;
    // Resolve the final position once, from the release event. Never apply a
    // stale move if synchronization changed the document during the gesture.
    let dest = 0;
    for (let i = 0; i < slot.index; i++) dest += doc.child(i).nodeSize;
    const tr = closeHistory(view.state.tr).delete(from, to);
    const insertAt = tr.mapping.map(dest);
    tr.insert(insertAt, node);
    tr.setSelection(NodeSelection.create(tr.doc, insertAt));
    view.dispatch(tr.setMeta('uiEvent', 'drop'));
    view.focus();
  }

  window.addEventListener('pointermove', event => {
    if (event.pointerId !== down.pointerId) return;
    x = event.clientX;
    y = event.clientY;
    if (!preview) {
      if (Math.hypot(x-down.clientX,y-down.clientY) < 4) return;
      begin();
    }
    queue();
  }, options);
  window.addEventListener('pointerup', finish, options);
  window.addEventListener('pointercancel', cancel, options);
  grip.addEventListener('lostpointercapture', cancel, options);
  window.addEventListener('blur', cancel, {signal:owner.signal});
  window.addEventListener('scroll', () => { if (preview) queue(); }, options);
  window.addEventListener('keydown', event => {
    if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); cancel(); }
  }, options);
}

// The block service only needs the latest pointer position before paint.
// Do not queue a second handle movement after picking up a block.
export function throttle(positionHandle) {
  let frame, latest;
  return (view, event) => {
    if (event.buttons || view.dragging) return;
    latest = event;
    if (frame != null) return;
    frame = requestAnimationFrame(() => {
      frame = null;
      const pointer = latest;
      latest = null;
      if (!view.isDestroyed && !view.composing && !view.dragging && view.dom.dataset.dragging !== 'true')
        positionHandle(view, pointer);
    });
  };
}

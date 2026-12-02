import assert from 'node:assert/strict';

// Assert the visible hit target, not the SVG, and check the tooltip and
// accessible name without relying on text inside an icon-only action.
export async function assertCallButton(page, id, label, minimum) {
  const button = page.locator(`[data-debug-id="${id}"]:visible`).first();
  await button.waitFor();
  const width = page.viewportSize().width;
  const box = await button.boundingBox();
  assert.ok(box && box.width >= minimum && box.height >= minimum &&
    box.x >= 0 && box.x + box.width <= width,
  `${id} must fit at ${width}px with a ${minimum}px hit target: ${JSON.stringify(box)}`);
  assert.equal(await button.getAttribute('aria-label'), label, id);
  assert.equal(await button.getAttribute('title'), label, id);
  assert.equal((await button.textContent()).trim(), '', id);
  assert.equal(await button.locator('svg[aria-hidden="true"]').count(), 1, id);
  return [box.width, box.height];
}

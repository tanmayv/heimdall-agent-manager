import { FONT_FAMILY, restoreElements } from "@excalidraw/excalidraw";

// Bounds within this many pixels of the measured size count as sufficient. This
// keeps viewers with slightly different font rasterization from correcting forever.
export const tolerance = 1;
const familyNames = new Map(Object.entries(FONT_FAMILY).map(([name, id]) => [id, name]));

export const isText = (element) => element?.type === "text" && !element.isDeleted;

// Resolves true once every font used by the given text elements is usable.
// Measuring with a fallback font would record wrong bounds, so callers skip
// the work (and may retry) on false.
export async function fontsReady(elements) {
  if (!document.fonts?.load) return true;
  const fonts = new Map();
  for (const element of elements) {
    const name = familyNames.get(element.fontFamily);
    if (!name) return false;
    const font = `${element.fontSize}px "${name}"`;
    fonts.set(font, (fonts.get(font) ?? "") + (element.originalText ?? element.text ?? ""));
  }
  try {
    const loaded = await Promise.all([...fonts].map(([font, text]) => document.fonts.load(font, text || "A")));
    return loaded.every((faces) => faces.length > 0) &&
      [...fonts].every(([font, text]) => document.fonts.check(font, text || "A"));
  } catch {
    return false;
  }
}

// Returns corrected copies of the text elements whose stored bounds are too small
// for their content, using Excalidraw's own wrapping and measurement. Text never
// shrinks: sufficient dimensions are kept, so corrections cannot oscillate.
// `scene` maps IDs to current elements, for bound-label containers.
export function fitText(texts, scene) {
  const corrections = [];
  const overflowing = [];
  for (const element of texts) {
    if (!isText(element)) continue;
    const container = element.containerId ? scene.get(element.containerId) : null;
    // Fixed-width and bound text wraps from the author's original text.
    const wraps = Boolean(container) || !element.autoResize;
    const source = wraps && typeof element.originalText === "string"
      ? { ...element, text: element.originalText } : element;
    const input = container ? [source, container] : [source];
    const [measured] = restoreElements(input, null, { refreshDimensions: true, repairBindings: true })
      .filter(({ id }) => id === element.id);
    if (!measured) continue;
    const grow = {
      width: !wraps && measured.width > element.width + tolerance,
      height: measured.height > element.height + tolerance,
      text: wraps && measured.text !== element.text && (measured.height > element.height + tolerance ||
        measured.text.split("\n").length !== element.text.split("\n").length),
    };
    if (!grow.width && !grow.height && !grow.text) continue;
    const corrected = { ...element };
    if (grow.width) Object.assign(corrected, { width: measured.width, x: measured.x });
    if (grow.height) Object.assign(corrected, { height: measured.height, y: measured.y });
    if (grow.text) corrected.text = measured.text;
    corrections.push(corrected);
    if (container && grow.height && container.height < measured.height) overflowing.push(element.id);
  }
  return { corrections, overflowing };
}

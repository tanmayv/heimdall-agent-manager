/** Elements a diagram never needs and a page could be tricked with. */
const ACTIVE = 'script, iframe, object, embed, link, meta, base, form, input, button, textarea, select, audio, video, dialog, details, animate, animateMotion, animateTransform, set';
/** Attributes that act, focus, or that the app's own click handlers look for. */
const ACTIVE_ATTR = /^(?:on|formaction$|action$|ping$|target$|download$|srcset$|srcdoc$|tabindex$|autofocus$|contenteditable$|popover|data-(?:artifact|markdown|resource|diagram|debug))/i;
// An escape could spell any of these; Mermaid's own CSS has none.
const EXTERNAL_CSS = /\\|@import|:has\(|url\(\s*['"]?(?!['"]?#)|image-set\(/i;

const LOADS = /url\(|image-set\(|@import/i;
const ADDRESS = /\b(?:https?|ftp|wss?):(?!​)|\/\//i;
/** A node's or edge's data block, as Mermaid's lexer reads it: only double quotes hide a brace. */
const DATA_BLOCK = /@\{(?:"[^"]*"|[^"}])*\}?/g;

/** YAML/JSON string escapes, then CSS ones: what a parser may see instead of the source. */
function unescapes(code: string): string[] {
  const point = (hex: string) => { try { return String.fromCodePoint(parseInt(hex, 16)); } catch { return ''; } };
  const data = (text: string) => text.replace(/\\(?:x([0-9a-f]{2})|u([0-9a-f]{4})|u\{([0-9a-f]{1,6})\}|U([0-9a-f]{8})|\r?\n\s*|([\s\S]))/gi,
    (_m, x, u, braced, long, other) => x || u || braced || long ? point(x || u || braced || long) : other === undefined ? '' : 'nrtabvfe0'.includes(other) ? ' ' : other);
  const css = (text: string) => text.replace(/\\(?:([0-9a-f]{1,6})\s?|\r?\n|([\s\S]))/gi, (_m, hex, other) => hex ? point(hex) : other ?? '');
  return [data(code), css(code), css(data(code))];
}

/**
 * The source as Mermaid may draw it, or null when drawing could call an outside
 * address. This must happen first: Mermaid measures in the page, so an image or
 * a CSS url() loads before the result can be cleaned. Addresses in labels stay
 * readable; an invisible character keeps them from being followed.
 */
export function drawableDiagram(source: string): string | null {
  // URL parsers skip tabs, so one could split an address.
  const code = source.replace(/\t/g, ' ').replace(/\b(https?|ftp|wss?):/gi, '$1:​').replace(/\/(?=\/)/g, '/​');
  if (LOADS.test(code)) return null;
  // Mermaid cuts a directive out of its line, joining what surrounds it.
  if (/[^\s][^\S\n]*%%\{/.test(code)) return null;
  // Image shapes; an escape or alias could spell the key, a block scalar the address.
  for (const block of code.match(DATA_BLOCK) ?? []) {
    if (block.includes('\\') || /\bimg\b/i.test(block)) return null;
  }
  // A participant's icon is an image address.
  if (/(?:^|[\n;])\s*properties\b[^\n]*(?:\\|\bicon\b)/i.test(code)) return null;
  if (code.includes('\\') && unescapes(code).some((text) => LOADS.test(text) || ADDRESS.test(text))) return null;
  return code;
}

/**
 * Mermaid's SVG as an inert fragment: no scripts, controls, links, handlers or
 * external loads. Strict mode already drops callbacks and label HTML; this also
 * covers `click ... href`, image shapes and whatever a later Mermaid lets through.
 */
export function cleanDiagramSvg(svg: string): DocumentFragment {
  const template = document.createElement('template');
  template.innerHTML = svg;
  const root = template.content;
  for (const el of Array.from(root.querySelectorAll(ACTIVE))) el.remove();
  for (const el of Array.from(root.querySelectorAll('style'))) if (EXTERNAL_CSS.test(el.textContent || '')) el.remove();
  for (const el of Array.from(root.querySelectorAll('*'))) {
    const inLink = el.localName.toLowerCase() === 'a';
    for (const { name, value } of Array.from(el.attributes)) {
      const loads = /^(?:xlink:)?href$|^src$/i.test(name);
      const local = value.startsWith('#') || /^data:image\/(?:png|jpeg|gif|webp);/i.test(value);
      if (ACTIVE_ATTR.test(name) || (loads && (inLink || !local)) || (!loads && EXTERNAL_CSS.test(value))) el.removeAttribute(name);
    }
  }
  return root;
}

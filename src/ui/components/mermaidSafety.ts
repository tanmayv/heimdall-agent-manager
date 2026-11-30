/** Elements a diagram never needs and a page could be tricked with. */
const ACTIVE = 'script, iframe, object, embed, link, meta, base, form, input, button, textarea, select, audio, video, dialog, details, animate, animateMotion, animateTransform, set';
/** Attributes that act, focus, or that the app's own click handlers look for. */
const ACTIVE_ATTR = /^(?:on|formaction$|action$|ping$|target$|download$|srcset$|srcdoc$|tabindex$|autofocus$|contenteditable$|popover|data-(?:artifact|markdown|resource|diagram|debug))/i;
const EXTERNAL_CSS = /@import|:has\(|url\(\s*['"]?(?!['"]?#)|image-set\(/i;

/** A node drawn from an image address: `A@{ img: "https://…" }`. */
export const EXTERNAL_IMAGE_SHAPE = /\bimg["']?\s*:\s*(?!["']?data:image\/)\S/i;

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

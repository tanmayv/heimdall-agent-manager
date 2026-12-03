// Only relay-confirmed prose can acquire a dimmed range. Walk the existing
// Markdown instead of splitting its DOM or guessing which source will be read.
const omitted = 'pre, code, button, [hidden], [aria-hidden="true"], [data-code-block], [data-mermaid-code], .markdown-table';
const block = 'br, p, li, ol, ul, blockquote, h1, h2, h3, h4, h5, h6, hr';
type Point = { node: Text; offset: number };
const word = /[\p{L}\p{M}\p{N}]/u;

export function pendingSpokenRanges(bodies: readonly HTMLElement[], chunks: readonly string[], heard: number): Range[] {
  if (!bodies.length || heard >= chunks.length) return [];
  const points: Array<Point | undefined> = [];
  let prose = '';
  function appendSpace(point?: Point) {
    if (prose && !prose.endsWith(' ')) {
      prose += ' ';
      points.push(point);
    }
  }
  function walk(node: Node) {
    if (node.nodeType === 3) {
      const text = node as Text;
      for (let offset = 0; offset < text.length; offset++) {
        const char = text.data[offset];
        const point = { node: text, offset };
        if (/\s/.test(char)) appendSpace(point);
        else {
          prose += char;
          points.push(point);
        }
      }
    } else if (node.nodeType === 1) {
      const el = node as Element;
      if (el.matches(omitted)) {
        if (el.matches('pre, [data-code-block], [data-mermaid-code], .markdown-table')) appendSpace();
        return;
      }
      const boundary = el.matches(block);
      if (boundary) appendSpace();
      for (let child = el.firstChild; child; child = child.nextSibling) walk(child);
      if (boundary) appendSpace();
    }
  }
  for (const body of bodies) {
    walk(body);
    appendSpace();
  }

  function find(needle: string, from: number): number {
    for (let i = prose.indexOf(needle, from); i !== -1; i = prose.indexOf(needle, i + 1)) {
      if (word.test(needle[0]) && word.test(prose[i - 1] ?? '')) continue;
      if (word.test(needle.at(-1)!) && word.test(prose[i + needle.length] ?? '')) continue;
      return i;
    }
    return -1;
  }

  const ranges: Range[] = [];
  let cursor = 0;
  for (const [chunkIndex, chunk] of chunks.entries()) {
    const needle = chunk.trim().replace(/\s+/g, ' ');
    if (!needle) continue;
    if (prose[cursor] === ' ') cursor++;
    const start = find(needle, cursor);
    // Off-cursor duplicates might be separated by prose omitted by the relay.
    // Leave them alone until a later, unambiguous chunk can anchor the match.
    if (start === -1 || (start !== cursor && find(needle, start + 1) !== -1)) continue;
    cursor = start + needle.length;
    if (chunkIndex < heard) continue;
    // A single cross-element Range would also paint omitted nodes, such as
    // inline code between two words. Make ranges within each text node instead.
    let range: Range | undefined;
    for (let i = start; i < cursor; i++) {
      const point = points[i];
      if (!point) continue;
      if (range?.endContainer === point.node) {
        range.setEnd(point.node, point.offset + 1);
      } else {
        range = point.node.ownerDocument.createRange();
        range.setStart(point.node, point.offset);
        range.setEnd(point.node, point.offset + 1);
        ranges.push(range);
      }
    }
  }
  return ranges;
}

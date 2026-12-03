// Project the existing Markdown without splitting its DOM. Relay chunks anchor
// the cursor. Eligible text after the last anchor is provisional until queued.
const omitted = 'pre, code, button, [hidden], [aria-hidden="true"], [data-code-block], [data-mermaid-code], .markdown-table';
const block = 'br, p, li, ol, ul, blockquote, h1, h2, h3, h4, h5, h6, hr';
type Point = { node: Text; offset: number; preview: boolean };
// The live relay slices subsequent long sentences at this code-point count
// (GROUP_CHAR_LIMIT in src/lib/speech/text.odin).
const relayCut = 300;
const word = /[\p{L}\p{M}\p{N}]/u;

export function pendingSpokenRanges(bodies: readonly HTMLElement[], chunks: readonly string[], heard: number, preview = false): Range[] {
  if (!bodies.length || (!preview && heard >= chunks.length)) return [];
  const points: Array<Point | undefined> = [];
  let prose = '';
  function appendSpace(point?: Point) {
    if (prose && !prose.endsWith(' ')) {
      prose += ' ';
      points.push(point);
    }
  }
  let listItems = 0;
  let indent = 0;
  let previewLine: boolean | undefined;
  function breakLine() {
    appendSpace();
    indent = 0;
    previewLine = undefined;
  }
  function finishLinePrefix(first?: string) {
    // The renderer leaves line breaks inside one paragraph as <br>. Wait for
    // relay confirmation on a pipe-led or code-indented line, not its siblings.
    previewLine ??= indent < 4 && first !== '|';
    return previewLine;
  }
  function walk(node: Node, eligible: boolean) {
    if (node.nodeType === 3) {
      const text = node as Text;
      for (let offset = 0; offset < text.length; offset++) {
        const char = text.data[offset];
        const space = /\s/.test(char);
        if (previewLine === undefined && space) {
          if (char === ' ') indent++;
          else if (char === '\t') indent += 4 - indent % 4;
          appendSpace();
          continue;
        }
        const preview = finishLinePrefix(char);
        const point = { node: text, offset, preview: eligible && preview };
        if (space) appendSpace(point);
        else {
          prose += char;
          points.push(point);
        }
      }
    } else if (node.nodeType === 1) {
      const el = node as Element;
      if (el.matches(omitted)) {
        if (el.matches('pre, [data-code-block], [data-mermaid-code], .markdown-table')) breakLine();
        else if (el.matches('code, button')) finishLinePrefix();
        return;
      }
      const boundary = el.matches(block);
      if (el.matches('li')) {
        ++listItems;
        // The relay caps consecutive list items. Confirmed chunks can still
        // match text here if the Markdown and speech list boundaries differ.
        eligible = eligible && listItems <= 3;
      } else if (el.matches('p, h1, h2, h3, h4, h5, h6, blockquote')) {
        listItems = 0;
      }
      if (boundary) breakLine();
      for (let child = el.firstChild; child; child = child.nextSibling) walk(child, eligible);
      if (boundary) breakLine();
    }
  }
  for (const body of bodies) {
    walk(body, true);
    breakLine();
  }

  const ranges: Range[] = [];
  function addRanges(start: number, end: number, provisional = false) {
    // A cross-element Range would also paint omitted nodes, such as inline
    // code between two words. Make ranges within each text node instead.
    let range: Range | undefined;
    for (let i = start; i < end; i++) {
      const point = points[i];
      if (!point || (provisional && !point.preview)) {
        range = undefined;
        continue;
      }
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

  let cursor = 0;
  let anchored = false;
  let insideWord = false;
  for (const [chunkIndex, chunk] of chunks.entries()) {
    const needle = chunk.trim().replace(/\s+/g, ' ');
    if (!needle) continue;
    if (prose[cursor] === ' ') cursor++;
    const canSplit = Array.from(chunk).length === relayCut;
    const leftWord = word.test(needle[0]);
    const rightWord = word.test(needle.at(-1)!);
    function find(from: number): number {
      for (let i = prose.indexOf(needle, from); i !== -1; i = prose.indexOf(needle, i + 1)) {
        if (leftWord && word.test(prose[i - 1] ?? '') && !(i === cursor && insideWord)) continue;
        // Trust the relay's fixed cut only at the next expected position.
        // A short, unrelated substring still cannot match inside a word.
        if (rightWord && word.test(prose[i + needle.length] ?? '') && !(i === cursor && canSplit)) continue;
        return i;
      }
      return -1;
    }

    const start = find(cursor);
    // Off-cursor duplicates might be separated by prose omitted by the relay.
    // Leave them alone until a later, unambiguous chunk can anchor the match.
    anchored = start !== -1 && (start === cursor || find(start + 1) === -1);
    if (!anchored) {
      insideWord = false;
      continue;
    }
    cursor = start + needle.length;
    insideWord = rightWord && word.test(prose[cursor] ?? '');
    if (chunkIndex >= heard) addRanges(start, cursor);
  }
  if (preview && anchored) addRanges(prose[cursor] === ' ' ? cursor + 1 : cursor, prose.length, true);
  return ranges;
}

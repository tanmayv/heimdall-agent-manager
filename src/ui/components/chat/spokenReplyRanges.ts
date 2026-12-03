// Project the existing Markdown without splitting its DOM. Relay chunks anchor
// the cursor. Eligible text after the last anchor is provisional until queued.
const omitted = 'pre, code, button, [hidden], [aria-hidden="true"], [data-code-block], [data-mermaid-code], .markdown-table';
const block = 'br, p, li, ol, ul, blockquote, h1, h2, h3, h4, h5, h6, hr';
type Point = { node: Text; offset: number; preview: boolean; filteredLine: boolean };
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
        const point = { node: text, offset, preview: eligible && preview, filteredLine: !preview };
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

  // Keep exact matching for lines that only look filtered after Markdown
  // rendering. Also match across likely omissions, retaining the original
  // offsets so the filtered line never gets included in a bridged range.
  let bridgedProse = '';
  const bridgedOffsets: number[] = [];
  if (points.some(point => point?.filteredLine)) {
    for (let i = 0; i < prose.length; i++) {
      const char = prose[i];
      if (points[i]?.filteredLine || (char === ' ' && bridgedProse.endsWith(' '))) continue;
      bridgedProse += char;
      bridgedOffsets.push(i);
    }
  }
  function bridgedPosition(offset: number) {
    let low = 0;
    let high = bridgedOffsets.length;
    while (low < high) {
      const mid = low + Math.floor((high - low) / 2);
      if (bridgedOffsets[mid] < offset) low = mid + 1;
      else high = mid;
    }
    return low;
  }

  const ranges: Range[] = [];
  function addRanges(start: number, end: number, mode: 'exact' | 'bridged' | 'preview') {
    // A cross-element Range would also paint omitted nodes, such as inline
    // code between two words. Make ranges within each text node instead.
    let range: Range | undefined;
    for (let i = start; i < end; i++) {
      const point = points[i];
      if (!point || (mode === 'preview' && !point.preview) || (mode === 'bridged' && point.filteredLine)) {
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
    function match(text: string, expected: number, offsets?: readonly number[]) {
      if (text[expected] === ' ') expected++;
      function find(from: number): number {
        for (let i = text.indexOf(needle, from); i !== -1; i = text.indexOf(needle, i + 1)) {
          if (leftWord && word.test(text[i - 1] ?? '') && !(i === expected && insideWord)) continue;
          // Trust the relay's fixed cut only at the next expected position.
          // A short, unrelated substring still cannot match inside a word.
          if (rightWord && word.test(text[i + needle.length] ?? '') && !(i === expected && canSplit)) continue;
          return i;
        }
        return -1;
      }
      const start = find(expected);
      if (start === -1) return undefined;
      const end = start + needle.length;
      return {
        start: offsets ? offsets[start] : start,
        end: offsets ? offsets[end - 1] + 1 : end,
        atCursor: start === expected,
        repeated: start !== expected && find(start + 1) !== -1,
        insideWord: rightWord && word.test(text[end] ?? ''),
      };
    }

    const exact = match(prose, cursor);
    const bridged = !exact?.atCursor && bridgedProse
      ? match(bridgedProse, bridgedPosition(cursor), bridgedOffsets)
      : undefined;
    const useBridge = bridged !== undefined && (!exact || bridged.start < exact.start);
    const selected = useBridge ? bridged : exact;
    // Off-cursor duplicates might be separated by prose omitted by the relay.
    // Leave them alone until a later, unambiguous chunk can anchor the match.
    const ambiguous = exact && bridged && (exact.start !== bridged.start || exact.repeated || bridged.repeated);
    if (!selected || (!selected.atCursor && (selected.repeated || ambiguous))) {
      anchored = false;
      insideWord = false;
      continue;
    }
    anchored = true;
    cursor = selected.end;
    insideWord = selected.insideWord;
    if (chunkIndex >= heard) addRanges(selected.start, cursor, useBridge ? 'bridged' : 'exact');
  }
  if (preview && anchored) addRanges(prose[cursor] === ' ' ? cursor + 1 : cursor, prose.length, 'preview');
  return ranges;
}

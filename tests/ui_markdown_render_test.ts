// MD-1: markdown renderer regressions (apostrophes, code-span isolation, URLs,
// emphasis flanking, lists, headings, escapes). Executes the real renderer.
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { renderMarkdown } from '../src/ui/components/markdownRender.ts';
import { highlightCode } from '../src/ui/utils/codeHighlight.ts';

const md = (src: string) => renderMarkdown(src, false);
const ACCENT_QUOTE = 'text-accent font-medium';

test('conversation snippets carry distinct token colors for both appearances', async () => {
  const code = 'const value = true ? "example" : 42;';
  const html = await highlightCode(code, 'js', { light: 'catppuccin-latte', dark: 'catppuccin-mocha' });
  assert.ok(html, 'supported JavaScript fences should be highlighted');
  for (const appearance of ['light', 'dark']) {
    const colors = [...html.matchAll(new RegExp(`--shiki-${appearance}:(#[0-9a-f]+)`, 'gi'))]
      .map((match) => match[1]);
    assert.ok(new Set(colors).size >= 4, `${appearance} must distinguish syntax tokens from plain text`);
  }

  const shared = await highlightCode(code, 'js', 'default-dark');
  assert.ok(shared);
  assert.match(shared, /class="shiki github-dark"/);
  assert.doesNotMatch(shared, /--shiki-(light|dark):/);
});

test('typographic apostrophes are not treated as a quotation (reported bug)', () => {
  const html = md('I received your approval to begin. I’m checking the approved task and chain state now, then I’ll move it.');
  assert.doesNotMatch(html, new RegExp(ACCENT_QUOTE));
  assert.match(html, /I’m checking the approved task and chain state now, then I’ll move it\./);
});

test('real curly and straight quotations are still highlighted', () => {
  assert.match(md('Use the ‘Deploy’ button.'), /‘<span class="text-accent font-medium">Deploy<\/span>’/);
  assert.match(md("Click 'Save' now."), /‘<span class="text-accent font-medium">Save<\/span>’/);
  // Possessives and contractions around a quote stay plain.
  assert.doesNotMatch(md("the workers’ files and the drivers’ cars"), new RegExp(ACCENT_QUOTE));
  assert.doesNotMatch(md("don't stop, it's fine"), new RegExp(ACCENT_QUOTE));
});

test('inline code is literal: no emphasis, quotes, links or newline expansion inside it', () => {
  const html = md("Call `fn(**kwargs)` and `a_b_c_` and `'x'` and `https://x.com/_a_` here.");
  assert.match(html, /<code[^>]*>fn\(\*\*kwargs\)<\/code>/);
  assert.match(html, /<code[^>]*>a_b_c_<\/code>/);
  assert.match(html, /<code[^>]*>&#39;x&#39;<\/code>/);
  assert.match(html, /<code[^>]*>https:\/\/x\.com\/_a_<\/code>/);
  assert.doesNotMatch(html, /<em>|<strong>|<a /);
});

test('URLs are not mangled by emphasis markers', () => {
  const html = md('See https://example.com/a_b_/c*d*e for details.');
  assert.match(html, /<a href="https:\/\/example\.com\/a_b_\/c\*d\*e"/);
  assert.doesNotMatch(html, /<em>/);
  const link = md('[docs](https://example.com/__init__/x)');
  assert.match(link, /<a href="https:\/\/example\.com\/__init__\/x"[^>]*>docs<\/a>/);
});

test('autolinked URL does not swallow a closing paren or trailing punctuation', () => {
  const html = md('(see https://example.com/path) and https://example.com/end.');
  assert.match(html, /<a href="https:\/\/example\.com\/path"[^>]*>https:\/\/example\.com\/path<\/a>\)/);
  assert.match(html, /<a href="https:\/\/example\.com\/end"[^>]*>https:\/\/example\.com\/end<\/a>\./);
  assert.match(md('https://en.wikipedia.org/wiki/Foo_(bar)'), /href="https:\/\/en\.wikipedia\.org\/wiki\/Foo_\(bar\)"/);
});

test('emphasis needs non-space flanking; arithmetic stays literal', () => {
  assert.doesNotMatch(md('2 * 3 * 4 = 24'), /<em>/);
  assert.doesNotMatch(md('a ** b ** c'), /<strong>/);
  assert.match(md('this is *important* and **bold**'), /<em>important<\/em> and <strong>bold<\/strong>/);
  assert.match(md('_under_ and __strong__'), /<em>under<\/em> and <strong>strong<\/strong>/);
  assert.doesNotMatch(md('snake_case_name stays'), /<em>/);
});

test('backslash escapes render the literal character', () => {
  const html = md('\\*not italic\\* and \\_x\\_ and \\`tick\\`');
  assert.doesNotMatch(html, /<em>|<code/);
  assert.match(html, /\*not italic\* and _x_ and `tick`/);
});

test('literal \\n inside code is preserved when the message has real newlines', () => {
  const html = md('Use this:\n```c\nprintf("a\\n");\n```\nand `"\\n"` inline.');
  assert.match(html, /printf\(&quot;a\\n&quot;\);/);
  assert.match(html, /<code[^>]*>&quot;\\n&quot;<\/code>/);
  // A single-line message that only uses literal \n escapes is still expanded.
  assert.match(md('line one\\nline two'), /line one<br \/>line two/);
});

test('ordered lists keep their start number and survive blank lines between items', () => {
  assert.match(md('3. three\n4. four'), /<ol start="3"/);
  const loose = md('1. one\n\n2. two\n\n3. three');
  assert.equal((loose.match(/<ol/g) || []).length, 1);
  assert.equal((loose.match(/<li>/g) || []).length, 3);
  assert.match(md('1) paren style'), /<ol[^>]*><li>paren style<\/li><\/ol>/);
});

test('nested and continued list items stay inside the list', () => {
  const html = md('- parent\n  - child one\n  - child two\n- sibling\n  continued text');
  assert.equal((html.match(/<ul/g) || []).length, 2);
  assert.match(html, /<li>parent<ul[^>]*><li>child one<\/li><li>child two<\/li><\/ul><\/li>/);
  assert.match(html, /<li>sibling continued text<\/li>/);
  assert.doesNotMatch(html, /<p/);
});

test('headings keep a trailing # that is part of the text', () => {
  assert.match(md('# Fix C#'), />Fix C#<\/h1>/);
  assert.match(md('## Title ##'), />Title<\/h2>/);
});

test('fences accept info strings and tilde fences; blockquote accepts ">" without space', () => {
  assert.match(md('```ts title="a.ts"\nconst a = 1;\n```'), /data-lang="ts"/);
  assert.match(md('~~~\nraw *text*\n~~~'), /<code>raw \*text\*<\/code>/);
  assert.match(md('>quoted line\n>\n> next'), /<blockquote[^>]*>quoted line/);
});

test('HTML in source is escaped', () => {
  const html = md('<script>alert(1)</script> **x**');
  assert.doesNotMatch(html, /<script>/);
  assert.match(html, /&lt;script&gt;/);
});

test('card Markdown names resources, masks other IDs and hashes, and keeps ordinary words', async () => {
  const { renderCardMarkdown, renderInlineMarkdown } = await import('../src/ui/components/markdownRender.ts');
  const text = (src: string, refs?: string[]) => renderCardMarkdown(src, refs).replace(/<[^>]+>/g, '');
  assert.match(text('in chain_18ec90bc75e276ac by inst_18eca1144d04840a'), /in Chain by Conversation/);
  assert.match(text('artifact://art_18ecc1223626f74d'), /Artifact/);
  assert.match(text('[The plan](artifact://art_18ecc1223626f74d)'), /The plan/);
  assert.equal(text('task_18ecc1e82b430fd4 at **c9d6c229**'), '[id] at [id]');
  assert.equal(text('chain_title, task_list and act_now'), 'chain_title, task_list and act_now');
  assert.equal(text('the card own_ref_x', ['own_ref_x']), 'the card [id]');
  const diagram = renderCardMarkdown('```mermaid\nflowchart LR\nA[task_18ecc1e82b430fd4]-->B\nstyle A fill:#1e293bff\n```');
  assert.match(diagram, /data-mermaid-code="[^"]*A\[ref\]--&gt;B[^"]*#1e293bff/);
  assert.doesNotMatch(diagram, /18ecc1e82b430fd4/);
  assert.match(renderCardMarkdown('```sh\nx task_18ecc1e82b430fd4\n```'), /data-code-raw="x \[id\]"/);
  assert.equal(renderInlineMarkdown('**a** <b>x</b>').replace(/&lt;/g, '<').replace(/&gt;/g, '>'), '<strong>a</strong> <b>x</b>');
});

test('links to another host are never taken for in-app paths', () => {
  assert.doesNotMatch(md('[x](//evil.test) [y](/\\evil.test)'), /<a /);
  assert.match(md('[x](/library) [y](#/chains/a)'), /href="\/library".*href="#\/chains\/a"/);
});

test('Mermaid runs strict and a diagram cannot loosen it', async () => {
  const { MERMAID_CONFIG } = await import('../src/ui/components/MarkdownBody.tsx');
  assert.equal(MERMAID_CONFIG.securityLevel, 'strict');
  for (const key of ['secure', 'securityLevel', 'themeCSS', 'dompurifyConfig']) assert.ok(MERMAID_CONFIG.secure.includes(key), key);
  assert.ok(!MERMAID_CONFIG.dompurifyConfig.ALLOWED_TAGS.some((tag) => ['a', 'img', 'button', 'style'].includes(tag)));
});

test('a drawn diagram is cleaned of scripts, links, handlers and external loads', async () => {
  const { JSDOM } = await import('jsdom');
  const { cleanDiagramSvg } = await import('../src/ui/components/mermaidSafety.ts');
  const dom = new JSDOM('<div></div>');
  const saved = (globalThis as any).document;
  (globalThis as any).document = dom.window.document;
  try {
    const host = dom.window.document.querySelector('div')!;
    host.replaceChildren(cleanDiagramSvg(`<svg id="m"><style>#m .node{fill:red}</style><style>body:has(#m) button{display:none}</style><style>@import "https://evil.test/a.css";</style><style>#m{fill:u\\72l(https://evil.test/c)}</style><rect style="fill:u\\72l(https://evil.test/d)"/>
      <script>1</script><a xlink:href="https://evil.test" href="javascript:1" target="_top"><text>keep</text></a>
      <image href="https://evil.test/x.png"/><use href="#arrow"/><path marker-end="url(#m_end)" style="fill:url(https://evil.test/f)"/><animate attributeName="href" to="javascript:1"/>
      <g onclick="x()" tabindex="0" data-artifact-id="art_x" data-id="A"><foreignObject><div><form action="//evil.test"><input><button>Approve</button></form><img src="https://evil.test/i.png" onerror="x()"></div></foreignObject></g></svg>`));
    const svg = host.querySelector('svg')!;
    assert.equal(svg.querySelector('script, form, input, button, animate, [onclick], [onerror], [tabindex], [data-artifact-id]'), null);
    assert.doesNotMatch(host.innerHTML, /evil\.test|javascript:|:has|@import/);
    assert.equal(svg.querySelector('text')!.textContent, 'keep');
    assert.equal(svg.querySelector('use')!.getAttribute('href'), '#arrow');
    assert.equal(svg.querySelector('path')!.getAttribute('marker-end'), 'url(#m_end)');
    assert.equal(svg.querySelector('g')!.getAttribute('data-id'), 'A');
    assert.match(svg.querySelector('style')!.textContent!, /fill:red/);
  } finally { (globalThis as any).document = saved; }
});

test('a diagram that could call an outside address is refused before it is drawn; ordinary text is not', async () => {
  const { drawableDiagram } = await import('../src/ui/components/mermaidSafety.ts');
  const flow = (line: string) => `flowchart LR\n${line}\nA --> B`;
  for (const bad of [
    flow('A@{ img: "https://evil.test/a.png" }'), flow("A@{ shape: x, 'img' : 'http://e' }"), flow('A@{ label: "}", img: "//e" }'),
    flow('A@{ "\\x69mg": "http://host/x", label: "a" }'), flow('A@{ "\\u0069mg": "http://host/x" }'), flow('A@{\n "im\\\n g": "http://h" }'),
    flow('A@{ k: &a img, *a : "http://host/x" }'), flow('A@{ img: |\n ht\n tps://h\n}'),
    'stateDiagram-v2\nclassDef c background-image:url(http://host/x)\nclass S c', 'block-beta\nA\nstyle A background-image:URL(http://host/x)',
    flow('style A fill:u\\72l(http://host/x)'), flow('style A fill:\\url(http://host/x)'), flow('style A fill:image-set("http://host/x")'),
    flow('style A fill:u%%{init: {}}%%rl(x)'), flow('A%%{init: {}}%%@{ shape: x }'),
    '%%{init: {"themeVariables": {"x": "\\u0075rl(\\u002f/h)"}}}%%\n' + flow('A'), flow('A["\\u0068ttps://h"]'),
    'sequenceDiagram\nproperties A: {"icon": "https://host/x"}', 'sequenceDiagram\nproperties A: {"\\u0069con": "x"}', flow('%%x\n@import "x"'),
  ]) assert.equal(drawableDiagram(bad), null, bad);
  for (const good of [
    'classDiagram\nclass P {\n img: string\n}', flow('A[img: logo]'), 'sequenceDiagram\nA->>B: img: ready', flow('A["one\\ntwo"]'), flow('A[\\parallel\\]'),
    '%%{init: {"theme": "dark"}}%%\n' + flow('A'), flow('A@{ shape: rounded, label: "x" }'), 'sequenceDiagram\nA->>B: properties and icon',
  ]) assert.equal(drawableDiagram(good), good);
  assert.equal(drawableDiagram(flow('A[https://a.test]'))!.replaceAll('\u200b', ''), flow('A[https://a.test]'), 'an address stays readable');
  assert.doesNotMatch(drawableDiagram(flow('A[https://a.test //b ht\ttp://c]'))!, /https?:\/|\/\/|\t/, 'but cannot be followed');
});

test('gist lines lose IDs in the text only: a link keeps its address', async () => {
  const { cardGist } = await import('../src/ui/components/attention/compactCardModel.ts');
  const line = (text: string) => cardGist({ kind: 'task', gist: [text], action_refs: { task_id: 'task_secret_x' } } as any)[0];
  assert.match(line('[why](https://host/commit/abc1234f)'), /href="https:\/\/host\/commit\/abc1234f"[^>]*>why</);
  assert.doesNotMatch(line('see task_secret_x at abc1234f').replace(/<[^>]+>/g, ''), /task_secret_x|abc1234f/);
});

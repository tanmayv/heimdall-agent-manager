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

/** The frame is a browser's job; this drives the page's side of it with a stand-in document. */
async function withFrame(run: (h: { dom: any; frames: () => any[]; nonce: (frame: any) => string; hello: (frame: any, data?: any, source?: any) => Promise<any>; make: (opts?: any) => any }) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const { createDiagramFrame } = await import('../src/ui/components/diagramFrame.ts');
  const dom: any = new JSDOM('<body></body>', { url: 'http://localhost/' });
  const saved = { window: (globalThis as any).window, document: (globalThis as any).document };
  Object.assign(globalThis as any, { window: dom.window, document: dom.window.document });
  const ports: MessagePort[] = [];
  const made: any[] = [];
  const tick = () => new Promise((r) => setTimeout(r, 15));
  try {
    await run({
      dom,
      frames: () => [...dom.window.document.querySelectorAll('iframe')],
      nonce: (frame) => frame.srcdoc.match(/'nonce-([0-9a-f]{32})'/)[1],
      hello: async (frame, data, source = frame.contentWindow) => {
        let got: any;
        frame.contentWindow.postMessage = (message: any, _origin: string, transfer: MessagePort[]) => { got = { message, port: transfer[0] }; ports.push(transfer[0]); };
        dom.window.dispatchEvent(new dom.window.MessageEvent('message', { source, data }));
        await tick();
        return got;
      },
      make: (opts) => { const frame = createDiagramFrame({ loadMermaid: async () => 'MERMAID', ...opts }); made.push(frame); return frame; },
    });
  } finally {
    for (const frame of made) frame.dispose();
    for (const port of ports) port.close();
    Object.assign(globalThis as any, saved);
  }
}
const rejects = (promise: Promise<unknown>) => promise.then(() => 'drawn', (error) => `${error.constructor.name}: ${error.message}`);

test('diagrams draw in a frame that cannot reach the app or the network', async () => {
  const { MERMAID_CONFIG, diagramFrameDocument, diagramImageUrl } = await import('../src/ui/components/diagramFrame.ts');
  assert.equal(MERMAID_CONFIG.securityLevel, 'strict');
  for (const key of ['secure', 'securityLevel', 'dompurifyConfig']) assert.ok(MERMAID_CONFIG.secure!.includes(key), key);
  const html = diagramFrameDocument('abc');
  assert.match(html, /content="default-src 'none'; script-src 'nonce-abc'; style-src 'unsafe-inline'; img-src data:; form-action 'none'; base-uri 'none'"/);
  assert.doesNotMatch(html, /https?:/);
  assert.match(diagramImageUrl('<svg>#"</svg>'), /^data:image\/svg\+xml;charset=utf-8,%3Csvg%3E%23%22/);
  await withFrame(async (h) => {
    const frame = h.make();
    assert.equal(h.frames().length, 0, 'nothing before the first diagram');
    void rejects(frame.draw('a', 'dark'));
    assert.equal(h.frames()[0].getAttribute('sandbox'), 'allow-scripts');
  });
});

test('the page accepts a diagram only over the port of its own frame, and reuses that frame', async () => {
  await withFrame(async (h) => {
    const frame = h.make();
    const first = frame.draw('one', 'dark');
    const second = frame.draw('two', 'default');
    assert.equal(h.frames().length, 1);
    const el = h.frames()[0];
    const nonce = h.nonce(el);
    assert.equal(await h.hello(el, { nonce }, h.dom.window), undefined, 'another window');
    assert.equal(await h.hello(el, { nonce: 'f'.repeat(32) }), undefined, 'another nonce');
    const { message, port } = await h.hello(el, { nonce });
    assert.deepEqual(message, { nonce, mermaid: 'MERMAID' });
    const asked: any[] = [];
    port.onmessage = ({ data }: any) => {
      asked.push(data);
      port.postMessage({ id: 99, svg: '<svg>forged</svg>', width: 1, height: 1 });
      port.postMessage({ id: data.id, svg: `<svg>${data.code}</svg>`, width: 10, height: 20 });
    };
    port.postMessage({ ready: true });
    assert.deepEqual(await first, { svg: '<svg>one</svg>', width: 10, height: 20 });
    assert.deepEqual(await second, { svg: '<svg>two</svg>', width: 10, height: 20 });
    assert.deepEqual(asked.map(({ code, theme }) => [code, theme]), [['one', 'dark'], ['two', 'default']]);
    port.onmessage = ({ data }: any) => port.postMessage({ id: data.id, ...(data.code === 'bad' ? { error: 'Parse error' } : { svg: '<svg/>', width: NaN, height: 5 }) });
    assert.equal(await rejects(frame.draw('bad', 'dark')), 'DiagramSyntaxError: Parse error');
    assert.equal(await rejects(frame.draw('sizeless', 'dark')), 'DiagramSyntaxError: nothing to show');
    assert.equal(h.frames().length, 1);
  });
});

test('a frame that hangs, navigates or cannot start is dropped, and the next diagram gets a new one', async () => {
  await withFrame(async (h) => {
    const frame = h.make({ drawMs: 30, readyMs: 60 });
    const never = rejects(frame.draw('x', 'dark'));
    assert.equal(await never, 'Error: the diagram frame did not start');
    assert.equal(h.frames().length, 0);

    const slow = rejects(frame.draw('x', 'dark'));
    const { port } = await h.hello(h.frames()[0], { nonce: h.nonce(h.frames()[0]) });
    port.postMessage({ ready: true });
    assert.equal(await slow, 'Error: the diagram took too long');
    assert.equal(h.frames().length, 0);

    const moved = rejects(frame.draw('x', 'dark'));
    for (let i = 0; i < 2; i += 1) h.frames()[0].dispatchEvent(new h.dom.window.Event('load'));
    assert.equal(await moved, 'Error: the diagram frame navigated');

    const broken = h.make({ loadMermaid: async () => { throw new Error('offline'); } });
    const failed = rejects(broken.draw('x', 'dark'));
    const el = h.frames().at(-1);
    await h.hello(el, { nonce: h.nonce(el) });
    assert.equal(await failed, 'Error: Mermaid could not be loaded');
  });
});

test('queued diagrams do not fail each other: a hung one is dropped and the rest draw in a new frame', async () => {
  await withFrame(async (h) => {
    const frame = h.make({ drawMs: 60 });
    const hung = rejects(frame.draw('hung', 'dark'));
    const second = frame.draw('second', 'dark');
    const third = frame.draw('third', 'dark');
    const serve = async (answer: (data: any, port: any) => void) => {
      const el = h.frames()[0];
      const { port } = await h.hello(el, { nonce: h.nonce(el) });
      const asked: string[] = [];
      port.onmessage = ({ data }: any) => { asked.push(data.code); answer(data, port); };
      port.postMessage({ ready: true });
      return asked;
    };
    const asked = await serve(() => {});
    assert.equal(await hung, 'Error: the diagram took too long');
    assert.deepEqual(asked, ['hung'], 'nothing else was posted while it drew');
    // Each answer takes most of the limit: queued time does not count against a diagram.
    const again = await serve((data, port) => { setTimeout(() => port.postMessage({ id: data.id, svg: `<svg>${data.code}</svg>`, width: 1, height: 1 }), 40); });
    assert.equal((await second).svg, '<svg>second</svg>');
    assert.deepEqual(again, ['second'], 'one at a time');
    assert.equal((await third).svg, '<svg>third</svg>');
    assert.equal(h.frames().length, 1);
  });
});

test('gist lines lose IDs in the text only: a link keeps its address', async () => {
  const { cardGist } = await import('../src/ui/components/attention/compactCardModel.ts');
  const line = (text: string) => cardGist({ kind: 'task', gist: [text], action_refs: { task_id: 'task_secret_x' } } as any)[0];
  assert.match(line('[why](https://host/commit/abc1234f)'), /href="https:\/\/host\/commit\/abc1234f"[^>]*>why</);
  assert.doesNotMatch(line('see task_secret_x at abc1234f').replace(/<[^>]+>/g, ''), /task_secret_x|abc1234f/);
});

test('artifact references render as inline links that open the artifact page here', () => {
  const id = 'art_18ecc1223626f74d';
  const links = (src: string) => [...md(src).matchAll(/<a href="#\/library\/artifacts\/(art_[0-9a-f]+)" data-artifact-id="\1"[^>]*>[\s\S]*?<span data-artifact-label="true">([^<]*)<\/span><\/a>/g)].map((m) => [m[1], m[2]]);
  assert.deepEqual(links(`see artifact://${id}`), [[id, id]]);
  assert.deepEqual(links(`see [The plan](artifact://${id})`), [[id, 'The plan']]);
  assert.deepEqual(links(`open https://app.ninjy.dev/#/library/artifacts/${id}.`), [[id, id]]);
  assert.deepEqual(links(`open https://app.ninjy.dev/library/artifacts/${id}`), [[id, id]]);
  assert.deepEqual(links(`[clip](https://app.ninjy.dev/#/library/artifacts/${id})`), [[id, 'clip']]);
  assert.deepEqual(links(`[clip](#/library/artifacts/${id})`), [[id, 'clip']]);
  assert.deepEqual(links(`saved as ${id}, done`), [[id, id]]);
  // No pill, and no new window or tab.
  const html = md(`artifact://${id}`);
  assert.doesNotMatch(html, /rounded-full|target="_blank"|<button/);
  assert.match(html, /data-debug-id="artifact-link-art_18ecc1223626f74d"/);
  // Code keeps the ID as written, with a link to the artifact right after it.
  for (const ref of [id, `artifact://${id}`, `https://app.ninjy.dev/#/library/artifacts/${id}`]) {
    const code = md(`\`${ref}\``);
    assert.match(code, new RegExp(`<code[^>]*>${ref.replace(/[/.]/g, '\\$&')}</code> <a href="#/library/artifacts/${id}"[^>]*data-debug-id="artifact-link-${id}-code"`));
    assert.match(code, /data-artifact-placeholder="true">Open<\/span><\/a>/);
  }
  assert.doesNotMatch(md(`\`cat ${id}\``), /<a /);
  // Not artifacts: other paths, snake_case words, other sites' links.
  assert.deepEqual(links(`art_history https://example.com/art/${id}x`), []);
  assert.deepEqual(links('https://example.com/library/artifacts'), []);
  assert.match(md('https://example.com/x'), /target="_blank"/);
});

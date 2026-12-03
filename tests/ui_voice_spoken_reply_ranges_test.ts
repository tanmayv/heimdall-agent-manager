import assert from 'node:assert/strict';
import { test } from 'node:test';
import { JSDOM } from 'jsdom';
import { pendingSpokenRanges } from '../src/ui/components/chat/spokenReplyRanges.ts';
import { renderMarkdown } from '../src/ui/components/markdownRender.ts';

function fixture(t, ...markdown: string[]) {
  const dom = new JSDOM(markdown.map(source => '<article>' + renderMarkdown(source, false) + '</article>').join(''));
  t.after(() => dom.window.close());
  const bodies = [...dom.window.document.querySelectorAll('article')];
  return { dom, bodies, map: (chunks: string[], heard = 0) => pendingSpokenRanges(bodies, chunks, heard) };
}

test('voice progress dims only matched pending text across lists, formatting, and omitted code', t => {
  const { bodies, map } = fixture(t, [
    'Start here.',
    '',
    '- Use **the** `private command` build.',
    '- Check [the logs](/logs).',
    '- Never spoken.',
    '',
    '~~~sh',
    'Check the logs.',
    '~~~',
  ].join('\n'));
  const original = bodies[0].innerHTML;
  const prose = ['Start here.', 'Use the \n build. Check the logs.'];
  assert.equal(map(prose).map(r => r.toString()).join('').replace(/\s+/g, ' ').trim(),
    'Start here.Use the build.Check the logs.');
  const pending = map(prose, 1);
  assert.ok(pending.some(r => r.startContainer.parentElement?.tagName === 'STRONG'));
  assert.ok(pending.some(r => r.startContainer.parentElement?.tagName === 'A'));
  assert.ok(pending.every(r => !r.startContainer.parentElement?.closest('code, pre, button')));
  assert.ok(pending.every(r => !/Start here|Never spoken|private command/.test(r.toString())));
  assert.deepEqual(map(prose, 2), []);
  assert.equal(bodies[0].innerHTML, original, 'ranges never split or replace the rendered nodes');
});

test('voice progress advances through repeated chunks once without touching ambiguous omitted prose', t => {
  const { bodies, map } = fixture(t, 'Same.\n\nSame.', 'Omitted detail. Repeat.\n\nRepeat. Finally.');
  const chunks = ['Same.', 'Same.', 'Repeat.', 'Finally.'];
  const ranges = map(chunks, 1);
  assert.deepEqual(ranges.map(r => r.toString()), ['Same.', 'Finally.']);
  assert.equal(ranges[0].startContainer.parentElement, bodies[0].querySelectorAll('p')[1]);
  assert.equal(ranges[1].startContainer.parentElement, bodies[1].querySelectorAll('p')[1]);
});

test('voice progress does not match a transformed chunk inside another word', t => {
  const { map } = fixture(t, 'Catalog item.\n\nNext.');
  assert.deepEqual(map(['log', 'Next.']).map(r => r.toString()), ['Next.']);
});

test('voice progress previews later eligible text before its first audio frame', t => {
  const { bodies } = fixture(t, [
    'Spoken first. Later prose.',
    '',
    '~~~sh',
    'Code outside speech',
    '~~~',
    '',
    '- First item',
    '- Second item',
    '- Third item',
    '- Fourth item is omitted',
  ].join('\n'));
  const chunks = ['Spoken first.'];
  const pending = (heard: number, preview: boolean) =>
    pendingSpokenRanges(bodies, chunks, heard, preview).map(range => range.toString().trim());
  assert.deepEqual(pending(0, true), ['Spoken first.', 'Later prose.', 'First item', 'Second item', 'Third item']);
  assert.deepEqual(pending(1, true), ['Later prose.', 'First item', 'Second item', 'Third item'],
    'draining the first chunk removes only that chunk while later audio is absent');
  assert.deepEqual(pending(0, false), ['Spoken first.'], 'relay end removes any unconfirmed preview');
});

test('voice progress accepts both sides of the relay cut inside a long word', t => {
  const sentence = Array(40).fill('example').join(' ') + '.';
  const left = sentence.slice(0, 300);
  const right = sentence.slice(300);
  assert.ok(left.endsWith('exam') && right.startsWith('ple'));
  const { map } = fixture(t, 'Intro. ' + sentence);
  assert.deepEqual(map(['Intro.', left, right], 1).map(r => r.toString()), [left, right]);
  assert.deepEqual(map(['Intro.', left, right], 2).map(r => r.toString()), [right]);
  assert.deepEqual(map(['Intro.', right]).map(r => r.toString()), ['Intro.'],
    'an orphan fragment cannot match inside a word without the preceding relay cutoff');
});

test('voice progress leaves filtered lines normal within a single rendered paragraph', t => {
  const { bodies } = fixture(t, 'Intro.\n| filtered line\nNext sentence.\n    indented code\nClosing sentence.');
  assert.equal(bodies[0].querySelectorAll('p').length, 1);
  assert.equal(bodies[0].querySelectorAll('p > br').length, 4);
  const ranges = pendingSpokenRanges(bodies, ['Intro.'], 1, true);
  assert.deepEqual(ranges.map(range => range.toString()), ['Next sentence.', 'Closing sentence.']);
});

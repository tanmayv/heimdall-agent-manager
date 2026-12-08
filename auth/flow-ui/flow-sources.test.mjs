/* Run: node --test flow-sources.test.mjs */
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  sameOriginPath, sourceButtons, unrenderableFieldTypes, promptChoices, initialChoice,
} from './flow-sources.js';

const O = 'https://auth.brolabs.ai';
const redirect = (to) => ({ component: 'xak-flow-redirect', to });
// What default-authentication-identification sends once 70-social-sources.yaml is applied.
const SOURCES = [
  { name: 'GitHub', icon_url: '/static/authentik/sources/github.svg', promoted: false, challenge: redirect('/source/oauth/login/github/') },
  { name: 'Google', icon_url: '/static/authentik/sources/google.svg', promoted: false, challenge: redirect('/source/oauth/login/google/') },
];

test('identification sources: one button per source, following its redirect', () => {
  const { buttons, unsupported } = sourceButtons(SOURCES, O);
  assert.equal(unsupported, 0);
  assert.deepEqual(buttons, [
    { name: 'GitHub', href: '/source/oauth/login/github/', brand: 'github' },
    { name: 'Google', href: '/source/oauth/login/google/', brand: 'google' },
  ]);
});

test('no sources: no buttons', () => {
  for (const s of [undefined, null, [], 'x']) assert.deepEqual(sourceButtons(s, O), { buttons: [], unsupported: 0 });
});

test('unknown OAuth source gets a plain button; query and absolute same-origin URLs kept relative', () => {
  const { buttons } = sourceButtons([
    { name: 'Corp SSO', challenge: redirect('/source/oauth/login/corp/?next=%2Fx') },
    { name: 'Abs', challenge: redirect(`${O}/source/oauth/login/github/`) },
  ], O);
  assert.deepEqual(buttons, [
    { name: 'Corp SSO', href: '/source/oauth/login/corp/?next=%2Fx', brand: null },
    { name: 'Abs', href: '/source/oauth/login/github/', brand: 'github' },
  ]);
});

test('sources we cannot drive are counted, never followed', () => {
  const bad = [
    { name: 'Plex', challenge: { component: 'ak-source-plex', client_id: 'x', slug: 'plex' } },
    { name: 'Evil', challenge: redirect('https://evil.example/source/oauth/login/github/') },
    { name: 'Proto', challenge: redirect('//evil.example/x') },
    { name: 'Slash', challenge: redirect('/\\evil.example') },
    { name: 'JS', challenge: redirect('javascript:alert(1)') },
    { name: 'Ctl', challenge: redirect('/source/oauth/login/github/\n//evil') },
    { name: 'Empty', challenge: redirect('') },
    { name: '', challenge: redirect('/source/oauth/login/github/') },
    { name: 'NoChallenge' },
    null,
  ];
  const { buttons, unsupported } = sourceButtons([...bad, SOURCES[0]], O);
  assert.equal(unsupported, bad.length);
  assert.deepEqual(buttons.map((b) => b.name), ['GitHub']);
});

test('sameOriginPath', () => {
  assert.equal(sameOriginPath('/a/b/?c=1#h', O), '/a/b/?c=1');
  assert.equal(sameOriginPath('/a/../b/', O), '/b/');
  for (const bad of [undefined, null, 1, '', 'a/b', '//x.example/', '/\\x.example', 'https://x.example/', 'data:text/html,x', '/a\tb'])
    assert.equal(sameOriginPath(bad, O), null, String(bad));
});

// The invite flow's choice prompt as Authentik serialises it (stages/prompt/stage.py clean_choices).
const CHOICE = {
  field_key: 'brolabs_signup_method', label: 'How do you want to sign in?', type: 'radio-button-group',
  required: true, placeholder: '', initial_value: 'password', order: 0, sub_text: '',
  choices: [
    { value: 'password', label: 'Username and password' },
    { value: 'github', label: 'GitHub' },
    { value: 'google', label: 'Google' },
  ],
};

test('choice prompt: choices and default', () => {
  assert.deepEqual(promptChoices(CHOICE).map((c) => c.value), ['password', 'github', 'google']);
  assert.equal(initialChoice(CHOICE), 'password');
  assert.equal(initialChoice({ ...CHOICE, initial_value: 'nope' }), 'password');
  assert.equal(initialChoice({ ...CHOICE, initial_value: 'google' }), 'google');
  assert.deepEqual(promptChoices({ choices: ['a', { value: 'b' }] }), [{ value: 'a', label: 'a' }, { value: 'b', label: 'b' }]);
  assert.deepEqual(promptChoices({ choices: null }), []);
  assert.equal(initialChoice({ choices: null, initial_value: 'x' }), '');
});

test('prompt field types: invite-flow fields render here, unknown ones go to the stock page', () => {
  const invite = ['username', 'password', 'password', 'text', 'email', 'checkbox', 'static', 'radio-button-group'];
  assert.deepEqual(unrenderableFieldTypes(invite.map((type) => ({ type }))), []);
  assert.deepEqual(unrenderableFieldTypes([{ type: 'text' }, { type: 'file' }, { type: 'date' }, { type: 'file' }]), ['file', 'date']);
  assert.deepEqual(unrenderableFieldTypes(undefined), []);
});

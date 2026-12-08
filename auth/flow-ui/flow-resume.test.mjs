/* Run: node --test flow-resume.test.mjs */
import test from 'node:test';
import assert from 'node:assert/strict';
import { flowRedirectTarget, executorQuery, isLandingVisit, LANDING_URL, LANDING_NEXT } from './flow-resume.js';

const O = 'https://auth.brolabs.ai';
const AUTH = '/application/o/authorize/?client_id=abc&response_type=code&state=s1';
const q = (next) => `?next=${encodeURIComponent(next)}&flow=x`;

test('normal login: non-root redirect is unchanged', () => {
  assert.equal(flowRedirectTarget('/application/o/authorize/?client_id=abc', q(AUTH), O), '/application/o/authorize/?client_id=abc');
  assert.equal(flowRedirectTarget('https://app.example.com/cb', q(AUTH), O), 'https://app.example.com/cb');
});

test('add-account: root redirect resumes authorize without prompt=login', () => {
  const next = AUTH + '&prompt=login';
  for (const to of ['/', '/if/user/', O + '/', O + '/if/user/', undefined]) {
    assert.equal(flowRedirectTarget(to, q(next), O), AUTH, String(to));
  }
});

test('add-account: only the login token is removed from prompt', () => {
  const base = '/application/o/authorize/?client_id=abc&response_type=code&state=s1';
  assert.equal(flowRedirectTarget('/', q(AUTH + '&prompt=consent'), O), base + '&prompt=consent');
  assert.equal(flowRedirectTarget('/', q(AUTH + '&prompt=select_account'), O), base + '&prompt=select_account');
  assert.equal(flowRedirectTarget('/', q(AUTH + '&prompt=login%20consent'), O), base + '&prompt=consent');
  assert.equal(flowRedirectTarget('/', q(AUTH + '&prompt=consent+login'), O), base + '&prompt=consent');
});

test('malicious next is rejected, challenge.to followed', () => {
  const bad = [
    'https://evil.com/application/o/authorize/',
    '//evil.com/application/o/authorize/',
    '/\\evil.com',
    '/application/o/authorize/\\..\\x',
    '\\\\evil.com/application/o/authorize/',
    'javascript:alert(1)',
    '/application/o/authorize/\n//evil.com',
    '/application/o/token/',
    '/other/application/o/authorize/',
    '/application/o/authorize/../../if/user/',
  ];
  for (const next of bad) assert.equal(flowRedirectTarget('/', q(next), O), '/', next);
});

test('foreign-origin root redirect is not treated as root', () => {
  assert.equal(flowRedirectTarget('https://evil.com/', q(AUTH), O), 'https://evil.com/');
});

test('no next (sign-in no app started): root redirect lands on the Ninjy home page', () => {
  assert.equal(LANDING_URL, 'https://www.ninjy.ai/');
  for (const search of ['', '?flow=x', '?flow=brolabs-invite-enrollment&itoken=t', '?next=']) {
    for (const to of ['/', '/if/user/', O + '/', O + '/if/user/', undefined, '']) {
      assert.equal(flowRedirectTarget(to, search, O), LANDING_URL, `${search} ${to}`);
    }
  }
});

test('no next: a non-root redirect (mid-flow source step) is still followed', () => {
  assert.equal(flowRedirectTarget('/source/oauth/login/github/', '?flow=x&itoken=t', O), '/source/oauth/login/github/');
  assert.equal(flowRedirectTarget('/if/admin/', '', O), '/if/admin/');
});

test('an app next that is not an authorize URL keeps the root redirect (admins: /if/user/, /if/admin/)', () => {
  assert.equal(flowRedirectTarget('/if/user/', q('/if/user/'), O), '/if/user/');
  assert.equal(flowRedirectTarget('/', q('/if/admin/'), O), '/');
  assert.equal(flowRedirectTarget('/if/admin/', q('/if/admin/'), O), '/if/admin/');
});

test('the landing next maps to the fixed landing URL whatever the page query', () => {
  for (const to of [LANDING_NEXT, O + LANDING_NEXT, '/heimdall-login/?landing=1&x=y']) {
    assert.equal(flowRedirectTarget(to, '', O), LANDING_URL, to);
    assert.equal(flowRedirectTarget(to, q(AUTH), O), LANDING_URL, to);
  }
});

test('landing look-alikes are not mapped (no open redirect, no foreign origin)', () => {
  for (const to of ['https://evil.com/heimdall-login/?landing=1', '/heimdall-login/x?landing=1',
    '/heimdall-login/?landingX=1', 'https://evil.com/']) {
    assert.equal(flowRedirectTarget(to, '', O), to, to);
  }
});

test('executorQuery: drops flow, keeps the app next and itoken verbatim, adds the landing next only when absent', () => {
  const landing = `next=${encodeURIComponent(LANDING_NEXT)}`;
  assert.equal(LANDING_NEXT, '/heimdall-login/?landing=1');
  assert.equal(executorQuery(''), landing);
  assert.equal(executorQuery('?flow=default-authentication-flow'), landing);
  assert.equal(executorQuery('?next='), landing);
  assert.equal(executorQuery('?flow=brolabs-invite-enrollment&itoken=tok123'), `itoken=tok123&${landing}`);
  assert.equal(executorQuery('?code=c&state=s&flow=brolabs-invite-enrollment'), `code=c&state=s&${landing}`);
  assert.equal(executorQuery(q(AUTH)), `next=${encodeURIComponent(AUTH)}`);
  assert.equal(executorQuery('?next=%2Fif%2Fadmin%2F'), 'next=%2Fif%2Fadmin%2F');
});

test('isLandingVisit only on the landing bounce', () => {
  assert.equal(isLandingVisit('?landing=1'), true);
  assert.equal(isLandingVisit(''), false);
  assert.equal(isLandingVisit(q(AUTH)), false);
  assert.equal(isLandingVisit('?flow=brolabs-invite-enrollment&itoken=t'), false);
});

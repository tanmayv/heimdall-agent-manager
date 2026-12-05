// PLAYWRIGHT_MODULE=/path/to/playwright KNOWLEDGE_EVIDENCE=/path/to/output node tests/e2e/knowledge_page_browser_check.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = fileURLToPath(new URL('../../', import.meta.url));
const evidence = process.env.KNOWLEDGE_EVIDENCE || await fs.mkdtemp(path.join(os.tmpdir(), 'knowledge-page-'));
await fs.mkdir(evidence, { recursive: true });
const server = await createServer({ root, server: { host: '127.0.0.1', port: 0 } });
await server.listen();
const origin = `http://127.0.0.1:${server.httpServer.address().port}`;
let browser;
try {
  browser = await chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined, headless: true, args: ['--no-sandbox'] });
  for (const [width, height] of [[1280, 860], [390, 844]]) {
    const mobile = width === 390;
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce', permissions: ['clipboard-read', 'clipboard-write'] });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
    await page.route('**/tests/fixtures/icon.png', async (route) => route.fulfill({ response: await route.fetch({ url: origin + '/icon.png' }) }));
    await page.routeWebSocket('**/*', (route) => route.close());
    const by = (debug) => page.locator(`[data-debug-id="${debug}"]`);
    const list = by('knowledge-list');
    const reader = by('knowledge-reader');
    const listScroll = by('knowledge-list-scroll');
    const shot = async (view) => {
      await page.evaluate(() => document.fonts.ready.then(() => true));
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), `${view}: no horizontal page overflow`);
      await page.screenshot({ path: path.join(evidence, `${width}x${height}-${view}.png`) });
    };
    await page.goto(`${origin}/tests/fixtures/knowledge-page.html#/projects/proj_release`);
    await by('project-knowledge-section').getByText('Knowledge · 10 topics').waitFor();
    await by('project-knowledge-section').getByText('Hold the canary', { exact: false }).waitFor();
    assert.equal(await by('project-knowledge-section').getByRole('listitem').count(), 5);
    assert.match(await by('project-knowledge-section').getByRole('listitem').first().innerText(), /verify the canary/);
    const projectAndMemoryShareFlow = await by('project-knowledge-section').evaluate((node) =>
      node.nextElementSibling?.getAttribute('data-debug-id') === 'project-view-memories-card');
    assert.ok(projectAndMemoryShareFlow, 'Knowledge immediately precedes Memory in Project detail');
    const y = await by('project-knowledge-section').evaluate((node) => node.getBoundingClientRect().top);
    if (y > height / 2) await by('project-knowledge-section').evaluate((node) => node.scrollIntoView({ block: 'start' }));
    await shot('project');

    await by('project-view-knowledge').click();
    await list.getByText('How do we verify the canary before rollout?', { exact: true }).waitFor();
    assert.equal(await by('knowledge-filter-project').getAttribute('aria-pressed'), 'true');
    const nav = by('shell-nav-knowledge');
    if (mobile) await by('shell-sidebar-collapse-toggle').click();
    assert.equal(await nav.evaluate((node) => node.previousElementSibling?.getAttribute('data-debug-id')), 'shell-nav-memory');
    await nav.click();
    await list.getByText('How do we triage a support escalation?').waitFor();
    await list.getByText(/2h ago · 3 sources/).waitFor();
    assert.equal(await list.getByText('How should we write incident updates?').count(), 1);
    await shot('list');

    await by('knowledge-filter-global').click();
    await list.getByText('How should we write incident updates?').waitFor();
    assert.equal(await list.getByText('How do we verify the canary before rollout?').count(), 0);
    await by('knowledge-filter-all').click();
    await by('knowledge-search').fill('customer-facing regression');
    await by('knowledge-open-ktop_rollback').waitFor();
    assert.equal(await list.getByRole('listitem').count(), 1);
    await by('knowledge-search').fill('');

    await by('knowledge-open-ktop_canary').click();
    await reader.getByRole('heading', { name: 'How do we verify the canary before rollout?' }).waitFor();
    await reader.getByRole('heading', { name: 'Sources' }).waitFor();
    assert.equal(await list.isVisible(), !mobile);
    assert.doesNotMatch(await reader.getByRole('heading', { name: 'When to pause' }).locator('..').innerText(), /decision_canary_hold/);
    await by('knowledge-source-mark-lead-1').click();
    assert.match(await page.locator(':focus').innerText(), /task_release_checklist/);
    await reader.evaluate((node) => node.scrollTop = 0);
    await shot('reader');
    await reader.getByRole('heading', { name: 'Sources' }).scrollIntoViewIfNeeded();
    await shot('sources');
    await reader.evaluate((node) => node.scrollTop = 0);

    if (!mobile) {
      await listScroll.evaluate((node) => node.scrollTop = node.scrollHeight);
      assert.ok(await listScroll.evaluate((node) => node.scrollTop > 0));
      assert.equal(await reader.evaluate((node) => node.scrollTop), 0);
      await reader.evaluate((node) => node.scrollTop = node.scrollHeight);
      assert.ok(await reader.evaluate((node) => node.scrollTop > 0));
      assert.ok(await listScroll.evaluate((node) => node.scrollTop > 0));
      await listScroll.evaluate((node) => node.scrollTop = 0);
      await reader.evaluate((node) => node.scrollTop = 0);
    }

    await by('knowledge-edit').click();
    await by('knowledge-editor').waitFor();
    assert.equal(await by('knowledge-details').getAttribute('open'), null);
    assert.equal(await by('knowledge-editor').locator('textarea').count(), 4);
    await shot('edit');
    const answer = by('knowledge-section-answer-0');
    const originalText = await answer.inputValue();
    await answer.fill('- Replace the section with a different answer.');
    const unassigned = by('knowledge-unassigned-0-0');
    await unassigned.getByText('task · task_release_checklist', { exact: true }).waitFor();
    assert.ok(await by('knowledge-save').isDisabled(), 'ambiguous changes cannot silently drop citations');
    await unassigned.scrollIntoViewIfNeeded();
    await shot('unassigned');
    await unassigned.getByRole('button', { name: 'Attach references' }).click();
    await by('knowledge-unassigned-0-0').getByText('file · runbooks/release.md', { exact: true }).waitFor();
    assert.ok(await by('knowledge-save').isDisabled(), 'attaching one group does not discard remaining groups');
    await by('knowledge-unassigned-0-0-remove').click();
    await by('knowledge-unassigned-0-0-remove').click();
    assert.ok(await by('knowledge-save').isEnabled(), 'explicitly placing or removing every reference allows a save');
    await by('knowledge-cancel').click();
    await by('knowledge-edit').click();
    await answer.waitFor();
    assert.equal(await answer.inputValue(), originalText);

    await by('knowledge-source-picker-0').locator('summary').click();
    await by('knowledge-source-id-0').fill('task_review_checkpoint');
    await by('knowledge-add-source-0').click();
    await by('knowledge-remove-source-0-0-2').waitFor();
    await answer.fill((await answer.inputValue()).replace('30 minutes', '45 minutes').replace('a noisy region', 'a regional spike'));
    await by('knowledge-save').click();
    await reader.getByText('45 minutes.', { exact: false }).waitFor();
    assert.match(await by('knowledge-source-mark-lead-1').getAttribute('aria-label'), /source 1/);
    await reader.getByText('task · task_review_checkpoint', { exact: true }).waitFor();
    const saved = await page.evaluate(() => window.knowledgeFixture.readSections('ktop_canary'));
    assert.match(saved[0].claims[0].text, /45 minutes/);
    assert.match(saved[0].claims[1].text, /a regional spike/);
    assert.deepEqual(saved[0].claims[0].sources.map(({ id }) => id), ['task_release_checklist', 'runbooks/release.md', 'task_review_checkpoint']);
    assert.deepEqual(saved[0].claims[1].sources.map(({ id }) => id), ['runbooks/release.md']);

    await page.evaluate(() => window.knowledgeFixture.changeTitle('ktop_canary', 'Canary checks before promotion'));
    await by('knowledge-edit').click();
    const question = by('knowledge-question');
    await question.waitFor();
    assert.equal(await question.inputValue(), 'Canary checks before promotion', 'Edit opens a fresh detail revision');
    await question.fill('Local draft for the canary');
    await page.evaluate(() => window.knowledgeFixture.changeTitle('ktop_canary', 'Canary review before promotion'));
    await by('knowledge-save').click();
    await reader.getByRole('alert').getByText(/Your draft is still here/).waitFor();
    assert.equal(await question.inputValue(), 'Local draft for the canary', 'conflict does not throw away the draft');
    await shot('conflict');
    await by('knowledge-cancel').click();
    await by('knowledge-edit').click();
    await question.waitFor();
    assert.equal(await question.inputValue(), 'Canary review before promotion', 'Cancel and Edit obtains the newer revision');
    await question.fill('How do we verify the canary before rollout?');
    await by('knowledge-save').click();
    await reader.getByRole('heading', { name: 'How do we verify the canary before rollout?' }).waitFor();

    await by('knowledge-actions').click();
    await by('knowledge-copy-link').click();
    await reader.getByText('Link copied.').waitFor();
    const link = await page.evaluate(() => navigator.clipboard.readText());
    assert.ok(link.endsWith('#/knowledge?topic=ktop_canary'));
    await by('knowledge-actions').click();
    await by('knowledge-toggle-pin-ktop_canary').click();
    await by('knowledge-actions').click();
    await reader.getByRole('menuitem', { name: 'Pin', exact: true }).waitFor();
    await page.keyboard.press('Escape');
    if (!mobile) {
      await by('knowledge-show-archived').click();
      await by('knowledge-open-ktop_legacy').waitFor();
      await by('knowledge-show-archived').click();
      assert.equal(await by('knowledge-open-ktop_legacy').count(), 0);
    }
    await by('knowledge-actions').click();
    await by('knowledge-archive-ktop_canary').click();
    await by('knowledge-unarchive-ktop_canary').waitFor();
    if (mobile) {
      await by('knowledge-back').click();
      await by('knowledge-open-ktop_canary').waitFor();
      await by('knowledge-open-ktop_canary').click();
      await by('knowledge-unarchive-ktop_canary').waitFor();
    }
    await shot('archived');
    await by('knowledge-unarchive-ktop_canary').click();
    await by('knowledge-edit').waitFor();
    if (mobile) await by('knowledge-back').click();
    await by('knowledge-new').click();
    await by('knowledge-question').fill('How do we check version changes?');
    await by('knowledge-add-section').click();
    await by('knowledge-section-title-0').fill('Answer');
    await by('knowledge-section-answer-0').fill('- Compare the release notes.');
    await by('knowledge-save').click();
    await reader.getByRole('heading', { name: 'How do we check version changes?' }).waitFor();
    assert.deepEqual(await page.evaluate(() => window.knowledgeFixture.actions), ['replace', 'metadata', 'metadata', 'pin', 'archive', 'unarchive', 'create']);

    await page.evaluate(() => window.knowledgeFixture.lock());
    await by('knowledge-page').getByText('Unlock the vault to view or edit knowledge topics.').waitFor();
    assert.doesNotMatch(await by('knowledge-page').innerText(), /version changes|release notes/);
    assert.deepEqual(errors, []);
    await page.close();
    console.log(`PASS ${width}x${height} project/sidebar routes, filtering, reader, source marks, citation preservation, ambiguity, conflict recovery, pin, deep link, archive, unarchive, create and lock`);
  }
  console.log(`Screenshots in ${evidence}`);
} catch (error) {
  for (const context of browser?.contexts() || []) for (const page of context.pages()) {
    console.error((await page.locator('body').innerText().catch(() => '')).slice(0, 1500));
  }
  throw error;
} finally {
  await browser?.close();
  await server.close();
}

// The six collection pages (Apps, Actions, Projects, Knowledge, Issues, Task chains)
// share CollectionPage and keep their card logic in small pure helpers. These tests
// cover the helpers and the shared frame's debug IDs.
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  CollectionCard,
  CollectionCardTitle,
  CollectionGrid,
  CollectionPage,
  CollectionTile,
} from '../src/ui/components/ui/composites/CollectionPage.tsx';
import { chainProgress } from '../src/ui/components/taskchain/ChainCard.tsx';
import { chainMatchesTab, sortChains } from '../src/ui/components/taskchain/TaskChainsPage.tsx';
import { repoShortName } from '../src/ui/components/projects/ProjectCard.tsx';
import { actionWhen } from '../src/ui/components/actions/ActionCard.tsx';
import { appMatchesTab } from '../src/ui/components/apps/AppsListPage.tsx';
import { issueActorName, issueTargetName } from '../src/ui/components/issues/issueNames.ts';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (rel: string) => fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8');

test('CollectionPage renders the heading, tabs and icon actions with derived debug IDs', () => {
  const html = renderToStaticMarkup(
    React.createElement(CollectionPage, {
      title: 'Projects',
      debugIdPrefix: 'project',
      tabs: [{ value: 'active', label: 'Active' }, { value: 'archived', label: 'Archived', debugId: 'project-tab-archived' }],
      activeTab: 'active',
      onTabChange: () => {},
      onSearchChange: () => {},
      filters: React.createElement('span', null, 'filters'),
      activeFilterCount: 1,
      view: 'grid',
      onViewChange: () => {},
      addLabel: 'New project',
      onAdd: () => {},
    }, React.createElement(CollectionGrid, { columns: 'md', label: 'Projects', 'data-debug-id': 'project-rows' },
      React.createElement(CollectionCard, { href: '#/projects/p1', 'data-debug-id': 'project-row-p1' },
        React.createElement(CollectionCardTitle, null, 'heimdall')))),
  );
  assert.match(html, /<h1[^>]*>Projects<\/h1>/);
  for (const id of ['project-toolbar', 'project-tab-active', 'project-tab-archived', 'project-search-toggle', 'project-filter-toggle', 'project-view-toggle', 'project-add', 'project-rows', 'project-row-p1']) {
    assert.match(html, new RegExp(`data-debug-id="${id}"`), id);
  }
  assert.match(html, /aria-label="New project"/);
  assert.match(html, /href="#\/projects\/p1"/, 'the card title is a real link for keyboard and new-tab use');
});

test('CollectionTile is hidden from assistive tech so the title is announced once', () => {
  const html = renderToStaticMarkup(React.createElement(CollectionTile, null, 'Question'));
  assert.match(html, /aria-hidden="true"/);
});

test('chain progress counts tickets by state and names the open ones', () => {
  const p = chainProgress({ taskCountsByState: { done: 3, in_review: 1, in_progress: 1, ready: 1, cancelled: 2 }, taskCount: 6, completedTaskCount: 3 });
  assert.equal(p.done, 3);
  assert.equal(p.total, 6);
  assert.deepEqual(p.segments.map((s) => s.state), ['done', 'in_review', 'in_progress', 'ready']);
  assert.equal(p.breakdown, '1 in review · 1 in progress · 1 ready');
  const fallback = chainProgress({ taskCountsByState: undefined, taskCount: 4, completedTaskCount: 1 });
  assert.equal(fallback.done, 1);
  assert.equal(fallback.total, 4);
  assert.equal(fallback.breakdown, '');
  assert.equal(chainProgress({ taskCountsByState: {}, taskCount: 0, completedTaskCount: 0 }).total, 0);
});

test('chain tabs: Needs you is any non-archived chain with tickets waiting; pinned chains sort first', () => {
  const chain = (status: string, userValidationCount = 0) => ({ status, userValidationCount });
  assert.equal(chainMatchesTab(chain('active', 2), 'needs-you'), true);
  assert.equal(chainMatchesTab(chain('completed', 1), 'needs-you'), true);
  assert.equal(chainMatchesTab(chain('archived', 1), 'needs-you'), false);
  assert.equal(chainMatchesTab(chain('active'), 'needs-you'), false);
  assert.equal(chainMatchesTab(chain('archived'), 'all'), true);
  assert.equal(chainMatchesTab(chain('completed'), 'active'), false);
  const rows: any[] = [
    { chainId: 'old', isPinned: false, updatedAt: '2026-12-01T00:00:00Z' },
    { chainId: 'new', isPinned: false, updatedAt: '2026-12-09T00:00:00Z' },
    { chainId: 'pin', isPinned: true, updatedAt: '2026-11-01T00:00:00Z' },
  ];
  assert.deepEqual(sortChains(rows).map((c) => c.chainId), ['pin', 'new', 'old']);
});

test('project cards shorten repository URLs in every common form', () => {
  assert.equal(repoShortName('https://github.com/acme/heimdall.git'), 'github.com/acme/heimdall');
  assert.equal(repoShortName('git@github.com:acme/recipe-box.git'), 'github.com/acme/recipe-box');
  assert.equal(repoShortName('ssh://git@gitlab.com/acme/x/'), 'gitlab.com/acme/x');
  assert.equal(repoShortName(''), '');
});

test('action cards say when the action next sends', () => {
  const base: any = { id: 'a', enabled: true, min_interval_s: 0, triggers: [] };
  assert.equal(actionWhen({ ...base, enabled: false }), 'Off');
  assert.equal(actionWhen(base), 'Runs when you run it');
  assert.match(actionWhen({ ...base, triggers: [{ kind: 'schedule', next_fire_at: new Date(Date.now() + 3600_000).toISOString() }] }), /^Next /);
  assert.equal(actionWhen({ ...base, min_interval_s: 300, triggers: [{ kind: 'event', delay_s: 30 }] }), 'waits 30s, at most every 5 min');
  assert.equal(actionWhen({ ...base, triggers: [{ kind: 'event' }] }), 'On every match');
});

test('app tabs split running, stopped, failed and scripts', () => {
  const app = (status: string | null): any => ({ envs: [{ name: 'prod', run: status ? { status } : null }] });
  assert.equal(appMatchesTab(app('running'), false, 'running'), true);
  assert.equal(appMatchesTab(app('failed'), false, 'failed'), true);
  assert.equal(appMatchesTab(app('failed'), false, 'stopped'), false);
  assert.equal(appMatchesTab(app(null), false, 'stopped'), true);
  assert.equal(appMatchesTab(app('running'), true, 'running'), false, 'a scripts package is only under Scripts');
  assert.equal(appMatchesTab(app(null), true, 'scripts'), true);
  assert.equal(appMatchesTab(app('running'), false, ''), true);
});

test('the collection pages are built on CollectionPage and the replaced list pieces are gone', () => {
  for (const rel of [
    'src/ui/components/apps/AppsListPage.tsx',
    'src/ui/components/actions/ActionListPage.tsx',
    'src/ui/components/projects/ProjectListPage.tsx',
    'src/ui/components/projects/KnowledgePage.tsx',
    'src/ui/components/issues/IssueListPage.tsx',
    'src/ui/components/taskchain/TaskChainsPage.tsx',
    'src/ui/components/memory/MemoryListPage.tsx',
  ]) {
    const src = read(rel);
    assert.match(src, /<CollectionPage\b/, `${rel} uses CollectionPage`);
    assert.doesNotMatch(src, /ResourceContainer|ResourceSearchFilter|BulkActionBar/, `${rel} no longer uses the master/detail list`);
  }
  for (const rel of ['src/ui/components/issues/IssueRow.tsx', 'src/ui/components/actions/ActionRow.tsx', 'src/ui/components/projects/ProjectRow.tsx', 'src/ui/components/memory/MemoryRow.tsx']) {
    assert.equal(fs.existsSync(path.join(REPO_ROOT, rel)), false, `${rel} is deleted`);
  }
});

test('issue cards name the reporter and the scope target, falling back to the raw id', () => {
  const entry = (rows: [string, string][]) => ({ options: [], loading: false, failed: false, retry: () => {}, byId: new Map(rows) });
  const catalog: any = {
    agentIds: entry([['agt_1', 'Reviewer']]),
    projectIds: entry([['proj_1', 'Heimdall']]),
    bridgeIds: entry([['brg_1', 'Laptop']]),
    templateIds: entry([]),
  };
  assert.equal(issueTargetName('project', 'proj_1', catalog), 'Heimdall');
  assert.equal(issueTargetName('bridge_id', 'brg_1', catalog), 'Laptop');
  assert.equal(issueTargetName('agent_id', 'agt_1', catalog), 'Reviewer');
  assert.equal(issueTargetName('project', 'proj_gone', catalog), 'proj_gone');
  assert.equal(issueTargetName('global', '', catalog), '');

  assert.equal(issueActorName('agt_1', catalog), 'Reviewer');
  assert.equal(issueActorName('inst_9', catalog, { agent_id: 'agt_1' }), 'Reviewer');
  assert.equal(issueActorName('inst_9', catalog, { agent_id: 'agt_x', display_name: 'Worker 2' }), 'Worker 2');
  assert.equal(issueActorName('inst_9', catalog), 'inst_9');
  assert.equal(issueActorName('tanmay', catalog), 'tanmay');
});

test('the collection tab strip scrolls sideways without a scroll bar', () => {
  const tsx = read('src/ui/components/ui/composites/CollectionPage.tsx');
  const css = read('src/ui/components/ui/composites/CollectionPage.css');
  assert.match(tsx, /className="ui-collection-tabs /);
  assert.match(css, /\.ui-collection-tabs \{[^}]*overflow-x: auto;[^}]*overflow-y: hidden;[^}]*scrollbar-width: none;/);
  assert.match(css, /\.ui-collection-tabs::-webkit-scrollbar \{\s*display: none;\s*\}/);
});

test('the route scroller reserves the scroll bar gutter so switching tabs does not shift the page', () => {
  const shell = read('src/ui/components/shell/AppShell.tsx');
  assert.match(shell, /'min-w-0 min-h-0 flex-1 overflow-auto overflow-x-hidden bg-canvas \[scrollbar-gutter:stable\]'/);
});

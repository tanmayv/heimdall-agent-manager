/**
 * SkillDetailPage — `/skills/:slug` (docs/plans/skills-catalog-and-usage.md §6.3).
 * Replaces the read-only SkillViewerPage that the command palette opened.
 * ------------------------------------------------------------------
 * Overview, Installs, Usage and Revisions tabs. Built-in and memory skills are
 * read-only here: no Edit, Install or Archive, and only the Overview and Usage tabs;
 * an active memory skill offers "Convert to added skill" (§2.6, ticket T9). Sealed
 * fields decrypt through `useDecryptedText` and mask while the vault is locked. The
 * Installs tab lists per-bridge delivery with the "bridge needs an update" and "not
 * delivered" flags (§4.3).
 */
import React from 'react';
import {
  Alert,
  Badge,
  Button,
  EmptyState,
  Icon,
  Modal,
  ModalBody,
  ModalFooter,
  PageShell,
  Select,
  StatusPill,
  Tabs,
  Text,
  Toast,
  Toggle,
  useMemoryScopeCatalog,
  useViewport,
} from '@ui';
import { useSelector } from 'react-redux';
import Markdown from '../Markdown';
import { DecryptedMarkdown, useDecryptedText } from '../vault/VaultText';
import { apiErrorText } from '../../api/cookieFetch';
import {
  useDeleteSkillInstallMutation,
  useGetSkillQuery,
  useLazyGetSkillQuery,
  useListSkillRevisionsQuery,
  useListSkillsQuery,
  usePutSkillInstallMutation,
  useSetSkillArchivedMutation,
  useUpdateSkillMutation,
} from '../../api/endpoints/skills';
import type { SkillDetail, SkillInstall, SkillRevisionSummary } from '../../api/skillCatalog';
import { selectActiveVaultKey, selectIsVaultUnlocked } from '../../store/vaultSlice';
import { getRouteSearch } from '../../utils/appLocation';
import { maskVaultArmored } from '../../utils/vaultContent';
import { SKILL_VAULT_LOCKED_MESSAGE, decryptSkillRecord, parseSkillFiles } from '../../utils/vaultSkills';
import { SkillConvertDialog } from './SkillConvertDialog';
import { SkillInstallDialog } from './SkillInstallDialog';
import { SkillUsageTab } from './SkillUsageTab';
import { deliveryViews } from './skillUsage';
import {
  SKILL_DETAIL_TABS,
  detailTabsFor,
  formatSkillDate,
  installSummarySentence,
  isMemorySkill,
  isSkillReadOnly,
  memoryHrefForSkill,
  navigateTo,
  scopeNamerFor,
  scopePhrase,
  skillDetailHref,
  skillEditHref,
  skillListHref,
  skillSourceLabel,
  type ScopeNamer,
  type SkillDetailTab,
} from './skillModel';

type ToastEntry = { id: string; tone: 'success' | 'danger' | 'info'; title: string; message?: string };

function initialTab(): SkillDetailTab {
  const tab = new URLSearchParams(getRouteSearch().replace(/^\?/, '')).get('tab') || '';
  return (SKILL_DETAIL_TABS.some((entry) => entry.value === tab) ? tab : 'overview') as SkillDetailTab;
}

/* ------------------------------------------------------------------ *
 * Overview
 * ------------------------------------------------------------------ */

function SkillFilesList({ files }: { files: string }) {
  const decrypted = useDecryptedText(files);
  const list = parseSkillFiles(decrypted.isLocked ? files : decrypted.text);
  const [open, setOpen] = React.useState('');
  if (list === null) {
    return <Text role="body-sm" tone="muted" data-debug-id="skill-files-locked">Extra files are sealed. Unlock the vault to see them.</Text>;
  }
  if (list.length === 0) {
    return <Text role="body-sm" tone="muted" data-debug-id="skill-files-empty">No extra files.</Text>;
  }
  return (
    <ul className="m-0 flex list-none flex-col gap-2 p-0" data-debug-id="skill-files">
      {list.map((file) => (
        <li key={file.path} className="rounded-[var(--radius-md)] border border-subtle bg-surface">
          <button
            type="button"
            className="flex w-full items-center justify-between gap-2 px-3 py-2 text-left focus-visible:shadow-focus focus-visible:outline-none"
            aria-expanded={open === file.path}
            data-debug-id={`skill-file-toggle-${file.path}`}
            onClick={() => setOpen(open === file.path ? '' : file.path)}
          >
            <Text role="code" truncate>{file.path}</Text>
            <Icon name={open === file.path ? 'chevron-up' : 'chevron-down'} size="sm" aria-hidden="true" />
          </button>
          {open === file.path ? (
            <pre className="m-0 max-h-96 overflow-auto border-t border-subtle px-3 py-2 text-code font-mono" data-debug-id={`skill-file-content-${file.path}`}>{file.content}</pre>
          ) : null}
        </li>
      ))}
    </ul>
  );
}

function SkillOverview({ skill, onConvert }: { skill: SkillDetail; onConvert?: () => void }) {
  const description = useDecryptedText(skill.description);
  if (skill.source === 'builtin') {
    return (
      <div className="flex flex-col gap-4">
        <Alert tone="info" title="Ships with Heimdall" data-debug-id="skill-builtin-note">
          Every agent receives this skill. It cannot be edited, installed or turned off.
        </Alert>
        <div className="rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
          {skill.content
            ? <Markdown source={skill.content} data-debug-id="skill-overview-markdown" />
            : <Text role="body-sm" tone="muted" data-debug-id="skill-overview-empty">No content for this skill.</Text>}
        </div>
      </div>
    );
  }
  const memory = isMemorySkill(skill);
  return (
    <div className="flex flex-col gap-4">
      {memory ? (
        <Alert tone="info" title="Managed on the Memory page" data-debug-id="skill-memory-note">
          <div className="flex flex-col items-start gap-2">
            <span>
              {skill.status === 'archived'
                ? 'This skill came from a memory that is now archived. No agent receives it.'
                : 'This skill comes from an approved memory. Edit it and choose who gets it from the memory, or convert it to an added skill to install it, keep revisions and pin versions.'}
            </span>
            <div className="flex flex-wrap gap-2">
              <Button size="sm" variant="secondary" data-debug-id="skill-memory-open" onClick={() => navigateTo(memoryHrefForSkill(skill))}>Open memory</Button>
              {onConvert && skill.status !== 'archived' ? (
                <Button size="sm" variant="primary" data-debug-id="skill-memory-convert" onClick={onConvert}>Convert to added skill</Button>
              ) : null}
            </div>
          </div>
        </Alert>
      ) : null}
      {description.text.trim() ? <Text role="body" tone="muted" data-debug-id="skill-overview-description">{description.text}</Text> : null}
      <section className="rounded-[var(--radius-lg)] border border-subtle bg-surface p-4" aria-label="SKILL.md">
        <DecryptedMarkdown source={skill.body} data-debug-id="skill-overview-markdown" />
      </section>
      {!memory ? (
        <section className="flex flex-col gap-2" aria-label="Extra files">
          <Text as="div" role="title">Extra files</Text>
          <SkillFilesList files={skill.files} />
        </section>
      ) : null}
    </div>
  );
}

/* ------------------------------------------------------------------ *
 * Installs
 * ------------------------------------------------------------------ */

function InstallRow({ install, currentRevision, nameOf, onError }: {
  install: SkillInstall;
  currentRevision: number;
  nameOf: ScopeNamer;
  onError: (message: string) => void;
}) {
  const [putInstall, putState] = usePutSkillInstallMutation();
  const [deleteInstall, deleteState] = useDeleteSkillInstallMutation();
  const busy = putState.isLoading || deleteState.isLoading;
  const label = scopePhrase(install.scope_kind, install.scope_id, nameOf);
  const id = install.install_id;

  async function update(patch: Partial<Pick<SkillInstall, 'enabled' | 'pinned_revision'>>) {
    try {
      await putInstall({
        slug: install.slug,
        scope_kind: install.scope_kind,
        scope_id: install.scope_id,
        enabled: patch.enabled ?? install.enabled,
        pinned_revision: patch.pinned_revision ?? install.pinned_revision,
      }).unwrap();
    } catch (err) {
      onError(apiErrorText(err, "Couldn't change this install."));
    }
  }

  const pinOptions = [{ value: '0', label: 'Follow the latest revision' }];
  for (let r = currentRevision; r >= 1; r -= 1) pinOptions.push({ value: String(r), label: `Stay on revision ${r}` });

  return (
    <li className="flex flex-wrap items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface px-3 py-2" data-debug-id={`skill-install-row-${id}`}>
      <span className="min-w-0 flex-1">
        <Text as="div" role="body">{label.charAt(0).toUpperCase() + label.slice(1)}</Text>
        <Text as="div" role="caption" tone="muted">{install.enabled ? 'Enabled' : 'Turned off (exception)'}</Text>
      </span>
      <Toggle
        checked={install.enabled}
        onChange={(next) => void update({ enabled: next })}
        disabled={busy}
        aria-label={`Enabled for ${label}`}
        mobileTouchTarget
        data-debug-id={`skill-install-enabled-${id}`}
      />
      <Select
        value={String(install.pinned_revision)}
        onChange={(next) => void update({ pinned_revision: Number(next) || 0 })}
        options={pinOptions}
        size="sm"
        disabled={busy}
        aria-label={`Revision for ${label}`}
        data-debug-id={`skill-install-pin-${id}`}
      />
      <Button
        size="sm"
        variant="ghost"
        disabled={busy}
        data-debug-id={`skill-install-remove-${id}`}
        onClick={async () => {
          try {
            await deleteInstall({ installId: id, slug: install.slug }).unwrap();
          } catch (err) {
            onError(apiErrorText(err, "Couldn't remove this install."));
          }
        }}
      >
        Remove
      </Button>
    </li>
  );
}

function SkillInstalls({ skill, nameOf, onInstall }: { skill: SkillDetail; nameOf: ScopeNamer; onInstall: () => void }) {
  const [error, setError] = React.useState('');
  const archived = skill.status === 'archived';
  return (
    <div className="flex flex-col gap-4" data-debug-id="skill-installs">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Text role="body" data-debug-id="skill-install-summary">
          {archived ? 'Archived. No agent receives this skill until it is restored.' : installSummarySentence(skill.installs, nameOf)}
        </Text>
        <Button variant="primary" size="sm" leading={<Icon name="plus" size="sm" />} data-debug-id="skill-installs-add" onClick={onInstall}>
          Install
        </Button>
      </div>
      {error ? <Alert tone="danger" title="That didn't change" data-debug-id="skill-installs-error">{error}</Alert> : null}
      {skill.installs.length ? (
        <ul className="m-0 flex list-none flex-col gap-2 p-0">
          {skill.installs.map((install) => (
            <InstallRow key={install.install_id} install={install} currentRevision={skill.current_revision} nameOf={nameOf} onError={setError} />
          ))}
        </ul>
      ) : (
        <EmptyState
          data-debug-id="skill-installs-empty"
          icon="zap"
          title="Not installed"
          description="Choose all agents, a project, a role template or one agent."
        />
      )}
      <SkillDeliveries skill={skill} />
    </div>
  );
}

const DELIVERY_TONE = { needs_update: 'warning', not_delivered: 'danger', delivered: 'success', waiting: 'neutral' } as const;
const DELIVERY_LABEL = { needs_update: 'Needs an update', not_delivered: 'Not delivered', delivered: 'Delivered', waiting: 'Waiting' } as const;

/** Per-bridge delivery as the bridges last reported it (§4.3). */
function SkillDeliveries({ skill }: { skill: SkillDetail }) {
  const views = deliveryViews(skill.deliveries, skill.installs);
  return (
    <section className="flex flex-col gap-2" aria-label="Delivery by bridge" data-debug-id="skill-deliveries">
      <Text as="div" role="title">Delivery by bridge</Text>
      {views.length === 0 ? (
        <Text role="body-sm" tone="muted" data-debug-id="skill-deliveries-empty">
          No bridge has reported this skill yet. Bridges report what they delivered when an agent launches or syncs.
        </Text>
      ) : (
        <ul className="m-0 flex list-none flex-col gap-2 p-0">
          {views.map((view) => (
            <li key={view.bridgeId} className="flex flex-wrap items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface px-3 py-2" data-debug-id={`skill-delivery-${view.bridgeId}`}>
              <span className="min-w-0 flex-1">
                <Text as="div" role="body">{view.name}</Text>
                <Text as="div" role="caption" tone="muted">{view.text}</Text>
              </span>
              <StatusPill tone={DELIVERY_TONE[view.flag]} data-debug-id={`skill-delivery-flag-${view.bridgeId}`}>{DELIVERY_LABEL[view.flag]}</StatusPill>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

/* ------------------------------------------------------------------ *
 * Revisions
 * ------------------------------------------------------------------ */

function RevisionViewer({ slug, revision, onClose }: { slug: string; revision: number; onClose: () => void }) {
  const query = useGetSkillQuery({ slug, revision });
  return (
    <Modal open onOpenChange={(next) => { if (!next) onClose(); }} title={`Revision ${revision}`} size="lg" data-debug-id="skill-revision-modal">
      <ModalBody>
        {query.isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
        {query.isError ? <Alert tone="danger" title="Couldn't load this revision">{apiErrorText(query.error)}</Alert> : null}
        {query.data ? <DecryptedMarkdown source={query.data.body} data-debug-id="skill-revision-markdown" /> : null}
      </ModalBody>
      <ModalFooter>
        <Button variant="secondary" data-debug-id="skill-revision-close" onClick={onClose}>Close</Button>
      </ModalFooter>
    </Modal>
  );
}

function SkillRevisions({ skill, onRestored }: { skill: SkillDetail; onRestored: (revision: number) => void }) {
  const query = useListSkillRevisionsQuery({ slug: skill.slug });
  const [viewing, setViewing] = React.useState(0);
  const [restoring, setRestoring] = React.useState(0);
  const [error, setError] = React.useState('');
  const unlocked = useSelector(selectIsVaultUnlocked);
  const activeKey = useSelector(selectActiveVaultKey);
  const [updateSkill] = useUpdateSkillMutation();
  const [fetchRevision] = useLazyGetSkillQuery();

  async function restore(row: SkillRevisionSummary) {
    setError('');
    if (!unlocked || !activeKey) {
      setError(SKILL_VAULT_LOCKED_MESSAGE);
      return;
    }
    setRestoring(row.revision);
    try {
      const old = await fetchRevision({ slug: skill.slug, revision: row.revision }).unwrap();
      const plain = await decryptSkillRecord(old, activeKey);
      const files = parseSkillFiles(plain.files);
      if (files === null) throw new Error('This revision is sealed with a key this device does not hold.');
      await updateSkill({
        slug: skill.slug,
        expectedRevision: skill.current_revision,
        title: plain.title,
        description: plain.description,
        body: plain.body,
        files,
      }).unwrap();
      onRestored(row.revision);
    } catch (err) {
      setError(apiErrorText(err, "Couldn't restore this revision."));
    } finally {
      setRestoring(0);
    }
  }

  if (query.isLoading) return <Text role="body-sm" tone="muted" data-debug-id="skill-revisions-loading">Loading revisions…</Text>;
  if (query.isError) return <Alert tone="danger" title="Couldn't load revisions" data-debug-id="skill-revisions-error">{apiErrorText(query.error)}</Alert>;
  const rows = query.data || [];
  return (
    <div className="flex flex-col gap-3" data-debug-id="skill-revisions">
      {error ? <Alert tone="danger" title="Not restored" data-debug-id="skill-revision-restore-error">{error}</Alert> : null}
      <ul className="m-0 flex list-none flex-col gap-2 p-0">
        {rows.map((row) => (
          <li key={row.revision} className="flex flex-wrap items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface px-3 py-2" data-debug-id={`skill-revision-row-${row.revision}`}>
            <span className="min-w-0 flex-1">
              <Text as="div" role="body">
                Revision {row.revision}
                {row.revision === skill.current_revision ? <span className="ml-2"><StatusPill tone="success">Current</StatusPill></span> : null}
              </Text>
              <Text as="div" role="caption" tone="muted">{formatSkillDate(row.created_at)}</Text>
            </span>
            <Button size="sm" variant="ghost" data-debug-id={`skill-revision-view-${row.revision}`} onClick={() => setViewing(row.revision)}>View</Button>
            {row.revision !== skill.current_revision ? (
              <Button
                size="sm"
                variant="secondary"
                loading={restoring === row.revision}
                disabled={Boolean(restoring)}
                data-debug-id={`skill-revision-restore-${row.revision}`}
                onClick={() => void restore(row)}
              >
                Restore as new revision
              </Button>
            ) : null}
          </li>
        ))}
      </ul>
      {viewing ? <RevisionViewer slug={skill.slug} revision={viewing} onClose={() => setViewing(0)} /> : null}
    </div>
  );
}

/* ------------------------------------------------------------------ *
 * The page
 * ------------------------------------------------------------------ */

export default function SkillDetailPage({ slug }: { slug: string }) {
  const viewport = useViewport();
  const catalog = useMemoryScopeCatalog();
  const nameOf = React.useMemo(() => scopeNamerFor(catalog), [catalog]);
  const query = useGetSkillQuery({ slug }, { skip: !slug });
  const skill = query.data;
  const [tab, setTab] = React.useState<SkillDetailTab>(initialTab);
  const [installOpen, setInstallOpen] = React.useState(false);
  const [convertOpen, setConvertOpen] = React.useState(false);
  const [confirmArchive, setConfirmArchive] = React.useState(false);
  // Slugs already taken (any source), for the conversion dialog's name check.
  const listQuery = useListSkillsQuery(undefined, { skip: !convertOpen });
  const takenSlugs = React.useMemo(() => new Set((listQuery.data || []).map((row) => row.slug)), [listQuery.data]);
  const builtinSlugs = React.useMemo(() => new Set((listQuery.data || []).filter((row) => row.source === 'builtin').map((row) => row.slug)), [listQuery.data]);
  const [setArchived, archiveState] = useSetSkillArchivedMutation();
  const [toasts, setToasts] = React.useState<ToastEntry[]>([]);
  const decryptedTitle = maskVaultArmored(useDecryptedText(skill?.title || '').text).trim();
  const title = decryptedTitle || slug;

  const pushToast = React.useCallback((entry: Omit<ToastEntry, 'id'>) => {
    setToasts((prev) => [...prev.slice(-2), { ...entry, id: `skill-toast-${Date.now()}-${Math.random().toString(36).slice(2, 6)}` }]);
  }, []);

  const changeTab = (next: string) => {
    const value = next as SkillDetailTab;
    setTab(value);
    window.history.replaceState(window.history.state, '', skillDetailHref(slug, value));
  };

  const crumbs = [{ label: 'Skills', href: skillListHref() }, { label: title }];

  if (query.isLoading) {
    return <PageShell rhythm="banded" title={slug} breadcrumbs={crumbs} loading />;
  }
  if (query.isError || !skill) {
    return (
      <PageShell rhythm="banded" title="Skill" breadcrumbs={[{ label: 'Skills', href: skillListHref() }, { label: 'Not found' }]}>
        <EmptyState
          data-debug-id="skill-detail-missing"
          icon="search"
          title="That skill doesn't exist"
          description={query.isError ? apiErrorText(query.error) : undefined}
          action={<Button variant="secondary" data-debug-id="skill-detail-back-list" onClick={() => navigateTo(skillListHref())}>Back to Skills</Button>}
        />
      </PageShell>
    );
  }

  const readOnly = isSkillReadOnly(skill);
  const archived = skill.status === 'archived';
  const tabs = detailTabsFor(skill);
  const activeTab = tabs.some((entry) => entry.value === tab) ? tab : 'overview';
  const onConvert = isMemorySkill(skill) && !archived ? () => setConvertOpen(true) : undefined;

  const actions = readOnly ? null : (
    <div className="flex flex-wrap items-center gap-2" data-debug-id="skill-detail-actions">
      <Button variant="secondary" size="sm" leading={<Icon name="pencil" size="sm" />} data-debug-id="skill-view-edit" onClick={() => navigateTo(skillEditHref(slug))}>Edit</Button>
      {!archived ? (
        <Button variant="secondary" size="sm" leading={<Icon name="plus" size="sm" />} data-debug-id="skill-view-install" onClick={() => setInstallOpen(true)}>Install</Button>
      ) : null}
      {archived ? (
        <Button
          variant="secondary"
          size="sm"
          loading={archiveState.isLoading}
          data-debug-id="skill-view-restore"
          onClick={async () => {
            try {
              await setArchived({ slug, archived: false }).unwrap();
              pushToast({ tone: 'success', title: 'Skill restored', message: 'Its installs apply again.' });
            } catch (err) {
              pushToast({ tone: 'danger', title: "Couldn't restore this skill", message: apiErrorText(err) });
            }
          }}
        >
          Restore
        </Button>
      ) : (
        <Button variant="ghost" size="sm" data-debug-id="skill-view-archive" onClick={() => setConfirmArchive(true)}>Archive</Button>
      )}
    </div>
  );

  const meta = (
    <span className="flex flex-wrap items-center gap-2" data-debug-id="skill-detail-meta">
      <Text role="code">{skill.slug}</Text>
      <Badge>{skillSourceLabel(skill.source)}</Badge>
      {archived ? <StatusPill tone="neutral">Archived</StatusPill> : null}
      {skill.revision > 0 ? <Text role="caption" tone="muted">Revision {skill.revision}</Text> : null}
      {skill.updated_at ? <Text role="caption" tone="muted">Updated {formatSkillDate(skill.updated_at)}</Text> : null}
    </span>
  );

  return (
    <PageShell rhythm="banded" width="content" title={title} breadcrumbs={crumbs} description={meta} actions={actions}>
      <div className="min-w-0" data-debug-id="skill-detail-page">
        {viewport === 'mobile' ? (
          <a
            href={skillListHref()}
            data-debug-id="skill-detail-back"
            className="mb-2 inline-flex items-center gap-1 rounded-[var(--radius-sm)] focus-visible:shadow-focus focus-visible:outline-none"
          >
            <Icon name="arrow-left" size="sm" aria-hidden="true" />
            <Text as="span" role="body-sm" tone="muted">Skills</Text>
          </a>
        ) : null}

        {tabs.length > 1 ? (
          <Tabs value={activeTab} onChange={changeTab}>
            <Tabs.List label="Skill sections">
              {tabs.map((entry) => (
                <Tabs.Tab key={entry.value} value={entry.value} data-debug-id={`skill-detail-tab-${entry.value}`}>{entry.label}</Tabs.Tab>
              ))}
            </Tabs.List>
            <Tabs.Panel value="overview" className="pt-4"><SkillOverview skill={skill} onConvert={onConvert} /></Tabs.Panel>
            {!readOnly ? (
              <Tabs.Panel value="installs" className="pt-4">
                <SkillInstalls skill={skill} nameOf={nameOf} onInstall={() => setInstallOpen(true)} />
              </Tabs.Panel>
            ) : null}
            <Tabs.Panel value="usage" className="pt-4">
              {activeTab === 'usage' ? <SkillUsageTab skill={skill} nameOf={nameOf} /> : null}
            </Tabs.Panel>
            {!readOnly ? (
              <Tabs.Panel value="revisions" className="pt-4">
                <SkillRevisions
                  skill={skill}
                  onRestored={(revision) => pushToast({ tone: 'success', title: `Revision ${revision} restored`, message: `Saved as revision ${skill.current_revision + 1}.` })}
                />
              </Tabs.Panel>
            ) : null}
          </Tabs>
        ) : (
          <SkillOverview skill={skill} onConvert={onConvert} />
        )}
      </div>

      {!readOnly ? (
        <SkillInstallDialog
          open={installOpen}
          slug={slug}
          currentRevision={skill.current_revision}
          catalog={catalog}
          onClose={() => setInstallOpen(false)}
          onInstalled={(message) => pushToast({ tone: 'success', title: message })}
        />
      ) : null}

      {onConvert ? (
        <SkillConvertDialog
          open={convertOpen}
          skill={skill}
          catalog={catalog}
          nameOf={nameOf}
          takenSlugs={takenSlugs}
          builtinSlugs={builtinSlugs}
          onClose={() => setConvertOpen(false)}
          onConverted={(detail) => {
            setConvertOpen(false);
            navigateTo(skillDetailHref(detail.slug, 'installs'));
          }}
        />
      ) : null}

      {confirmArchive ? (
        <Modal open onOpenChange={(next) => { if (!next) setConfirmArchive(false); }} title="Archive this skill?" size="sm" data-debug-id="skill-archive-modal">
          <ModalBody>
            <Text role="body">
              Archive “{title}”? No agent receives it while it is archived. Its installs, revisions and history are kept, and you can restore it from the Archived tab.
            </Text>
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" data-debug-id="skill-archive-cancel" onClick={() => setConfirmArchive(false)}>Cancel</Button>
            <Button
              variant="danger"
              loading={archiveState.isLoading}
              data-debug-id="skill-archive-confirm"
              onClick={async () => {
                try {
                  await setArchived({ slug, archived: true }).unwrap();
                  setConfirmArchive(false);
                  pushToast({ tone: 'success', title: 'Skill archived' });
                } catch (err) {
                  setConfirmArchive(false);
                  pushToast({ tone: 'danger', title: "Couldn't archive this skill", message: apiErrorText(err) });
                }
              }}
            >
              Archive
            </Button>
          </ModalFooter>
        </Modal>
      ) : null}

      {toasts.length ? (
        <div className="pointer-events-none fixed inset-x-0 app-viewport-bottom z-toast flex flex-col items-center gap-2 p-4 sm:items-end">
          {toasts.map((entry) => (
            <div key={entry.id} className="pointer-events-auto" data-debug-id="skill-toast">
              <Toast tone={entry.tone} title={entry.title} duration={4000} onDismiss={() => setToasts((prev) => prev.filter((t) => t.id !== entry.id))}>
                {entry.message ? <span>{entry.message}</span> : null}
              </Toast>
            </div>
          ))}
        </div>
      ) : null}
    </PageShell>
  );
}

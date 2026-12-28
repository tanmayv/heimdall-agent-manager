import React, { useEffect, useMemo, useState } from 'react';
import { useSelector } from 'react-redux';
import { Alert, Button, ButtonLink, Checkbox, Text } from '@ui';
import { completeMcpConsent, fetchMcpConsent } from '../../api/endpoints/mcp';
import { currentDeviceIdentity, fetchVerifiedChain } from '../../services/deviceVault';
import { getKeyringSession, withKeyringBytes } from '../../utils/vaultKeyringSession';
import { getRouteSearch } from '../../utils/appLocation';
import { buildMcpConsent, type McpConsentRequest } from '../../utils/mcpConsent';
import { selectedMcpScopes } from '../../utils/mcpCapabilities';
import { mcpAccessScopes, mcpClientName, mcpConsentOffer } from '../../utils/mcpConsentAccess';
import { selectActiveTheme } from '../../store/themeSlice';
import { isPlanLimitError } from '../../utils/planLimit';
import { McpConsentAccess, type McpAccessChoice } from './McpConsentAccess';
import { McpConsentSupersede } from './McpConsentSupersede';
import darkLogo from '../../../../assets/brand/logos/ninjy-icon-dark-gold.png';
import lightLogo from '../../../../assets/brand/logos/ninjy-icon-light-gold.png';
import { MCP_PLAN_COPY, MCP_UPGRADE_HREF } from '../settings/McpConnections';

// Reading is the starting choice; nothing is granted until the user allows it.
const START: McpAccessChoice = { preset: 'read', levels: {}, claims: false };
const ALLOW_LABEL = { read: 'Allow reading', write: 'Allow reading and writing', custom: 'Allow selected access' } as const;

export default function McpConsentPage() {
  const ticket = new URLSearchParams(getRouteSearch()).get('request') || '';
  const [request, setRequest] = useState<McpConsentRequest | null>(null);
  const [hosted, setHosted] = useState(false);
  // Opt-in, off by default: revoke the listed same-client connections after this one works.
  const [supersede, setSupersede] = useState(false);
  const [access, setAccess] = useState<McpAccessChoice>(START);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  // Hobbyist gate: the hub refuses the consent page and its approval for a free account.
  const logo = useSelector(selectActiveTheme).appearance === 'light' ? lightLogo : darkLogo;
  const [planBlocked, setPlanBlocked] = useState(false);
  useEffect(() => {
    let active = true;
    setRequest(null); setAccess(START); setHosted(false); setSupersede(false); setError(''); setPlanBlocked(false);
    if (!ticket) { setError('This connector request is missing. Start the connection again.'); return; }
    fetchMcpConsent(ticket).then((r) => { if (active) setRequest(r); }).catch((e) => { if (!active) return; if (isPlanLimitError(e)) { setPlanBlocked(true); return; } setError('This request expired, or this browser is not an approved Ninjy device. Open Ninjy on an approved device and start the connection again.'); });
    return () => { active = false; };
  }, [ticket]);
  async function approve() {
    if (!request || busy) return;
    setBusy(true); setError('');
    let body: Awaited<ReturnType<typeof buildMcpConsent>> | undefined;
    try {
      const identity = currentDeviceIdentity();
      if (!identity || !getKeyringSession()) throw new Error('An approved unlocked Ninjy device is required');
      const { chain } = await fetchVerifiedChain();
      body = await buildMcpConsent(ticket, request, hosted ? 'hosted' : 'device', identity, chain, (run) => withKeyringBytes(run, chain), Date.now(), selectedMcpScopes(request.scope, mcpAccessScopes(mcpConsentOffer(request.scope), access.preset, access.levels, access.claims)));
      const others = request.others || [];
      if (supersede && others.length) body.revoke_others = others.map((o) => o.grant);
      const result = await completeMcpConsent(body);
      // The server returns the exact registered HTTPS callback with a one-use
      // code. Never save it to history/state or print it to an error message.
      if (!result.redirect.startsWith(`${request.redirect}${request.redirect.includes('?') ? '&' : '?'}code=`)) throw new Error('Connector callback did not match');
      window.location.replace(result.redirect);
    } catch (e) {
      if (isPlanLimitError(e)) { setPlanBlocked(true); setRequest(null); return; }
      setError('Connection was not completed. Check that this device is approved and unlocked, then start a fresh connector request.');
    } finally {
      if (body) { body.private_capability = ''; body.consent = ''; }
      setBusy(false);
    }
  }
  const offer = useMemo(() => request && mcpConsentOffer(request.scope), [request]);
  const optional = !!offer && (offer.canRead || offer.canWrite);
  const client = request && mcpClientName(request.redirect);
  return <main className="mx-auto max-w-xl space-y-6 p-4" data-debug-id="mcp-consent-page">
    <header className="space-y-3">
      <img src={logo} alt="Ninjy" className="h-10 w-10" />
      <Text as="h1" role="display">{client ? `Connect ${client.name} to Ninjy` : 'Connect to Ninjy'}</Text>
      {request && client && !planBlocked && <Text as="p" role="body" tone="muted" className="break-words"><Text as="span" role="body">{client.host}</Text> will act as <Text as="span" role="body">{request.owner}</Text>. It can never approve reviews.</Text>}
    </header>
    {planBlocked && <div className="space-y-3" data-debug-id="mcp-consent-plan">
      <Alert tone="info" title={MCP_PLAN_COPY.title}>Upgrade to connect Claude, ChatGPT or another AI client to your chains and tasks, then start the connection again from your AI client.</Alert>
      <ButtonLink variant="primary" href={MCP_UPGRADE_HREF} data-debug-id="mcp-consent-upgrade">Upgrade to Hobbyist</ButtonLink>
    </div>}
    {request && offer && client && !planBlocked && <>
      {optional
        ? <McpConsentAccess offer={offer} value={access} disabled={busy} onChange={setAccess} />
        : <Text as="p" role="body">It can read your chains and wait for changes. It asks for nothing else.</Text>}
      <div className="space-y-3">
        <Checkbox data-debug-id="mcp-consent-hosted" checked={hosted} onChange={setHosted} label="Allow hosted decryption for this connection" disabled={busy} />
        {hosted && <Alert tone="warning" title="The hosted service can read your results">The service will receive decryption access in memory and send readable results to your AI provider. This connection can work while your devices are offline, but it cannot search your earlier work. Disconnecting stops future access; it cannot erase data already shared.</Alert>}
      </div>
      <McpConsentSupersede others={request.others || []} clientName={client.name} checked={supersede} onChange={setSupersede} disabled={busy} />
      <div className="space-y-4">
        <div className="flex flex-wrap gap-2">
          <Button size="lg" variant="primary" data-debug-id="mcp-consent-approve" onClick={approve} loading={busy}>{optional ? ALLOW_LABEL[access.preset] : 'Allow connection'}</Button>
          <Button size="lg" data-debug-id="mcp-consent-cancel" variant="ghost" disabled={busy} onClick={() => window.location.replace('/#/settings/devices')}>Cancel</Button>
        </div>
        <Text as="p" role="body-sm" tone="muted">{hosted ? '' : 'Works while one of your bridges or browsers is online and unlocked. '}What it reads is sent to its provider. Disconnect any time in Settings → Devices → AI connections; that can’t take back what was already shared.</Text>
        <details>
          <summary className="cursor-pointer py-1 text-body-sm text-muted" data-debug-id="mcp-consent-details">Connection details</summary>
          <div className="space-y-2 pt-2">
            <Text as="p" role="body-sm" tone="muted">Returns to <Text as="span" role="code-sm" className="break-all">{request.redirect}</Text></Text>
            <Text as="p" role="body-sm" tone="muted">Connects to <Text as="span" role="code-sm" className="break-all">{request.resource}</Text></Text>
          </div>
        </details>
      </div>
    </>}
    {error && <Alert tone="danger" title="Connection unavailable">{error}</Alert>}
  </main>;
}

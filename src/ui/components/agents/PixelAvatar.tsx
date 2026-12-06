import { useMemo } from 'react';
import { useFetchAgentInstanceQuery } from '../../api/endpoints/agents';
import ProviderIcon from '../providers/ProviderIcon';
import { providerAvatar, spriteCells } from './pixelAvatars';

export type PixelAvatarState = 'working' | 'needs' | 'idle' | 'still';

/**
 * An agent's pixel critter for its provider (pixelAvatars.ts). `state` animates it:
 * working bobs with sparks, needs hops with a gold "!", idle dozes, still does not
 * move (lists). Every animation stops under reduced motion (styles.css).
 */
export function PixelAvatar({ provider, state = 'still', size = 32, label, logo = true }: {
  provider: string;
  state?: PixelAvatarState;
  size?: number;
  /** The provider's logo (Hub catalog icon) as a small badge at the bottom left. */
  logo?: boolean;
  /** Accessible name; decorative when absent. */
  label?: string;
}) {
  const avatar = providerAvatar(provider);
  const cells = useMemo(() => spriteCells(avatar.sprite, avatar), [avatar]);
  const motion = state === 'working' ? 'pixel-avatar-bob' : state === 'needs' ? 'pixel-avatar-hop' : '';
  return (
    <span className="pixel-avatar" role={label ? 'img' : undefined} aria-label={label} aria-hidden={label ? undefined : true}
      style={{ width: size, height: size }}>
      <svg className={motion} width={size} height={size} viewBox="0 0 12 12" shapeRendering="crispEdges">
        {cells.filter((c) => !c.eye).map((c) => <rect key={`${c.x}-${c.y}`} x={c.x} y={c.y} width="1" height="1" fill={c.fill} />)}
        <g className={state === 'still' ? undefined : 'pixel-avatar-blink'}>
          {cells.filter((c) => c.eye).map((c) => <rect key={`${c.x}-${c.y}`} x={c.x} y={c.y} width="1" height="1" fill={c.fill} />)}
        </g>
      </svg>
      {state === 'working' ? <span className="pixel-avatar-sparks">{[0, 1, 2].map((i) => <i key={i} style={{ background: avatar.accent, animationDelay: `${i * 0.25}s` }} />)}</span> : null}
      {state === 'needs' ? <span className="pixel-avatar-alert">!</span> : null}
      {state === 'idle' ? <span className="pixel-avatar-zz">z</span> : null}
      {logo && provider ? (
        <span className="pixel-avatar-logo" style={{ width: Math.max(12, Math.round(size * 0.42)), height: Math.max(12, Math.round(size * 0.42)) }}>
          <ProviderIcon provider={provider} size={Math.max(9, Math.round(size * 0.3))} fallback={null} />
        </span>
      ) : null}
    </span>
  );
}

/** The avatar for an agent instance: its provider comes from the (cached) instance record. */
export function InstancePixelAvatar({ instanceId, size = 32, state = 'still', label, logo = true }: {
  instanceId: string; size?: number; state?: PixelAvatarState; label?: string; logo?: boolean;
}) {
  const query = useFetchAgentInstanceQuery({ instanceId }, { skip: !instanceId });
  return <PixelAvatar provider={String(query.data?.instance?.provider || '')} size={size} state={state} label={label} logo={logo} />;
}

export default PixelAvatar;

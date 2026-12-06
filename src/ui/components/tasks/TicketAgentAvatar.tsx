import { Avatar, type Size } from '@ui';
import { InstancePixelAvatar, PixelAvatar, type PixelAvatarState } from '../agents/PixelAvatar';
import type { FleetSlotState } from './ticketModel';

/**
 * Who did something on a ticket. Agents show their provider's pixel critter
 * (components/agents/PixelAvatar.tsx), people and the Hub a plain letter tile;
 * no outline either way. A working agent bobs, a blocked one is marked, a stopped
 * one is dimmed; the state pill beside it always says the state in words.
 */
const AGENT_MOTION: Partial<Record<FleetSlotState, PixelAvatarState>> = {
  working: 'working', reviewing: 'working', coordinating: 'working', blocked: 'needs',
};
const SIZE_PX: Record<Size, number> = { sm: 32, md: 40, lg: 48 };

export interface TicketAgentAvatarProps {
  name: string;
  state?: FleetSlotState;
  size?: Size;
  className?: string;
  /** An agent instance: its critter follows the instance's provider. */
  instanceId?: string;
  /** An agent without an instance to look up (its provider is unknown). */
  agent?: boolean;
}

export function TicketAgentAvatar({ name, state = 'idle', size = 'sm', className = '', instanceId = '', agent = false }: TicketAgentAvatarProps) {
  const px = SIZE_PX[size];
  const motion = AGENT_MOTION[state] ?? 'still';
  return (
    <span data-agent-state={state} className={`inline-flex shrink-0 ${state === 'not_running' ? 'opacity-60 grayscale' : ''} ${className}`}>
      {instanceId ? <InstancePixelAvatar instanceId={instanceId} size={px} state={motion} label={name || 'Agent'} />
        : agent ? <PixelAvatar provider="" size={px} state={motion} label={name || 'Agent'} />
          : <Avatar name={name || 'Agent'} size={size} shape="rounded" className="!border-0" />}
    </span>
  );
}

export default TicketAgentAvatar;

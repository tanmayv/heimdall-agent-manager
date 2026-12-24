import { useEffect, useRef, useState } from 'react';
import { useSelector } from 'react-redux';
import { selectActiveVaultKey, selectIsVaultUnlocked } from '../../store/vaultSlice';
import { decryptList, getActiveVaultKey, isVaultArmored, maskVaultArmored } from '../../utils/vaultContent';

/**
 * The agent identity list with sealed `name` / `display_name` decrypted on this
 * device, for pickers and labels that need plain strings (an <option> cannot
 * hold a VaultText). Locked or undecryptable names are masked, never shown as
 * ciphertext.
 */
export function useDecryptedAgents<T extends { name?: string; display_name?: string }>(agents: readonly T[]): T[] {
  const unlocked = useSelector(selectIsVaultUnlocked);
  const activeKey = useSelector(selectActiveVaultKey) || getActiveVaultKey();
  const masked = (list: readonly T[] = agents) => list.map((a) => ({ ...a, name: a.name ? maskVaultArmored(a.name) : a.name, display_name: a.display_name ? maskVaultArmored(a.display_name) : a.display_name }));
  const [out, setOut] = useState<T[]>(masked);
  // Callers often pass a fresh array each render; re-decrypt only on change.
  const key = agents.map((a: any) => `${a.agent_id || a.id || ''}\u0000${a.name || ''}\u0000${a.display_name || ''}`).join('\u0001');
  const latest = useRef(agents);
  latest.current = agents;
  useEffect(() => {
    const agents = latest.current;
    let live = true;
    const sealed = agents.some((a) => isVaultArmored(String(a.name || '')) || isVaultArmored(String(a.display_name || '')));
    if (!sealed || !unlocked || !activeKey) {
      setOut(masked(agents));
      return () => { live = false; };
    }
    decryptList([...agents], ['name', 'display_name'] as (keyof T)[], activeKey as any)
      .then((rows) => { if (live) setOut(rows.map((a) => ({ ...a, name: a.name ? maskVaultArmored(a.name) : a.name, display_name: a.display_name ? maskVaultArmored(a.display_name) : a.display_name }))); })
      .catch(() => { if (live) setOut(masked(agents)); });
    return () => { live = false; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, unlocked, activeKey]);
  return out;
}

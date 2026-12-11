/**
 * A memory body's size in bytes, measured on the decrypted text. Renders nothing
 * while the body is sealed (vault locked or still decrypting): the envelope's size
 * would overstate the memory.
 */
import { useDecryptedText } from '../vault/VaultText';
import { maskVaultArmored } from '../../utils/vaultContent';
import { formatMemoryBytes, memoryBodyBytes } from './memoryModel';

export function MemorySize({ body, prefix = '', className, 'data-debug-id': debugId }: { body?: string | null; prefix?: string; className?: string; 'data-debug-id'?: string }) {
  const raw = String(body ?? '');
  const decrypted = useDecryptedText(raw);
  // Until decryption lands (and if it fails) the hook holds the masked placeholder,
  // whose length is not the memory's: show nothing rather than a wrong size.
  const sealed = decrypted.isArmored && (decrypted.isLocked || decrypted.isDecrypting || decrypted.text === maskVaultArmored(raw));
  const plain = sealed ? null : decrypted.isArmored ? decrypted.text : raw;
  const bytes = plain === null ? null : memoryBodyBytes(plain);
  if (bytes === null) return null;
  return (
    <>
      {prefix}
      <span data-debug-id={debugId} title={`${bytes.toLocaleString('en-GB')} bytes`} className={className}>
        {formatMemoryBytes(bytes)}
      </span>
    </>
  );
}

export default MemorySize;

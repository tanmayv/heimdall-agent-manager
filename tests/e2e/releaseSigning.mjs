// Ephemeral release signing for the bridge lifecycle e2e (step 5b).
//
// Since 50d9812 a Hub-initiated bridge update is accepted only when the release's
// minisign manifest verifies with a key pinned in the bridge build
// (src/supervisor/fetch/manifest.odin). The e2e cannot use the release keys, so
// the workflow generates a throwaway key BEFORE building, pins its public half
// with -define:HEIMDALL_E2E_RELEASE_PUBKEY (e2e builds only), and step 5b signs
// its manifest with the secret half. Release builds never set that define.
//
//   node tests/e2e/releaseSigning.mjs keygen <dir>   # prints the public key line
//
// Formats follow minisign (prehashed "ED" signatures) and
// scripts/release/release-manifest.py (canonical JSON: sorted keys, no spaces,
// trailing newline), which is exactly what verify_manifest accepts.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const KEY_FILE = 'e2e-release.key.pem';
const KEYNUM_FILE = 'e2e-release.keynum';

// minisign prints the 8-byte key number as a little-endian u64: reverse, upper hex.
function keyIdHex(keynum) {
  return Buffer.from(keynum).reverse().toString('hex').toUpperCase();
}

function rawPublicKey(publicKey) {
  return Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url');
}

export function generateReleaseKey(dir) {
  fs.mkdirSync(dir, { recursive: true });
  const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
  const keynum = crypto.randomBytes(8);
  fs.writeFileSync(path.join(dir, KEY_FILE), privateKey.export({ format: 'pem', type: 'pkcs8' }), { mode: 0o600 });
  fs.writeFileSync(path.join(dir, KEYNUM_FILE), keynum.toString('hex'));
  return Buffer.concat([Buffer.from('Ed'), keynum, rawPublicKey(publicKey)]).toString('base64');
}

function loadReleaseKey(dir) {
  const privateKey = crypto.createPrivateKey(fs.readFileSync(path.join(dir, KEY_FILE)));
  const keynum = Buffer.from(fs.readFileSync(path.join(dir, KEYNUM_FILE), 'utf8').trim(), 'hex');
  return { privateKey, keynum, keyId: keyIdHex(keynum) };
}

// Python json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=True).
export function canonicalJson(value) {
  if (value === null || typeof value === 'boolean') return JSON.stringify(value);
  if (typeof value === 'number') {
    if (!Number.isSafeInteger(value)) throw new Error('canonicalJson: integers only');
    return String(value);
  }
  if (typeof value === 'string') return JSON.stringify(value).replace(/[\u007f-￿]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`;
  return `{${Object.keys(value).sort().map((k) => `${canonicalJson(k)}:${canonicalJson(value[k])}`).join(',')}}`;
}

// signReleaseManifest builds and signs heimdall-release-manifest.json for one target.
// Returns the manifest bytes and the .minisig text, ready to serve next to the bundle.
export function signReleaseManifest(dir, { tag, target, asset, size, sha256, ttlSeconds = 3600 }) {
  const { privateKey, keynum, keyId } = loadReleaseKey(dir);
  const manifest = Buffer.from(canonicalJson({
    kind: 'heimdall-release-manifest', schema: 1, tag, version: tag.replace(/^v/, ''),
    commit: '0'.repeat(40), key_id: keyId, min_engine: 0, journal_schema: 0,
    targets: { [target]: { asset, size, sha256 } },
  }) + '\n');
  const trusted = canonicalJson({ expires: Math.floor(Date.now() / 1000) + ttlSeconds, seq: 1, version: tag });
  const digest = crypto.createHash('blake2b512').update(manifest).digest();
  const sig = crypto.sign(null, digest, privateKey);
  const globalSig = crypto.sign(null, Buffer.concat([sig, Buffer.from(trusted)]), privateKey);
  const signature = [
    'untrusted comment: heimdall e2e ephemeral release key',
    Buffer.concat([Buffer.from('ED'), keynum, sig]).toString('base64'),
    `trusted comment: ${trusted}`,
    globalSig.toString('base64'),
    '',
  ].join('\n');
  return { manifest, signature };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [cmd, dir] = process.argv.slice(2);
  if (cmd !== 'keygen' || !dir) {
    console.error('usage: node tests/e2e/releaseSigning.mjs keygen <dir>');
    process.exit(2);
  }
  process.stdout.write(generateReleaseKey(dir) + '\n');
}

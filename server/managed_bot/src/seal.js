// Seals a managed bot's token to the app's X25519 public key (ECIES).
// Scheme "kc-mbt-v1", spelled out in MD/managed_bot_design.md section 5:
//   shared = X25519(server_ephemeral_priv, app_pub)          (all-zero / low-order -> reject)
//   key    = HKDF-SHA256(ikm=shared, salt=epk||app_pub, info="keepcrate-managed-bot-token-v1", 32 bytes)
//   box    = AES-256-GCM(key, nonce(12 random bytes), plaintext=token, aad="kc-mbt-v1|<pairing_id>|<bot_id>")
//   output = { alg, epk, nonce, ciphertext(ct||16-byte tag) } all base64url, no padding.
import crypto from 'node:crypto';

export const ALG = 'kc-mbt-v1';
export const HKDF_INFO = 'keepcrate-managed-bot-token-v1';

const SPKI_X25519 = Buffer.from('302a300506032b656e032100', 'hex');
const PKCS8_X25519 = Buffer.from('302e020100300506032b656e04220420', 'hex');

export function b64u(buf) {
  return Buffer.from(buf).toString('base64url');
}

// Strict base64url (no padding) -> Buffer, or null.
export function fromB64u(s) {
  if (typeof s !== 'string' || !/^[A-Za-z0-9_-]+$/.test(s)) return null;
  const buf = Buffer.from(s, 'base64url');
  return b64u(buf) === s ? buf : null; // reject non-canonical encodings
}

export function publicKeyFromRaw(raw) {
  return crypto.createPublicKey({ key: Buffer.concat([SPKI_X25519, raw]), format: 'der', type: 'spki' });
}

export function privateKeyFromRaw(raw) {
  return crypto.createPrivateKey({ key: Buffer.concat([PKCS8_X25519, raw]), format: 'der', type: 'pkcs8' });
}

export function rawPublicKey(keyObject) {
  return keyObject.export({ format: 'der', type: 'spki' }).subarray(SPKI_X25519.length);
}

function dh(privateKey, appPubRaw) {
  let shared;
  try {
    shared = crypto.diffieHellman({ privateKey, publicKey: publicKeyFromRaw(appPubRaw) });
  } catch {
    return null; // OpenSSL refuses low-order points
  }
  return shared.every((b) => b === 0) ? null : shared;
}

// True if `raw` is a 32-byte X25519 public key we can derive a non-zero secret with.
export function isUsablePublicKey(raw) {
  if (!Buffer.isBuffer(raw) || raw.length !== 32) return false;
  return dh(crypto.generateKeyPairSync('x25519').privateKey, raw) !== null;
}

export function aadFor(pairingId, botId) {
  return Buffer.from(`${ALG}|${pairingId}|${botId}`, 'utf8');
}

function deriveKey(shared, epkRaw, appPubRaw) {
  return Buffer.from(crypto.hkdfSync('sha256', shared, Buffer.concat([epkRaw, appPubRaw]), Buffer.from(HKDF_INFO, 'utf8'), 32));
}

// `fixed` is for the published test vector only: { ephemeralPrivRaw, nonce }.
export function sealToken({ appPubRaw, token, pairingId, botId, fixed }) {
  const ephPriv = fixed ? privateKeyFromRaw(fixed.ephemeralPrivRaw) : crypto.generateKeyPairSync('x25519').privateKey;
  const epkRaw = rawPublicKey(crypto.createPublicKey(ephPriv));
  const shared = dh(ephPriv, appPubRaw);
  if (!shared) throw new Error('unusable public key');
  const key = deriveKey(shared, epkRaw, appPubRaw);
  const nonce = fixed ? fixed.nonce : crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, nonce);
  cipher.setAAD(aadFor(pairingId, botId));
  const ct = Buffer.concat([cipher.update(token, 'utf8'), cipher.final(), cipher.getAuthTag()]);
  key.fill(0);
  shared.fill(0);
  return { alg: ALG, epk: b64u(epkRaw), nonce: b64u(nonce), ciphertext: b64u(ct) };
}

// Reference opener: what the app does (in Dart, package:cryptography). Used by tests.
export function openToken({ appPrivRaw, sealed, pairingId, botId }) {
  const appPriv = privateKeyFromRaw(appPrivRaw);
  const appPubRaw = rawPublicKey(crypto.createPublicKey(appPriv));
  const epkRaw = fromB64u(sealed.epk);
  const shared = dh(appPriv, epkRaw);
  if (!shared) throw new Error('bad epk');
  const key = deriveKey(shared, epkRaw, appPubRaw);
  const data = fromB64u(sealed.ciphertext);
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, fromB64u(sealed.nonce));
  decipher.setAAD(aadFor(pairingId, botId));
  decipher.setAuthTag(data.subarray(data.length - 16));
  return Buffer.concat([decipher.update(data.subarray(0, data.length - 16)), decipher.final()]).toString('utf8');
}

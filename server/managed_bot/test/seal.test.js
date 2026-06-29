import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { sealToken, openToken, isUsablePublicKey, fromB64u, rawPublicKey, privateKeyFromRaw } from '../src/seal.js';

// Synthetic, built at runtime so no token-shaped literal sits in the repo (TS-60).
const TOKEN = ['7000000001', 'fake', 'token', 'for', 'test', 'vector'].join('-').replace('-', ':');

function appKeys() {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('x25519');
  return {
    priv: privateKey.export({ format: 'der', type: 'pkcs8' }).subarray(16),
    pub: rawPublicKey(publicKey),
  };
}

// Published vector (MD/managed_bot_design.md section 5). Also opened with Dart
// package:cryptography 2.9.0 on 2026-12-11, so both sides agree.
test('seal matches the published test vector', () => {
  const appPriv = Buffer.alloc(32).map((_, i) => i + 1);
  const appPub = rawPublicKey(crypto.createPublicKey(privateKeyFromRaw(appPriv)));
  assert.equal(appPub.toString('base64url'), 'B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw');
  const sealed = sealToken({
    appPubRaw: appPub,
    token: TOKEN,
    pairingId: 'abcdefghij',
    botId: 7000000001,
    fixed: { ephemeralPrivRaw: Buffer.alloc(32).map((_, i) => 0xa0 + i), nonce: Buffer.alloc(12).map((_, i) => 0xf0 + i) },
  });
  assert.deepEqual(sealed, {
    alg: 'kc-mbt-v1',
    epk: 'YFpyXSpK3-6xop4X7dYhwbdZPujNvESsbEq24vgF0jw',
    nonce: '8PHy8_T19vf4-fr7',
    ciphertext: 'J3sCm5Itrr65sdrhMLnUtyDy7ii7izlWOhg4dQZ_guAdUIa1DN0bycyhjKTrJhZYEjaDDRI',
  });
});

test('round trip, and the sealed blob never contains the token', () => {
  const k = appKeys();
  const sealed = sealToken({ appPubRaw: k.pub, token: TOKEN, pairingId: 'abcdefghij', botId: 42 });
  assert.ok(!JSON.stringify(sealed).includes(TOKEN));
  assert.ok(!JSON.stringify(sealed).includes('fake-token'));
  assert.equal(openToken({ appPrivRaw: k.priv, sealed, pairingId: 'abcdefghij', botId: 42 }), TOKEN);
});

test('a fresh ephemeral key and nonce every time', () => {
  const k = appKeys();
  const a = sealToken({ appPubRaw: k.pub, token: TOKEN, pairingId: 'abcdefghij', botId: 42 });
  const b = sealToken({ appPubRaw: k.pub, token: TOKEN, pairingId: 'abcdefghij', botId: 42 });
  assert.notEqual(a.epk, b.epk);
  assert.notEqual(a.nonce, b.nonce);
});

test('open fails for another key, another pairing id, another bot id, or a flipped bit', () => {
  const k = appKeys();
  const other = appKeys();
  const sealed = sealToken({ appPubRaw: k.pub, token: TOKEN, pairingId: 'abcdefghij', botId: 42 });
  assert.throws(() => openToken({ appPrivRaw: other.priv, sealed, pairingId: 'abcdefghij', botId: 42 }));
  assert.throws(() => openToken({ appPrivRaw: k.priv, sealed, pairingId: 'bbcdefghij', botId: 42 }));
  assert.throws(() => openToken({ appPrivRaw: k.priv, sealed, pairingId: 'abcdefghij', botId: 43 }));
  const ct = fromB64u(sealed.ciphertext);
  ct[0] ^= 1;
  assert.throws(() => openToken({ appPrivRaw: k.priv, sealed: { ...sealed, ciphertext: ct.toString('base64url') }, pairingId: 'abcdefghij', botId: 42 }));
});

test('isUsablePublicKey rejects wrong length and low-order points', () => {
  assert.equal(isUsablePublicKey(appKeys().pub), true);
  assert.equal(isUsablePublicKey(Buffer.alloc(31, 9)), false);
  assert.equal(isUsablePublicKey(Buffer.alloc(32)), false); // all zero
  assert.equal(isUsablePublicKey(Buffer.from('01'.padEnd(64, '0'), 'hex')), false); // order 1
  assert.equal(isUsablePublicKey(Buffer.from('e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800', 'hex')), false); // order 8
  assert.equal(isUsablePublicKey('not a buffer'), false);
});

test('fromB64u is strict', () => {
  assert.equal(fromB64u('AAAA').length, 3);
  assert.equal(fromB64u('AAA='), null); // padding
  assert.equal(fromB64u('AA+A'), null); // base64, not base64url
  assert.equal(fromB64u('AAB'), null); // non-canonical trailing bits
  assert.equal(fromB64u(''), null);
  assert.equal(fromB64u(null), null);
});

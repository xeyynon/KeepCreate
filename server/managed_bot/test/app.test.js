// HTTP-level tests with a fake Telegram. No network beyond 127.0.0.1, no real tokens.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import crypto from 'node:crypto';
import { createApp, LIMITS, rateKeyForIp } from '../src/app.js';
import { createTelegram, TelegramError } from '../src/telegram.js';
import { loadConfig, ConfigError } from '../src/config.js';
import { openToken, rawPublicKey } from '../src/seal.js';

// Synthetic values only, built at runtime so no token-shaped literal sits in the repo (TS-60).
const MANAGER_TOKEN = `6000000000:${'MANAGERfake'.repeat(3)}`;
const MANAGED_TOKEN = `7000000001:${'MANAGEDfake'.repeat(3)}`;
const WEBHOOK_SECRET = `whsec_${'fake_'.repeat(7)}`;
const BOT_ID = 7000000001;

function appKeys() {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('x25519');
  return { priv: privateKey.export({ format: 'der', type: 'pkcs8' }).subarray(16), pub: rawPublicKey(publicKey).toString('base64url') };
}

function fakeTelegram({ failTimes = 0, token = MANAGED_TOKEN } = {}) {
  const calls = [];
  return {
    calls,
    async getManagedBotToken(id) {
      calls.push(id);
      if (failTimes-- > 0) throw new TelegramError('getManagedBotToken', 500);
      return token;
    },
  };
}

async function start({ telegram = fakeTelegram(), limits = {} } = {}) {
  const logs = [];
  let t = 1_800_000_000_000;
  const config = { managerBotToken: MANAGER_TOKEN, managerBotUsername: 'KeepcrateSetupBot', webhookSecret: WEBHOOK_SECRET, port: 0, publicUrl: null, clientIpHeader: 'x-test-ip' };
  const app = createApp({ config, telegram, now: () => t, log: (e, f) => logs.push(JSON.stringify({ e, ...f })), limits: { ...LIMITS, longPollMs: 150, ...limits } });
  const server = http.createServer(app.handler);
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}`;
  return {
    app, base, logs, telegram,
    advance: (ms) => { t += ms; },
    close: async () => { app.stop(); server.closeAllConnections(); await new Promise((r) => server.close(r)); },
  };
}

const pair = (base, publicKey, ip = '10.0.0.1') =>
  fetch(`${base}/v1/pairings`, { method: 'POST', headers: { 'content-type': 'application/json', 'x-test-ip': ip }, body: JSON.stringify({ public_key: publicKey }) });
const claim = (base, id, secret, ip = '10.0.0.1', signal) =>
  fetch(`${base}/v1/pairings/token`, { headers: { authorization: `Bearer ${secret}`, 'x-pairing-id': id, 'x-test-ip': ip }, signal });
const hook = (base, update, secret = WEBHOOK_SECRET) =>
  fetch(`${base}/telegram/webhook`, { method: 'POST', headers: { 'content-type': 'application/json', 'x-telegram-bot-api-secret-token': secret }, body: JSON.stringify(update) });
const managedBotUpdate = (username, id = BOT_ID) => ({ update_id: 1, managed_bot: { user: { id: 111, is_bot: false, first_name: 'Test' }, bot: { id, is_bot: true, first_name: 'My Keepcrate', username } } });

function assertNoSecrets(logs, ...extra) {
  const all = logs.join('\n');
  for (const s of [MANAGER_TOKEN, MANAGED_TOKEN, WEBHOOK_SECRET, 'MANAGERfake', 'MANAGEDfake', ...extra]) assert.ok(!all.includes(s), `log leaked ${s.slice(0, 6)}...`);
}

test('happy path: pair -> pending -> Telegram update -> sealed token once', async () => {
  const s = await start();
  try {
    const k = appKeys();
    const res = await pair(s.base, k.pub);
    assert.equal(res.status, 201);
    const p = await res.json();
    assert.match(p.pairing_id, /^[a-z2-7]{10}$/);
    assert.equal(p.suggested_username, `keepcrate_${p.pairing_id}_bot`);
    assert.equal(p.link, `https://t.me/newbot/KeepcrateSetupBot/keepcrate_${p.pairing_id}_bot?name=My%20Keepcrate`);
    assert.equal(Date.parse(p.expires_at) - 1_800_000_000_000, 10 * 60_000);

    const first = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(first.status, 202);
    assert.deepEqual(await first.json(), { status: 'pending' });

    // Telegram may send the username in any case; matching is case-insensitive.
    assert.equal((await hook(s.base, managedBotUpdate(`Keepcrate_${p.pairing_id}_bot`))).status, 200);
    const ok = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(ok.status, 200);
    const body = await ok.json();
    assert.equal(body.status, 'ready');
    assert.deepEqual(body.bot, { id: BOT_ID, username: `Keepcrate_${p.pairing_id}_bot` });
    assert.ok(!JSON.stringify(body).includes(MANAGED_TOKEN));
    assert.equal(openToken({ appPrivRaw: k.priv, sealed: body.sealed, pairingId: p.pairing_id, botId: BOT_ID }), MANAGED_TOKEN);
    assert.deepEqual(s.telegram.calls, [BOT_ID]);
    assert.equal(s.app.stats().pending, 0); // nothing kept after hand-off

    const again = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(again.status, 404);
    assertNoSecrets(s.logs, p.claim_secret, p.pairing_id);
  } finally {
    await s.close();
  }
});

test('a waiting claim wakes as soon as the update arrives', async () => {
  const s = await start({ limits: { longPollMs: 5_000 } });
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    const t0 = Date.now();
    const waiting = claim(s.base, p.pairing_id, p.claim_secret);
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(s.app.stats().waiters, 1);
    await hook(s.base, managedBotUpdate(p.suggested_username));
    const res = await waiting;
    assert.equal(res.status, 200);
    assert.ok(Date.now() - t0 < 2_000);
    assert.equal(s.app.stats().waiters, 0);
  } finally {
    await s.close();
  }
});

test('used, unknown, expired and wrong-secret claims all get the identical 404', async () => {
  const s = await start();
  try {
    const a = await (await pair(s.base, appKeys().pub)).json();
    const b = await (await pair(s.base, appKeys().pub)).json();
    await hook(s.base, managedBotUpdate(a.suggested_username));
    await claim(s.base, a.pairing_id, a.claim_secret); // uses a
    const bodies = [];
    for (const [id, secret] of [
      [a.pairing_id, a.claim_secret], // used
      ['zzzzzzzzzz', b.claim_secret], // unknown
      [b.pairing_id, a.claim_secret], // wrong secret
      [b.pairing_id, 'short'], // malformed secret
      ['../../etc', b.claim_secret], // malformed id
    ]) {
      const r = await claim(s.base, id, secret);
      bodies.push(`${r.status} ${await r.text()}`);
    }
    s.advance(10 * 60_000); // b expires
    const r = await claim(s.base, b.pairing_id, b.claim_secret);
    bodies.push(`${r.status} ${await r.text()}`);
    assert.deepEqual(new Set(bodies), new Set(['404 {"error":"not_found"}']));
  } finally {
    await s.close();
  }
});

test('unmatched, token-change and duplicate updates never fetch a token by themselves', async () => {
  const s = await start();
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    await hook(s.base, managedBotUpdate('somebody_elses_bot', 999));
    await hook(s.base, managedBotUpdate('keepcrate_zzzzzzzzzz_bot', 998)); // looks like ours, no pairing
    await hook(s.base, { update_id: 3, message: { text: '/start' } });
    await hook(s.base, { update_id: 4, managed_bot: { bot: { id: 'x', username: p.suggested_username } } }); // bad id type
    assert.equal(s.telegram.calls.length, 0);

    assert.equal(s.app.handleUpdate(managedBotUpdate(p.suggested_username)), 'matched');
    assert.equal(s.app.handleUpdate(managedBotUpdate(p.suggested_username)), 'duplicate'); // e.g. a token-change update
    assert.equal(s.app.handleUpdate(managedBotUpdate(p.suggested_username, 5555)), 'ignored'); // first bot wins
    assert.equal(s.telegram.calls.length, 0); // updates never call Telegram

    const r = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal((await r.json()).bot.id, BOT_ID);
    assert.deepEqual(s.telegram.calls, [BOT_ID]); // exactly one fetch
  } finally {
    await s.close();
  }
});

test('Message.managed_bot_created is accepted as a fallback signal', async () => {
  const s = await start();
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    const update = { update_id: 9, message: { message_id: 1, from: { id: 111, is_bot: false }, chat: { id: 111, type: 'private' }, managed_bot_created: { bot: { id: BOT_ID, is_bot: true, username: p.suggested_username } } } };
    assert.equal(s.app.handleUpdate(update), 'matched');
  } finally {
    await s.close();
  }
});

test('a Telegram failure leaves the pairing claimable; the retry succeeds', async () => {
  const s = await start({ telegram: fakeTelegram({ failTimes: 1 }) });
  try {
    const k = appKeys();
    const p = await (await pair(s.base, k.pub)).json();
    await hook(s.base, managedBotUpdate(p.suggested_username));
    const bad = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(bad.status, 502);
    assert.equal(bad.headers.get('retry-after'), '5');
    assert.deepEqual(await bad.json(), { error: 'telegram_unavailable' });
    const good = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(good.status, 200);
    assert.equal(openToken({ appPrivRaw: k.priv, sealed: (await good.json()).sealed, pairingId: p.pairing_id, botId: BOT_ID }), MANAGED_TOKEN);
    assert.ok(s.logs.some((l) => l.includes('handoff_failed')));
    assertNoSecrets(s.logs, p.claim_secret);
  } finally {
    await s.close();
  }
});

test('a malformed token from Telegram is refused, not sealed', async () => {
  const s = await start({ telegram: fakeTelegram({ token: 'not a token' }) });
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    await hook(s.base, managedBotUpdate(p.suggested_username));
    assert.equal((await claim(s.base, p.pairing_id, p.claim_secret)).status, 502);
  } finally {
    await s.close();
  }
});

test('expiry: the sweeper removes pairings after 10 minutes, late updates do not match', async () => {
  const s = await start();
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    s.advance(9 * 60_000);
    s.app.sweep();
    assert.equal(s.app.stats().pending, 1);
    s.advance(60_000);
    s.app.sweep();
    assert.equal(s.app.stats().pending, 0);
    assert.equal(s.app.handleUpdate(managedBotUpdate(p.suggested_username)), 'unmatched');
    assert.equal(s.telegram.calls.length, 0);
  } finally {
    await s.close();
  }
});

test('webhook: wrong or missing secret is refused and changes nothing', async () => {
  const s = await start();
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    assert.equal((await hook(s.base, managedBotUpdate(p.suggested_username), 'wrong_secret_wrong_secret_wrong_secret')).status, 401);
    const noHeader = await fetch(`${s.base}/telegram/webhook`, { method: 'POST', body: JSON.stringify(managedBotUpdate(p.suggested_username)) });
    assert.equal(noHeader.status, 401);
    assert.equal(s.app.handleUpdate(managedBotUpdate(p.suggested_username)), 'matched'); // still unmatched before this line
    // Junk JSON with the right secret is acknowledged (so Telegram does not redeliver) and ignored.
    const junk = await fetch(`${s.base}/telegram/webhook`, { method: 'POST', headers: { 'x-telegram-bot-api-secret-token': WEBHOOK_SECRET }, body: '{nope' });
    assert.equal(junk.status, 200);
  } finally {
    await s.close();
  }
});

test('input validation on new pairings', async () => {
  const s = await start({ limits: { createPerIp: 100 } });
  try {
    const cases = [
      [JSON.stringify({ public_key: Buffer.alloc(32).toString('base64url') }), 400], // all-zero key
      [JSON.stringify({ public_key: Buffer.alloc(31, 7).toString('base64url') }), 400], // too short
      [JSON.stringify({ public_key: Buffer.alloc(32, 7).toString('base64') + '' }), 400], // padded base64
      [JSON.stringify({ public_key: 42 }), 400],
      [JSON.stringify({}), 400],
      ['[1,2]', 400],
      ['not json', 400],
      [JSON.stringify({ public_key: 'A'.repeat(5000) }), 413], // over 2 KB
    ];
    for (const [body, status] of cases) {
      const r = await fetch(`${s.base}/v1/pairings`, { method: 'POST', headers: { 'x-test-ip': '10.0.0.9' }, body });
      assert.equal(r.status, status, body.slice(0, 40));
    }
    assert.equal(s.app.stats().pending, 0);
  } finally {
    await s.close();
  }
});

test('rate limits: 5 pairings per IP per 10 minutes, with Retry-After', async () => {
  const s = await start();
  try {
    for (let i = 0; i < 5; i++) assert.equal((await pair(s.base, appKeys().pub, '10.0.0.2')).status, 201);
    const sixth = await pair(s.base, appKeys().pub, '10.0.0.2');
    assert.equal(sixth.status, 429);
    assert.ok(Number(sixth.headers.get('retry-after')) > 0);
    assert.equal((await pair(s.base, appKeys().pub, '10.0.0.3')).status, 201); // another IP is fine
    s.advance(10 * 60_000);
    assert.equal((await pair(s.base, appKeys().pub, '10.0.0.2')).status, 201); // window reset
  } finally {
    await s.close();
  }
});

test('capacity caps: pending pairings and open long-polls', async () => {
  const s = await start({ limits: { maxPending: 2, maxWaiters: 1, longPollMs: 400, createPerIp: 100 } });
  try {
    const a = await (await pair(s.base, appKeys().pub)).json();
    const b = await (await pair(s.base, appKeys().pub)).json();
    const full = await pair(s.base, appKeys().pub);
    assert.equal(full.status, 429);
    const waiting = claim(s.base, a.pairing_id, a.claim_secret);
    await new Promise((r) => setTimeout(r, 50));
    const second = await claim(s.base, b.pairing_id, b.claim_secret);
    assert.equal(second.status, 429);
    assert.equal((await waiting).status, 202);
  } finally {
    await s.close();
  }
});

test('createApp rejects zero or negative limits', () => {
  const telegram = fakeTelegram();
  const config = { managerBotUsername: 'KeepcrateSetupBot', webhookSecret: WEBHOOK_SECRET };
  assert.throws(() => createApp({ config, telegram, limits: { ...LIMITS, pairingTtlMs: 0 } }), /pairingTtlMs/);
  assert.throws(() => createApp({ config, telegram, limits: { ...LIMITS, createPerIp: -1 } }), /createPerIp/);
});

test('config: fails closed, names the variable, never echoes its value', () => {
  assert.throws(() => loadConfig({}), (e) => e instanceof ConfigError && /MANAGER_BOT_TOKEN is not set/.test(e.message));
  const env = { MANAGER_BOT_TOKEN: MANAGER_TOKEN, MANAGER_BOT_USERNAME: 'KeepcrateSetupBot', WEBHOOK_SECRET };
  assert.equal(loadConfig(env).port, 8080);
  for (const bad of [{ WEBHOOK_SECRET: 'short' }, { PORT: '0' }, { PORT: '70000' }, { PUBLIC_URL: 'http://plain.example' }, { MANAGER_BOT_TOKEN: 'oops' + MANAGER_TOKEN }]) {
    assert.throws(() => loadConfig({ ...env, ...bad }), (e) => {
      assert.ok(e instanceof ConfigError);
      for (const v of Object.values(bad)) assert.ok(!e.message.includes(v));
      return true;
    });
  }
});

test('real client against a fake Telegram HTTP server: right call, sanitised errors', async () => {
  let mode = 'ok';
  const seen = [];
  const fake = http.createServer((req, res) => {
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', () => {
      seen.push({ url: req.url, body: JSON.parse(body) });
      res.setHeader('content-type', 'application/json');
      if (mode === 'ok') return res.end(JSON.stringify({ ok: true, result: MANAGED_TOKEN }));
      if (mode === 'tgerror') return res.end(JSON.stringify({ ok: false, error_code: 400, description: `Bad Request: echo ${MANAGER_TOKEN}` }));
      res.statusCode = 502;
      res.end('<html>bad gateway</html>');
    });
  });
  await new Promise((r) => fake.listen(0, '127.0.0.1', r));
  const apiBase = `http://127.0.0.1:${fake.address().port}`;
  try {
    const tg = createTelegram({ token: MANAGER_TOKEN, apiBase });
    assert.equal(await tg.getManagedBotToken(BOT_ID), MANAGED_TOKEN);
    assert.deepEqual(seen[0], { url: `/bot${MANAGER_TOKEN}/getManagedBotToken`, body: { user_id: BOT_ID } });

    for (const m of ['tgerror', 'html']) {
      mode = m;
      const err = await tg.getManagedBotToken(BOT_ID).catch((e) => e);
      assert.ok(err instanceof TelegramError);
      assert.ok(!String(err.message).includes(MANAGER_TOKEN) && !String(err.stack).includes(MANAGER_TOKEN));
    }
    const down = createTelegram({ token: MANAGER_TOKEN, apiBase: 'http://127.0.0.1:1' });
    const err = await down.getManagedBotToken(BOT_ID).catch((e) => e);
    assert.equal(err.code, 'network');
    assert.ok(!String(err.stack).includes(MANAGER_TOKEN) && err.cause === undefined);

    // End to end through the app with the failing client: logs stay clean.
    mode = 'tgerror';
    const s = await start({ telegram: tg });
    try {
      const p = await (await pair(s.base, appKeys().pub)).json();
      await hook(s.base, managedBotUpdate(p.suggested_username));
      assert.equal((await claim(s.base, p.pairing_id, p.claim_secret)).status, 502);
      assert.ok(s.logs.some((l) => l.includes('"code":"400"')));
      assertNoSecrets(s.logs, p.claim_secret);
    } finally {
      await s.close();
    }
  } finally {
    fake.closeAllConnections();
    await new Promise((r) => fake.close(r));
  }
});

test('a claim whose client left never consumes the pairing (waiting, or during the Telegram call)', async () => {
  let release;
  const slow = { calls: [], async getManagedBotToken(id) { this.calls.push(id); if (this.calls.length === 1) await new Promise((r) => (release = r)); return MANAGED_TOKEN; } };
  const s = await start({ telegram: slow, limits: { longPollMs: 5_000 } });
  try {
    const k = appKeys();
    const p = await (await pair(s.base, k.pub)).json();
    // 1. Abandoned long-poll (app went to Telegram): the waiter is dropped.
    const ac = new AbortController();
    const stale = claim(s.base, p.pairing_id, p.claim_secret, '10.0.0.1', ac.signal).catch((e) => e.name);
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(s.app.stats().waiters, 1);
    ac.abort();
    assert.equal(await stale, 'AbortError');
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(s.app.stats().waiters, 0);
    await hook(s.base, managedBotUpdate(p.suggested_username));
    // 2. Client leaves while getManagedBotToken is in flight: the pairing survives.
    const ac2 = new AbortController();
    const mid = claim(s.base, p.pairing_id, p.claim_secret, '10.0.0.1', ac2.signal).catch((e) => e.name);
    await new Promise((r) => setTimeout(r, 50));
    ac2.abort();
    assert.equal(await mid, 'AbortError');
    await new Promise((r) => setTimeout(r, 30));
    release();
    await new Promise((r) => setTimeout(r, 30));
    assert.ok(s.logs.some((l) => l.includes('handoff_aborted')));
    assert.equal(s.app.stats().pending, 1);
    // 3. The fresh poll gets the token.
    const ok = await claim(s.base, p.pairing_id, p.claim_secret);
    assert.equal(ok.status, 200);
    assert.equal(openToken({ appPrivRaw: k.priv, sealed: (await ok.json()).sealed, pairingId: p.pairing_id, botId: BOT_ID }), MANAGED_TOKEN);
  } finally {
    await s.close();
  }
});

test('invalid pairing requests cost no rate-limit quota (BK-04)', async () => {
  const s = await start();
  try {
    for (let i = 0; i < 10; i++) {
      const r = await fetch(`${s.base}/v1/pairings`, { method: 'POST', headers: { 'x-test-ip': '10.0.0.7' }, body: '{"public_key":"bad"}' });
      assert.equal(r.status, 400);
    }
    assert.equal((await pair(s.base, appKeys().pub, '10.0.0.7')).status, 201);
  } finally {
    await s.close();
  }
});

test('rate-limit key: IPv6 by /64, IPv4 and v4-mapped as is', () => {
  assert.equal(rateKeyForIp('2001:db8:1:2:aaaa::1'), '2001:db8:1:2::/64');
  assert.equal(rateKeyForIp('2001:DB8:1:2:ffff:ffff:ffff:ffff'), '2001:db8:1:2::/64');
  assert.equal(rateKeyForIp('2001:db8::1'), '2001:db8:0:0::/64');
  assert.equal(rateKeyForIp('::1'), '0:0:0:0::/64');
  assert.equal(rateKeyForIp('::ffff:203.0.113.9'), '203.0.113.9');
  assert.equal(rateKeyForIp('203.0.113.9'), '203.0.113.9');
  assert.equal(rateKeyForIp('fe80::1%eth0'), 'fe80:0:0:0::/64');
});

test('the pairing id is never in a URL path; the old path form is a 404', async () => {
  const s = await start();
  try {
    const p = await (await pair(s.base, appKeys().pub)).json();
    const old = await fetch(`${s.base}/v1/pairings/${p.pairing_id}/token`, { headers: { authorization: `Bearer ${p.claim_secret}` } });
    assert.equal(old.status, 404);
    assert.ok(!p.link.includes(p.claim_secret));
  } finally {
    await s.close();
  }
});

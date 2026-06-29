// Pairing server for "Make my bot in one tap". Design: MD/managed_bot_design.md.
// shortcut: in-memory store, single process; pairings are lost on restart (the app
// starts a new one). Moving to 2+ instances needs a shared store (not planned).
import crypto from 'node:crypto';
import { fromB64u, isUsablePublicKey, sealToken } from './seal.js';

export const LIMITS = Object.freeze({
  pairingTtlMs: 10 * 60_000, // pairing code lifetime
  longPollMs: 25_000, // one claim request waits at most this long
  maxPending: 1_000, // pairings alive at once (all IPs)
  maxWaiters: 200, // open long-polls at once
  createPerIp: 5, // new pairings per IP per createWindowMs
  createWindowMs: 10 * 60_000,
  claimPerIp: 120, // claim polls per IP per minute
  claimWindowMs: 60_000,
  maxRateKeys: 50_000, // rate-limit buckets kept in memory
  sweepMs: 30_000,
  pairBodyBytes: 2_048,
  webhookBodyBytes: 65_536,
});

export const USERNAME_PREFIX = 'keepcrate_';
export const BOT_DISPLAY_NAME = 'My Keepcrate';
const ID_ALPHABET = 'abcdefghijklmnopqrstuvwxyz234567';
const ID_RE = /^[a-z2-7]{10}$/;
const USERNAME_RE = new RegExp(`^${USERNAME_PREFIX}([a-z2-7]{10})_bot$`);
const BOT_TOKEN_RE = /^\d{1,20}:[A-Za-z0-9_-]{20,100}$/;
const NOT_FOUND = { error: 'not_found' }; // one body for unknown, expired, used, wrong secret
const DUMMY_HASH = crypto.createHash('sha256').update('no-such-pairing').digest();

const sha256 = (s) => crypto.createHash('sha256').update(s).digest();
// Constant-time: both sides are hashed to 32 bytes first, so lengths never differ.
const sameSecret = (given, storedHash) => crypto.timingSafeEqual(sha256(given), storedHash);

function newId() {
  const bytes = crypto.randomBytes(10); // 10 chars x 5 bits = 50 bits
  let id = '';
  for (const b of bytes) id += ID_ALPHABET[b & 31];
  return id;
}

// Rate-limit key: IPv4 as is; IPv6 by its /64 (one home or phone network gets one bucket).
export function rateKeyForIp(ip) {
  const s = String(ip).trim().toLowerCase().split('%')[0];
  const v4 = /^(?:::ffff:)?(\d{1,3}(?:\.\d{1,3}){3})$/.exec(s);
  if (v4) return v4[1];
  if (!s.includes(':')) return s.slice(0, 64);
  const [head, tail] = s.split('::');
  const h = head ? head.split(':') : [];
  const t = tail === undefined ? [] : tail ? tail.split(':') : [];
  const groups = tail === undefined ? h : [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill('0'), ...t];
  return `${groups.slice(0, 4).map((g) => (parseInt(g, 16) || 0).toString(16)).join(':')}::/64`;
}

class HttpError extends Error {
  constructor(status, body, headers = {}) {
    super(body.error);
    this.status = status;
    this.body = body;
    this.headers = headers;
  }
}

function send(res, status, body, headers = {}) {
  if (res.headersSent || res.destroyed) return;
  const text = body === undefined ? '' : JSON.stringify(body);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...headers,
  });
  res.end(text);
}

function readBody(req, max) {
  return new Promise((resolve, reject) => {
    const declared = Number(req.headers['content-length']);
    if (declared > max) return reject(new HttpError(413, { error: 'too_large' }));
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > max) {
        reject(new HttpError(413, { error: 'too_large' }));
        req.destroy();
      } else chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', () => reject(new HttpError(400, { error: 'bad_request' })));
  });
}

function parseJson(buf) {
  try {
    const v = JSON.parse(buf.toString('utf8'));
    if (v && typeof v === 'object' && !Array.isArray(v)) return v;
  } catch {}
  throw new HttpError(400, { error: 'bad_json' });
}

export function createApp({ config, telegram, now = Date.now, log = () => {}, limits = LIMITS }) {
  for (const [k, v] of Object.entries(limits)) {
    if (!(Number.isFinite(v) && v > 0)) throw new Error(`limit ${k} must be a positive number`);
  }
  const pending = new Map(); // id -> pairing
  const rate = new Map(); // "bucket|ip" -> { count, resetAt }
  let waiters = 0;
  const webhookSecretHash = sha256(config.webhookSecret);

  function hitRate(bucket, ip, max, windowMs) {
    const key = `${bucket}|${ip}`;
    const t = now();
    let r = rate.get(key);
    if (!r || r.resetAt <= t) {
      if (!r && rate.size >= limits.maxRateKeys) return 60; // fail closed under a key flood
      r = { count: 0, resetAt: t + windowMs };
      rate.set(key, r);
    }
    r.count += 1;
    return r.count > max ? Math.max(1, Math.ceil((r.resetAt - t) / 1000)) : 0;
  }

  function clientIp(req) {
    if (config.clientIpHeader) {
      const v = req.headers[config.clientIpHeader];
      // Last entry = the one our host's proxy appended; earlier entries are client-supplied.
      const last = (Array.isArray(v) ? v[v.length - 1] : v || '').split(',').pop().trim();
      if (last) return rateKeyForIp(last);
    }
    return rateKeyForIp(req.socket.remoteAddress || 'unknown');
  }

  function wake(p) {
    for (const fn of p.waiters) fn();
    p.waiters.clear();
  }

  function sweep() {
    const t = now();
    let expired = 0;
    for (const [id, p] of pending) {
      if (p.expiresAt <= t && !p.claiming) {
        pending.delete(id);
        wake(p);
        expired += 1;
      }
    }
    for (const [k, r] of rate) if (r.resetAt <= t) rate.delete(k);
    if (expired) log('pairings_expired', { count: expired, pending: pending.size });
  }

  // Transport-agnostic: called by the webhook route (or a getUpdates loop).
  // Never calls Telegram; it only records which bot belongs to which pairing.
  function handleUpdate(update) {
    const msg = update?.message;
    // Primary: Update.managed_bot (ManagedBotUpdated). Fallback: Message.managed_bot_created.
    const mb = update?.managed_bot ?? (msg?.managed_bot_created ? { user: msg.from, bot: msg.managed_bot_created.bot } : null);
    const bot = mb && typeof mb === 'object' ? mb.bot : null;
    if (!bot || !Number.isSafeInteger(bot.id) || bot.id <= 0 || typeof bot.username !== 'string' || bot.username.length > 32) {
      return 'ignored';
    }
    const m = USERNAME_RE.exec(bot.username.toLowerCase());
    const p = m ? pending.get(m[1]) : undefined;
    if (!p || p.expiresAt <= now()) {
      log('update_unmatched', {});
      return 'unmatched';
    }
    if (p.botId !== null) return p.botId === bot.id ? 'duplicate' : 'ignored'; // first bot wins
    p.botId = bot.id;
    p.botUsername = bot.username;
    wake(p);
    log('pairing_matched', {});
    return 'matched';
  }

  async function createPairing(req, res) {
    // Cheap validation first (BK-04): a malformed request costs the caller no quota.
    const body = parseJson(await readBody(req, limits.pairBodyBytes));
    const pub = typeof body.public_key === 'string' && body.public_key.length === 43 ? fromB64u(body.public_key) : null;
    if (!pub || !isUsablePublicKey(pub)) throw new HttpError(400, { error: 'bad_public_key' });
    const retry = hitRate('create', clientIp(req), limits.createPerIp, limits.createWindowMs);
    if (retry) throw new HttpError(429, { error: 'rate_limited' }, { 'retry-after': String(retry) });
    if (pending.size >= limits.maxPending) sweep();
    if (pending.size >= limits.maxPending) {
      log('pairing_capacity', { pending: pending.size });
      throw new HttpError(429, { error: 'busy' }, { 'retry-after': '60' });
    }
    let id;
    do id = newId(); while (pending.has(id));
    const claimSecret = crypto.randomBytes(32).toString('base64url');
    const expiresAt = now() + limits.pairingTtlMs;
    pending.set(id, { secretHash: sha256(claimSecret), appPub: pub, expiresAt, botId: null, botUsername: null, claiming: false, waiters: new Set() });
    const username = `${USERNAME_PREFIX}${id}_bot`;
    log('pairing_created', { pending: pending.size });
    send(res, 201, {
      pairing_id: id,
      claim_secret: claimSecret,
      suggested_username: username,
      link: `https://t.me/newbot/${config.managerBotUsername}/${username}?name=${encodeURIComponent(BOT_DISPLAY_NAME)}`,
      expires_at: new Date(expiresAt).toISOString(),
    });
  }

  // Returns the live pairing if id + secret are right and it has not expired, else null.
  function authorised(id, secret) {
    const p = ID_RE.test(id) ? pending.get(id) : undefined;
    // Compare even when the id is unknown so timing doesn't reveal which ids exist.
    const ok = sameSecret(secret, p ? p.secretHash : DUMMY_HASH);
    return ok && p && p.expiresAt > now() ? p : null;
  }

  function waitForMatch(p, res) {
    return new Promise((resolve) => {
      waiters += 1;
      let finished = false;
      const done = () => {
        if (finished) return;
        finished = true;
        clearTimeout(timer);
        p.waiters.delete(done);
        res.off('close', done);
        waiters -= 1;
        resolve();
      };
      const timer = setTimeout(done, limits.longPollMs);
      p.waiters.add(done);
      res.on('close', done); // client went away: stop waiting, never claim for it
    });
  }

  // Claim limiter stays BEFORE the check on purpose: the check is a secret guess (deviation from BK-04).
  async function claim(req, res) {
    const id = String(req.headers['x-pairing-id'] || '');
    let gone = false;
    res.on('close', () => { if (!res.writableEnded) gone = true; });
    const retry = hitRate('claim', clientIp(req), limits.claimPerIp, limits.claimWindowMs);
    if (retry) throw new HttpError(429, { error: 'rate_limited' }, { 'retry-after': String(retry) });
    const m = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(req.headers.authorization || '');
    let p = authorised(id, m ? m[1] : '');
    if (!p) throw new HttpError(404, NOT_FOUND);
    if (p.botId === null) {
      if (waiters >= limits.maxWaiters) throw new HttpError(429, { error: 'busy' }, { 'retry-after': '5' });
      await waitForMatch(p, res);
      if (gone) return;
      if (pending.get(id) !== p || p.expiresAt <= now()) throw new HttpError(404, NOT_FOUND);
      if (p.botId === null) return send(res, 202, { status: 'pending' });
    }
    if (p.claiming) return send(res, 202, { status: 'pending' });
    p.claiming = true;
    let token;
    try {
      token = await telegram.getManagedBotToken(p.botId);
      if (typeof token !== 'string' || !BOT_TOKEN_RE.test(token)) throw Object.assign(new Error('bad token'), { code: 'bad_token' });
      if (gone) {
        // The app left while we fetched: keep the pairing so its next poll gets the token.
        p.claiming = false;
        log('handoff_aborted', {});
        return;
      }
      const sealed = sealToken({ appPubRaw: p.appPub, token, pairingId: id, botId: p.botId });
      pending.delete(id); // one-time: gone before the reply is written
      log('handoff_ok', { pending: pending.size });
      send(res, 200, { status: 'ready', bot: { id: p.botId, username: p.botUsername }, sealed });
    } catch (err) {
      p.claiming = false; // stays claimable until it expires
      log('handoff_failed', { code: String(err?.code ?? 'error').slice(0, 32) });
      throw new HttpError(502, { error: 'telegram_unavailable' }, { 'retry-after': '5' });
    } finally {
      token = undefined;
    }
  }

  async function webhook(req, res) {
    const got = req.headers['x-telegram-bot-api-secret-token'];
    if (typeof got !== 'string' || !sameSecret(got, webhookSecretHash)) {
      log('webhook_rejected', {});
      throw new HttpError(401, { error: 'unauthorised' });
    }
    let update;
    try {
      update = parseJson(await readBody(req, limits.webhookBodyBytes));
    } catch (err) {
      if (err.status === 413) throw err;
      log('update_bad_json', {});
      return send(res, 200); // ack so Telegram doesn't redeliver junk
    }
    handleUpdate(update);
    send(res, 200);
  }

  async function handler(req, res) {
    try {
      const url = new URL(req.url, 'http://x');
      const path = url.pathname;
      if (req.method === 'GET' && path === '/healthz') return send(res, 200, { ok: true });
      if (req.method === 'POST' && path === '/v1/pairings') return await createPairing(req, res);
      // The pairing id travels in X-Pairing-Id, not the path, so host access logs never hold it.
      if (req.method === 'GET' && path === '/v1/pairings/token') return await claim(req, res);
      if (req.method === 'POST' && path === '/telegram/webhook') return await webhook(req, res);
      send(res, 404, NOT_FOUND);
    } catch (err) {
      if (err instanceof HttpError) return send(res, err.status, err.body, err.headers);
      log('internal_error', { name: String(err?.name).slice(0, 32) });
      send(res, 500, { error: 'internal' });
    }
  }

  const timer = setInterval(sweep, limits.sweepMs);
  timer.unref();

  return {
    handler,
    handleUpdate,
    sweep,
    stop: () => clearInterval(timer),
    stats: () => ({ pending: pending.size, waiters, rateKeys: rate.size }),
  };
}

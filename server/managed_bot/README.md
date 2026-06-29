# Keepcrate manager bot: "Make my bot in one tap"

**Status: written and unit-tested against a fake Telegram on 2026-12-11. It has NOT been deployed or run against real Telegram.** Read `../../MD/managed_bot_design.md` first. It explains the flow, threat model, Terms risk, cost, and the owner decisions that block deployment.

A Node 20+ HTTP server with no dependencies (only `node:http`, `node:crypto`, `node:test`). It does three things:
1. It gives the app a one-time pairing: `POST /v1/pairings`.
2. It receives Telegram's `managed_bot` update through a webhook and notes which bot belongs to which pairing. It stores the bot id only, never a token.
3. When the app claims the pairing (`GET /v1/pairings/token`), it calls `getManagedBotToken`. It encrypts the token to the app's X25519 key, replies, and forgets the pairing. The plaintext token exists only during that one request.

## Run the tests
```
cd server/managed_bot
node --test test/
```
There are 25 tests: the seal scheme with a fixed vector, and the HTTP flow against a fake Telegram. Nothing touches the internet.

## Environment
| Var | Required | Notes |
|---|---|---|
| `MANAGER_BOT_TOKEN` | yes | The manager bot's token from @BotFather. **Secret.** The server never logs or prints it. |
| `MANAGER_BOT_USERNAME` | yes | For example `KeepcrateSetupBot`. Goes into the `t.me/newbot/...` link. |
| `WEBHOOK_SECRET` | yes | 32-256 characters of `[A-Za-z0-9_-]`. Telegram echoes it in `X-Telegram-Bot-Api-Secret-Token`. **Secret.** |
| `PUBLIC_URL` | no | `https://...`. If set, the server calls `setWebhook(PUBLIC_URL/telegram/webhook, allowed_updates=["managed_bot"])` on start. |
| `CLIENT_IP_HEADER` | no | A header your host's proxy sets for per-IP limits, for example `fly-client-ip`. With `x-forwarded-for`, the last entry is used. Unset means the socket address. **If you are behind a proxy and leave this unset, every user shares one rate limit.** |
| `PORT` | no | Default 8080. |

If any required variable is missing or invalid, the process exits with code 1. The error names the variable but never shows its value (fail closed).

### One-time setup in Telegram (owner)
1. Create the manager bot in @BotFather. Use a dedicated Telegram account, see design §9.
2. Turn on bot management: in the @BotFather Mini App, or with `setMySettings` `can_manage_bots=true` (Bot API docs, `KeyboardButton.request_managed_bot`).
3. Set the env vars on the host. **Do not paste the token into a shell command line or a URL.**

## Endpoints
| Method | Path | Auth | Result |
|---|---|---|---|
| POST | `/v1/pairings` | none; 5 per IP (IPv6: per /64) per 10 min; malformed requests don't count | body `{"public_key":"<43-char base64url X25519>"}`. Returns 201 `{pairing_id, claim_secret, suggested_username, link, expires_at}` |
| GET | `/v1/pairings/token` | headers `X-Pairing-Id: <id>` and `Authorization: Bearer <claim_secret>` (the id stays out of the path, so host access logs don't hold it); 120 per IP per min | Long-polls for up to 25 s. 202 `{status:"pending"}`, 200 `{status:"ready", bot:{id,username}, sealed:{alg,epk,nonce,ciphertext}}` (once), 404 `{error:"not_found"}` (unknown, expired, used or wrong secret: the same reply every time), 502 + `Retry-After` if Telegram failed (the pairing stays claimable) |
| POST | `/telegram/webhook` | `X-Telegram-Bot-Api-Secret-Token` | Always 200 once the secret matches. 401 without it |
| GET | `/healthz` | none | `{ok:true}` |

## Limits (src/app.js `LIMITS`)
- A pairing lives 10 minutes.
- A claim long-poll lasts 25 s.
- At most 1,000 pending pairings and 200 open long-polls (429 + `Retry-After` beyond that).
- Request bodies: 2 KB for pairings, 64 KB for the webhook.
- The sweeper runs every 30 s.

## Logs
One JSON line per event: `pairing_created`, `pairing_matched`, `update_unmatched`, `handoff_ok`, `handoff_aborted`, `handoff_failed {code}`, `pairings_expired {count}`, `webhook_rejected`. They contain counts and Telegram error codes only. They never contain tokens, claim secrets, pairing ids, Telegram user ids or bot usernames (tested).

## Not built on purpose
- No database and no disk writes. A restart drops pending pairings, and the app simply starts a new one.
- No getUpdates loop: the webhook lets the host scale to zero.
- No `/start` fallback flow (see the design, §4).
- No `setManagedBotAccessSettings` call (an owner decision).
- No multi-instance support: run exactly **one** instance.

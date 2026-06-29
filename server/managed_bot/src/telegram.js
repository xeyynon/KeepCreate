// Minimal Bot API client for the manager bot. The request URL contains the
// manager token, so errors NEVER carry the URL, the cause, or the response body:
// only the method name and Telegram's numeric error_code.

export class TelegramError extends Error {
  constructor(method, code) {
    super(`telegram ${method} failed (${code})`);
    this.method = method;
    this.code = code;
  }
}

export function createTelegram({ token, apiBase = 'https://api.telegram.org', timeoutMs = 10_000, fetchImpl = fetch }) {
  async function call(method, params) {
    let res;
    try {
      res = await fetchImpl(`${apiBase}/bot${token}/${method}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(params),
        signal: AbortSignal.timeout(timeoutMs),
      });
    } catch {
      throw new TelegramError(method, 'network');
    }
    let body;
    try {
      body = await res.json();
    } catch {
      throw new TelegramError(method, `http_${res.status}`);
    }
    if (!body || body.ok !== true) throw new TelegramError(method, Number.isInteger(body?.error_code) ? body.error_code : `http_${res.status}`);
    return body.result;
  }

  return {
    // Bot API 9.6: returns the managed bot's token as a String.
    getManagedBotToken: (botUserId) => call('getManagedBotToken', { user_id: botUserId }),
    setWebhook: (url, secretToken) =>
      call('setWebhook', { url, secret_token: secretToken, allowed_updates: ['managed_bot'], max_connections: 5 }),
  };
}

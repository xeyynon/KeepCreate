// Reads and validates env. Errors name the variable, never its value.

export class ConfigError extends Error {}

const RULES = {
  MANAGER_BOT_TOKEN: { required: true, re: /^\d{1,20}:[A-Za-z0-9_-]{20,100}$/ },
  MANAGER_BOT_USERNAME: { required: true, re: /^[A-Za-z][A-Za-z0-9_]{1,28}bot$/i },
  // Telegram allows 1-256 chars of [A-Za-z0-9_-]; we require at least 32 so it can't be guessed.
  WEBHOOK_SECRET: { required: true, re: /^[A-Za-z0-9_-]{32,256}$/ },
  PORT: { required: false, re: /^\d{1,5}$/ },
  PUBLIC_URL: { required: false, re: /^https:\/\/[A-Za-z0-9.-]+(:\d{1,5})?(\/[A-Za-z0-9._~/-]*)?$/ },
  // e.g. "fly-client-ip" or "x-forwarded-for" when behind the host's proxy. Unset = socket address.
  CLIENT_IP_HEADER: { required: false, re: /^[A-Za-z0-9-]{1,64}$/ },
};

export function loadConfig(env) {
  const bad = [];
  for (const [name, rule] of Object.entries(RULES)) {
    const v = env[name];
    if (v === undefined || v === '') {
      if (rule.required) bad.push(`${name} is not set`);
    } else if (!rule.re.test(v)) {
      bad.push(`${name} has an invalid format`);
    }
  }
  const port = env.PORT ? Number(env.PORT) : 8080;
  if (!(Number.isInteger(port) && port >= 1 && port <= 65535)) bad.push('PORT must be 1-65535');
  if (bad.length) throw new ConfigError(bad.join('; '));
  return Object.freeze({
    managerBotToken: env.MANAGER_BOT_TOKEN,
    managerBotUsername: env.MANAGER_BOT_USERNAME,
    webhookSecret: env.WEBHOOK_SECRET,
    port,
    publicUrl: env.PUBLIC_URL ? env.PUBLIC_URL.replace(/\/+$/, '') : null,
    clientIpHeader: env.CLIENT_IP_HEADER ? env.CLIENT_IP_HEADER.toLowerCase() : null,
  });
}

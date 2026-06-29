// Entry point. Env: see README.md. Never prints env values.
import http from 'node:http';
import { loadConfig, ConfigError } from './config.js';
import { createTelegram } from './telegram.js';
import { createApp } from './app.js';

// One JSON line per event. Fields are counts and short codes only (no ids, tokens, usernames).
const log = (event, fields = {}) => console.log(JSON.stringify({ t: new Date().toISOString(), event, ...fields }));

let config;
try {
  config = loadConfig(process.env);
} catch (err) {
  console.error(err instanceof ConfigError ? `config: ${err.message}` : 'config: unreadable');
  process.exit(1); // fail closed
}

const telegram = createTelegram({ token: config.managerBotToken });
const app = createApp({ config, telegram, log });
const server = http.createServer(app.handler);
server.listen(config.port, () => log('listening', { port: config.port }));

if (config.publicUrl) {
  telegram
    .setWebhook(`${config.publicUrl}/telegram/webhook`, config.webhookSecret)
    .then(() => log('webhook_set', {}))
    .catch((err) => log('webhook_set_failed', { code: String(err.code ?? 'error') }));
}

process.on('SIGTERM', () => {
  app.stop();
  server.close(() => process.exit(0));
});

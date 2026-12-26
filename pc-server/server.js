'use strict';

// Локальный HTTP-сервис для выключения/перезагрузки ПК по команде Джарвиса (YaJarvis).
// Слушает LAN, проверяет токен и подсеть, выполняет shutdown.exe.

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn } = require('child_process');

const ROOT = __dirname;
const CONFIG_PATH = path.join(ROOT, 'config.json');
const LOG_DIR = path.join(ROOT, 'logs');
const LOG_PATH = path.join(LOG_DIR, 'power.log');
const PID_PATH = path.join(ROOT, 'server.pid');

function loadConfig() {
  const raw = fs.readFileSync(CONFIG_PATH, 'utf8').replace(/^\uFEFF/, '');
  const c = JSON.parse(raw);
  return {
    port: Number(c.port) || 8765,
    token: String(c.token || ''),
    allowCidr: String(c.allowCidr || '192.168.0.0/24'),
    dryRun: c.dryRun === true,
    shutdownDelaySec: Number.isFinite(Number(c.shutdownDelaySec))
      ? Math.max(0, Math.min(300, Math.floor(Number(c.shutdownDelaySec))))
      : 5,
  };
}

let config = loadConfig();
// Защита от дублей: плагин может вызвать команду дважды подряд за один голосовой ход.
let lastSchedule = null;

function log(...args) {
  try {
    fs.mkdirSync(LOG_DIR, { recursive: true });
    const line = `${new Date().toISOString()} ${args.join(' ')}\n`;
    fs.appendFileSync(LOG_PATH, line, 'utf8');
  } catch (_) {
    // логирование не должно ронять сервис
  }
}

function ipToInt(ip) {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(ip);
  if (!m) return null;
  const parts = m.slice(1).map(Number);
  if (parts.some((n) => n < 0 || n > 255)) return null;
  return ((parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]) >>> 0;
}

function normalizeIp(addr) {
  if (!addr) return '';
  if (addr.startsWith('::ffff:')) return addr.slice(7);
  return addr;
}

function inCidr(ip, cidr) {
  const [base, bitsRaw] = String(cidr).split('/');
  const bits = Number(bitsRaw);
  const ipInt = ipToInt(ip);
  const baseInt = ipToInt(base);
  if (ipInt === null || baseInt === null || !Number.isInteger(bits) || bits < 0 || bits > 32) return false;
  if (bits === 0) return true;
  const mask = (0xffffffff << (32 - bits)) >>> 0;
  return (ipInt & mask) === (baseInt & mask);
}

function isAllowed(ip) {
  if (ip === '127.0.0.1' || ip === '::1') return true;
  return inCidr(ip, config.allowCidr);
}

function tokenOk(header) {
  if (!config.token || typeof header !== 'string' || header.length === 0) return false;
  const a = crypto.createHash('sha256').update(header).digest();
  const b = crypto.createHash('sha256').update(config.token).digest();
  return crypto.timingSafeEqual(a, b);
}

function send(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

function runShutdown(args) {
  return new Promise((resolve) => {
    const child = spawn('shutdown.exe', args, { windowsHide: true });
    let stderr = '';
    child.stderr.on('data', (d) => { stderr += d.toString(); });
    child.on('error', (err) => resolve({ code: -1, stderr: String(err) }));
    child.on('close', (code) => resolve({ code, stderr: stderr.trim() }));
  });
}

async function handleAction(action, res, remote) {
  const delay = config.shutdownDelaySec;
  if (action === 'status' || action === 'ping') {
    return send(res, 200, {
      ok: true,
      service: 'jarvis-pc-power',
      dryRun: config.dryRun,
      shutdownDelaySec: delay,
      time: new Date().toISOString(),
    });
  }
  if (action === 'shutdown' || action === 'restart') {
    const verb = action === 'shutdown' ? 'выключение' : 'перезагрузка';
    if (config.dryRun) {
      log(`DRY-RUN ${action} from ${remote} (delay=${delay}s)`);
      return send(res, 200, {
        ok: true,
        dryRun: true,
        action,
        delaySec: delay,
        message: `Тестовый режим: ${verb} не выполнено`,
      });
    }
    const now = Date.now();
    if (lastSchedule && lastSchedule.action === action && now - lastSchedule.at < 3000) {
      log(`DUPLICATE ${action} from ${remote} ignored`);
      return send(res, 200, { ok: true, action, delaySec: delay, duplicate: true });
    }
    const flag = action === 'shutdown' ? '/s' : '/r';
    const comment = action === 'shutdown'
      ? 'Выключение по команде голосового помощника'
      : 'Перезагрузка по команде голосового помощника';
    lastSchedule = { action, at: now };
    const result = await runShutdown([flag, '/t', String(delay), '/c', comment]);
    if (result.code === 0) {
      log(`${action} scheduled from ${remote} (delay=${delay}s)`);
      return send(res, 200, { ok: true, action, delaySec: delay });
    }
    lastSchedule = null;
    log(`${action} FAILED from ${remote}: code=${result.code} ${result.stderr}`);
    return send(res, 500, { ok: false, error: `shutdown.exe завершился с кодом ${result.code}`, stderr: result.stderr });
  }
  if (action === 'abort') {
    if (config.dryRun) {
      log(`DRY-RUN abort from ${remote}`);
      return send(res, 200, { ok: true, dryRun: true, aborted: false, message: 'Тестовый режим' });
    }
    const result = await runShutdown(['/a']);
    lastSchedule = null;
    if (result.code === 0) {
      log(`abort from ${remote}`);
      return send(res, 200, { ok: true, aborted: true });
    }
    // 1116 — не запланировано выключение
    if (result.code === 1116) {
      return send(res, 200, { ok: true, aborted: false, message: 'Выключение не запланировано' });
    }
    log(`abort FAILED from ${remote}: code=${result.code} ${result.stderr}`);
    return send(res, 500, { ok: false, error: `shutdown.exe /a завершился с кодом ${result.code}`, stderr: result.stderr });
  }
  return send(res, 404, { ok: false, error: 'Неизвестное действие' });
}

const server = http.createServer((req, res) => {
  const remote = normalizeIp(req.socket.remoteAddress);
  if (!isAllowed(remote)) {
    log(`DENY ${remote} ${req.method} ${req.url}`);
    return send(res, 403, { ok: false, error: 'Доступ только из локальной сети' });
  }
  if (!tokenOk(req.headers['x-token'])) {
    log(`AUTH FAIL ${remote} ${req.method} ${req.url}`);
    return send(res, 401, { ok: false, error: 'Неверный токен' });
  }
  let pathname = '/';
  try {
    pathname = new URL(req.url, 'http://localhost').pathname;
  } catch (_) {
    return send(res, 400, { ok: false, error: 'Некорректный URL' });
  }
  const action = pathname.replace(/^\/+/, '').replace(/\/+$/, '').toLowerCase();
  const isRead = action === 'ping' || action === 'status';
  if (isRead) {
    if (req.method !== 'GET' && req.method !== 'POST') return send(res, 405, { ok: false, error: 'Метод не поддерживается' });
  } else if (req.method !== 'POST') {
    return send(res, 405, { ok: false, error: 'Метод не поддерживается' });
  }
  // тело запроса не используется, но впитываем, чтобы соединение закрылось корректно
  req.resume();
  handleAction(action, res, remote).catch((err) => {
    log(`ERROR ${action} from ${remote}: ${err && err.stack ? err.stack : err}`);
    if (!res.headersSent) send(res, 500, { ok: false, error: String(err) });
  });
});

server.on('error', (err) => {
  log(`SERVER ERROR: ${err && err.stack ? err.stack : err}`);
  process.exitCode = 1;
});

server.listen(config.port, '0.0.0.0', () => {
  try { fs.writeFileSync(PID_PATH, String(process.pid), 'utf8'); } catch (_) {}
  log(`START pid=${process.pid} port=${config.port} allow=${config.allowCidr} dryRun=${config.dryRun} delay=${config.shutdownDelaySec}s`);
});

function shutdown() {
  try { fs.unlinkSync(PID_PATH); } catch (_) {}
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 1000).unref();
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

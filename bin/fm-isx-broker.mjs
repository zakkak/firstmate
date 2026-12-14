#!/usr/bin/env node
// fm-isx-broker.mjs - the shared isx MCP session of an isx coordinator, and
// the local client that reaches it. bin/fm-isx-mcp.sh owns the shell-facing
// CLI, the broker's start and stop, and the exit-status contract; this file
// owns the session and the local protocol. docs/isx-backend.md owns the
// operator contract.
//
// Why a broker: isx serves ONE MCP session per caller instance, and a new
// `initialize` ends the previous session's process with every call still
// running on it. One session carries any number of concurrent calls, matched
// by JSON-RPC id (the isx proxy's McpBridge answers each POST with its own
// response), so one long-lived process holds the session and every Firstmate
// call in the coordinator rides it concurrently.
//
// Usage (environment set by bin/fm-isx-mcp.sh):
//   fm-isx-broker.mjs serve <broker-dir>
//     Listen on <broker-dir>/s (a unix socket) and hold the session. Writes
//     <broker-dir>/pid once listening. The directory is an argument so a
//     process listing names which broker a process is.
//   fm-isx-broker.mjs call <tool>
//     One call through a running broker, its arguments JSON on stdin. Exit 0 with the answer, 3 with an
//     isx refusal, 4 when the call could not be completed, 5 when no broker
//     listens (bin/fm-isx-mcp.sh then starts one and calls again).
//
// Local protocol: one JSON line {"tool","arguments"} per connection, answered
// by one JSON line {"status":0|3|4, "out"?, "message"?}.
//
// Session: MCP Streamable HTTP (protocol 2025-03-26) to $FM_ISX_MCP_URL, each
// request carrying X-Isx-Instance-Secret read from $FM_ISX_MCP_SECRET_FILE at
// request time, because the secret rotates on every instance start. TLS is
// verified against node's roots plus the system bundle the isx proxy's CA is
// bound into. Plain http is accepted for a loopback host only (the tests).
// The broker initializes at start and again whenever the session is gone
// (404, or the bridge's "initialize again" error), one initialize at a time.
// A call whose answer was lost with its session is sent again only when it
// cannot act twice: a read-only or idempotent tool, or one carrying an
// idempotency_key. Any other lost call reports exit 4 saying it may have run.
// A task-scoped tool answered not_found within a minute of initialize is
// retried FM_ISX_MCP_NOT_FOUND_RETRIES times (default 5) a second apart,
// because a new session takes the coordinator's tasks back in the background.
//
// Notifications: the broker asks for isx/task_changed and holds the session's
// GET stream. Each notification writes $FM_ISX_BROKER_DIR/changed/<task-id>
// (the notification's params as one JSON line); every new session writes
// changed/.all with the epoch second, because notifications sent to an ended
// session are lost. bin/backends/isx.sh consumes both.
//
// Lifetime: the broker exits, ending its session, after FM_ISX_BROKER_IDLE
// seconds (default 1800) with no local call, on SIGTERM, SIGINT, or SIGHUP.
// FM_ISX_MCP_TIMEOUT bounds a local client's wait in seconds (default 900).

import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import path from 'node:path';
import tls from 'node:tls';

const [verb, ...rest] = process.argv.slice(2);
const DIR = (verb === 'serve' ? rest[0] : process.env.FM_ISX_BROKER_DIR) || '';
const URL_TEXT = process.env.FM_ISX_MCP_URL || 'https://mcp.isx.internal/mcp';
const SECRET_FILE = process.env.FM_ISX_MCP_SECRET_FILE || '/run/isx/instance-secret';
const IDLE_SECONDS = Number(process.env.FM_ISX_BROKER_IDLE || 1800);
const NOT_FOUND_RETRIES = Number(process.env.FM_ISX_MCP_NOT_FOUND_RETRIES || 5);
const CLIENT_TIMEOUT = Number(process.env.FM_ISX_MCP_TIMEOUT || 900);
const PROTOCOL = '2025-03-26';
const NOTIFICATION = 'isx/task_changed';

// Tools that can be sent again after a lost answer: they change nothing, or a
// second call finds the first one's result (cancel answers wrong_state,
// destroy answers not_found).
const RETRY_SAFE = new Set([
  'list_templates', 'list_instances', 'task_status', 'task_result',
  'instance_activity', 'get_diff', 'cancel_task', 'destroy_instance',
]);
const TASK_SCOPED = new Set([
  'task_status', 'task_result', 'send_message', 'cancel_task', 'get_diff',
  'wait_any', 'reclaim_task',
]);

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const log = (line) => process.stderr.write(`${new Date().toISOString()} ${line}\n`);

// --- client -----------------------------------------------------------------

function clientCall(tool, argsText) {
  let args;
  try {
    args = JSON.parse(argsText);
  } catch {
    process.stderr.write(`error: isx ${tool} arguments are not JSON\n`);
    process.exit(2);
  }
  const sock = path.join(DIR, 's');
  let connected = false;
  let answered = false;
  let buf = '';
  const conn = net.createConnection(sock);
  const timer = setTimeout(() => {
    process.stderr.write(`error: isx ${tool}: no answer within ${CLIENT_TIMEOUT}s\n`);
    process.exit(4);
  }, CLIENT_TIMEOUT * 1000);
  conn.setEncoding('utf8');
  conn.on('connect', () => {
    connected = true;
    conn.write(`${JSON.stringify({ tool, arguments: args })}\n`);
  });
  conn.on('data', (chunk) => {
    buf += chunk;
    const nl = buf.indexOf('\n');
    if (nl < 0) return;
    answered = true;
    clearTimeout(timer);
    let reply;
    try {
      reply = JSON.parse(buf.slice(0, nl));
    } catch {
      process.stderr.write(`error: isx ${tool}: the broker's answer is not JSON\n`);
      process.exit(4);
    }
    if (reply.status === 0) {
      process.stdout.write(`${JSON.stringify(reply.out)}\n`);
      process.exit(0);
    }
    if (reply.status === 3) {
      process.stdout.write(`${JSON.stringify(reply.out)}\n`);
      process.stderr.write(`error: isx ${tool} refused: ${reply.out.error}: ${reply.out.message}\n`);
      process.exit(3);
    }
    process.stderr.write(`error: isx ${tool}: ${reply.message || 'the call could not be completed'}\n`);
    process.exit(4);
  });
  conn.on('error', (err) => {
    if (!connected && (err.code === 'ENOENT' || err.code === 'ECONNREFUSED')) process.exit(5);
    if (answered) return;
    process.stderr.write(`error: isx ${tool}: the broker connection failed: ${err.message}\n`);
    process.exit(4);
  });
  conn.on('close', () => {
    if (answered || !connected) return;
    process.stderr.write(`error: isx ${tool}: the broker ended before answering; the call may have run\n`);
    process.exit(4);
  });
}

// --- transport --------------------------------------------------------------

const target = new URL(URL_TEXT);
const isLoopback = ['127.0.0.1', 'localhost', '[::1]', '::1'].includes(target.hostname);
const transport = target.protocol === 'https:' ? https : http;
const agent = new transport.Agent({ keepAlive: true });

function systemCa() {
  if (target.protocol !== 'https:' || process.env.NODE_EXTRA_CA_CERTS) return undefined;
  const candidates = [
    process.env.SSL_CERT_FILE, process.env.CURL_CA_BUNDLE,
    '/etc/ssl/certs/ca-certificates.crt', '/etc/pki/tls/certs/ca-bundle.crt',
    '/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem', '/etc/ssl/cert.pem',
  ];
  for (const file of candidates) {
    if (!file) continue;
    try {
      return [...tls.rootCertificates, fs.readFileSync(file, 'utf8')];
    } catch {
      // next candidate
    }
  }
  return undefined;
}
const CA = systemCa();

// A failed exchange: `sent` is false only when the request never left this
// host (no connection), so the server cannot have acted on it.
class Lost extends Error {
  constructor(message, sent = true) {
    super(message);
    this.sent = sent;
  }
}
const NOT_SENT = new Set(['ECONNREFUSED', 'ENOTFOUND', 'EAI_AGAIN', 'EHOSTUNREACH', 'ENETUNREACH']);

function secret() {
  return fs.readFileSync(SECRET_FILE, 'utf8').trim();
}

// One HTTP exchange. Resolves {status, headers, res} once headers arrive.
function exchange(method, sid, body) {
  return new Promise((resolve, reject) => {
    let key;
    try {
      key = secret();
    } catch (err) {
      reject(new Error(`cannot read the instance secret ${SECRET_FILE}: ${err.code || err.message}`));
      return;
    }
    const headers = {
      Accept: method === 'GET' ? 'text/event-stream' : 'application/json, text/event-stream',
      'X-Isx-Instance-Secret': key,
    };
    if (sid) headers['Mcp-Session-Id'] = sid;
    let payload;
    if (body !== undefined) {
      payload = Buffer.from(JSON.stringify(body));
      headers['Content-Type'] = 'application/json';
      headers['Content-Length'] = payload.length;
    }
    const req = transport.request(target, { method, headers, agent, ca: CA }, (res) => {
      resolve({ status: res.statusCode, headers: res.headers, res });
    });
    // The bridge sends a comment every 30 s while a call runs, so two minutes
    // of silence is a dead connection, not a long call.
    req.setTimeout(150000, () => req.destroy(new Lost('the connection went silent')));
    req.on('error', (err) => reject(err instanceof Lost ? err : new Lost(err.message, !NOT_SENT.has(err.code))));
    if (payload) req.write(payload);
    req.end();
  });
}

// Read SSE events from res, calling onMessage(parsed) for each JSON data
// payload; onMessage returns true to stop reading. Resolves when it stopped,
// rejects with Lost when the stream ended first.
function readEvents(res, onMessage) {
  return new Promise((resolve, reject) => {
    let buf = '';
    let data = [];
    let done = false;
    const finish = (fn, arg) => {
      if (done) return;
      done = true;
      fn(arg);
    };
    res.setEncoding('utf8');
    res.on('data', (chunk) => {
      buf += chunk;
      let nl;
      while (!done && (nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl).replace(/\r$/, '');
        buf = buf.slice(nl + 1);
        if (line === '') {
          if (data.length) {
            const text = data.join('\n');
            data = [];
            let message;
            try {
              message = JSON.parse(text);
            } catch {
              continue;
            }
            if (onMessage(message)) {
              finish(resolve);
              res.destroy();
            }
          }
        } else if (line.startsWith('data:')) {
          data.push(line.slice(5).replace(/^ /, ''));
        }
      }
    });
    res.on('end', () => finish(reject, new Lost('the stream ended without an answer')));
    res.on('close', () => finish(reject, new Lost('the stream closed without an answer')));
    res.on('error', (err) => finish(reject, new Lost(err.message)));
  });
}

function readBody(res) {
  return new Promise((resolve, reject) => {
    let text = '';
    res.setEncoding('utf8');
    res.on('data', (chunk) => { text += chunk; });
    res.on('end', () => resolve(text));
    res.on('error', (err) => reject(new Lost(err.message)));
  });
}

// POST one JSON-RPC request; resolves {status, headers, message?}.
async function rpc(sid, body) {
  const { status, headers, res } = await exchange('POST', sid, body);
  if (status !== 200) {
    const text = await readBody(res).catch(() => '');
    return { status, headers, text };
  }
  let message;
  if (String(headers['content-type'] || '').includes('text/event-stream')) {
    await readEvents(res, (m) => {
      if (m && m.id === body.id && ('result' in m || 'error' in m)) {
        message = m;
        return true;
      }
      if (m && m.method) notification(m);
      return false;
    });
  } else {
    const parsed = JSON.parse(await readBody(res));
    message = Array.isArray(parsed) ? parsed.find((m) => m.id === body.id) : parsed;
    if (!message) throw new Lost('the answer did not carry the request id');
  }
  return { status, headers, message };
}

async function notify(sid, method) {
  const { res } = await exchange('POST', sid, { jsonrpc: '2.0', method });
  res.resume();
}

// --- session ------------------------------------------------------------------

let nextId = 1;
let session = null;
let initializing = null;
let lastStreamReinit = 0;
let stopping = false;

function markerDir() {
  const dir = path.join(DIR, 'changed');
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  return dir;
}

function writeMarker(name, text) {
  const dir = markerDir();
  const tmp = path.join(dir, `.${name}.${process.pid}.tmp`);
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, path.join(dir, name));
}

function notification(message) {
  if (message.method !== `notifications/${NOTIFICATION}`) return;
  const params = message.params || {};
  const task = String(params.task_id || '');
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(task)) return;
  try {
    writeMarker(task, `${JSON.stringify(params)}\n`);
  } catch (err) {
    log(`could not record a change for ${task}: ${err.message}`);
  }
}

async function initialize() {
  const id = nextId++;
  const answer = await rpc(null, {
    jsonrpc: '2.0',
    id,
    method: 'initialize',
    params: {
      protocolVersion: PROTOCOL,
      capabilities: { experimental: { [NOTIFICATION]: {} } },
      clientInfo: { name: 'firstmate-isx-broker', version: '1' },
    },
  });
  if (answer.status !== 200) throw new Error(`initialize answered HTTP ${answer.status}: ${(answer.text || '').trim()}`);
  const sid = answer.headers['mcp-session-id'];
  if (!sid) throw new Error('initialize answered without an Mcp-Session-Id');
  if (answer.message.error) throw new Error(`initialize failed: ${answer.message.error.message}`);
  await notify(sid, 'notifications/initialized');
  const opened = { id: sid, initAt: Date.now(), stream: null };
  session = opened;
  log(`session ${sid} initialized`);
  try {
    writeMarker('.all', `${Math.floor(Date.now() / 1000)}\n`);
  } catch (err) {
    log(`could not record the new session: ${err.message}`);
  }
  openStream(opened);
  return opened;
}

function ensureSession() {
  if (session) return Promise.resolve(session);
  if (!initializing) {
    initializing = initialize().finally(() => { initializing = null; });
  }
  return initializing;
}

function invalidate(gone) {
  if (session === gone) {
    session = null;
    if (gone.stream) gone.stream.destroy();
    log(`session ${gone.id} ended`);
  }
}

async function openStream(s) {
  if (stopping || session !== s || s.stream) return;
  let opened;
  try {
    opened = await exchange('GET', s.id);
  } catch (err) {
    setTimeout(() => openStream(s), 2000);
    return;
  }
  if (opened.status === 404) {
    opened.res.resume();
    invalidate(s);
    // Notifications need a live session even while no call arrives; a lost
    // session is taken back at most twice a minute.
    const wait = Math.max(0, lastStreamReinit + 30000 - Date.now());
    setTimeout(() => {
      if (stopping || session) return;
      lastStreamReinit = Date.now();
      ensureSession().catch((err) => log(`could not initialize: ${err.message}`));
    }, wait);
    return;
  }
  if (opened.status !== 200) {
    opened.res.resume();
    setTimeout(() => openStream(s), 5000);
    return;
  }
  s.stream = opened.res;
  readEvents(opened.res, (m) => {
    if (m && m.method) notification(m);
    return false;
  }).catch(() => {
    s.stream = null;
    if (!stopping && session === s) setTimeout(() => openStream(s), 1000);
  });
}

function textOf(result) {
  return (result.content || []).filter((c) => c && c.type === 'text').map((c) => c.text).join('\n');
}

async function callTool(tool, args) {
  const retrySafe = RETRY_SAFE.has(tool) || typeof (args || {}).idempotency_key === 'string';
  let sends = 0;
  let notFound = 0;
  for (;;) {
    let s;
    try {
      s = await ensureSession();
    } catch (err) {
      return { status: 4, message: `the isx MCP server could not be reached: ${err.message}` };
    }
    sends += 1;
    const id = nextId++;
    let answer;
    try {
      answer = await rpc(s.id, { jsonrpc: '2.0', id, method: 'tools/call', params: { name: tool, arguments: args } });
    } catch (err) {
      if ((retrySafe || err.sent === false) && sends < 4) {
        await sleep(500);
        continue;
      }
      if (err.sent === false) return { status: 4, message: `the isx MCP server could not be reached: ${err.message}` };
      return { status: 4, message: `the answer was lost (${err.message}); the call may have run` };
    }
    if (answer.status === 404) {
      // Refused unread: the session is gone, nothing ran.
      invalidate(s);
      if (sends < 4) continue;
      return { status: 4, message: 'the isx session kept ending before the call could be sent' };
    }
    if (answer.status !== 200) {
      return { status: 4, message: `the isx MCP server answered HTTP ${answer.status}: ${(answer.text || '').trim()}` };
    }
    const message = answer.message;
    if (message.error) {
      const text = String(message.error.message || '');
      if (/initialize again/.test(text)) {
        invalidate(s);
        // "has ended" answers a call the bridge never passed on, so even an
        // unsafe call can be sent again; "ended before answering" may have run.
        if ((retrySafe || /has ended/.test(text)) && sends < 4) continue;
        return { status: 4, message: `the isx session ended before answering ${tool}; the call may have run` };
      }
      return { status: 3, out: { error: 'protocol', message: String(message.error.message || 'JSON-RPC error') } };
    }
    const result = message.result || {};
    if (result.isError) {
      const meta = (result._meta || {})['dev.incusspawn/error'] || {};
      const code = meta.code || 'refused';
      if (code === 'not_found' && TASK_SCOPED.has(tool) && Date.now() - s.initAt < 60000 && notFound < NOT_FOUND_RETRIES) {
        notFound += 1;
        sends -= 1;
        await sleep(1000);
        continue;
      }
      return { status: 3, out: { error: code, message: meta.message || textOf(result) || 'refused' } };
    }
    return { status: 0, out: result.structuredContent || { text: textOf(result) } };
  }
}

// --- server -------------------------------------------------------------------

let inFlight = 0;
let lastCall = Date.now();
let server;

async function shutdown(code) {
  if (stopping) return;
  stopping = true;
  if (server) server.close();
  const sock = path.join(DIR, 's');
  const pidFile = path.join(DIR, 'pid');
  try {
    if (fs.readFileSync(pidFile, 'utf8').trim() === String(process.pid)) {
      fs.rmSync(pidFile, { force: true });
      fs.rmSync(sock, { force: true });
    }
  } catch {
    // already gone
  }
  const s = session;
  session = null;
  if (s) {
    if (s.stream) s.stream.destroy();
    await Promise.race([
      exchange('DELETE', s.id).then(({ res }) => res.resume()).catch(() => {}),
      sleep(3000),
    ]);
  }
  process.exit(code);
}

function serve() {
  const sock = path.join(DIR, 's');
  fs.rmSync(sock, { force: true });
  server = net.createServer((conn) => {
    let buf = '';
    let started = false;
    conn.setEncoding('utf8');
    conn.on('error', () => {});
    conn.on('data', (chunk) => {
      if (started) return;
      buf += chunk;
      const nl = buf.indexOf('\n');
      if (nl < 0) return;
      started = true;
      let request;
      try {
        request = JSON.parse(buf.slice(0, nl));
      } catch {
        conn.end(`${JSON.stringify({ status: 4, message: 'the request is not JSON' })}\n`);
        return;
      }
      const tool = String(request.tool || '');
      if (!/^[a-z_]{1,64}$/.test(tool) || typeof request.arguments !== 'object' || request.arguments === null) {
        conn.end(`${JSON.stringify({ status: 4, message: 'the request names no tool or carries no arguments object' })}\n`);
        return;
      }
      inFlight += 1;
      lastCall = Date.now();
      callTool(tool, request.arguments)
        .catch((err) => ({ status: 4, message: err.message }))
        .then((reply) => {
          inFlight -= 1;
          lastCall = Date.now();
          conn.end(`${JSON.stringify(reply)}\n`);
        });
    });
  });
  server.on('error', (err) => {
    log(`cannot listen on ${sock}: ${err.message}`);
    process.exit(1);
  });
  server.listen(sock, () => {
    fs.writeFileSync(path.join(DIR, 'pid'), `${process.pid}\n`);
    log(`broker ${process.pid} listening for ${URL_TEXT}`);
    ensureSession().catch((err) => log(`could not initialize: ${err.message}`));
  });
  setInterval(() => {
    if (inFlight === 0 && Date.now() - lastCall > IDLE_SECONDS * 1000) {
      log('idle; ending the session');
      shutdown(0);
    }
  }, Math.min(10000, Math.max(1000, IDLE_SECONDS * 250))).unref();
  for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, () => shutdown(0));
  process.on('unhandledRejection', (err) => log(`unhandled: ${err && err.message}`));
  process.on('uncaughtException', (err) => {
    log(`crashed: ${err.stack || err.message}`);
    process.exit(1);
  });
}

// --- main -----------------------------------------------------------------------

if (!DIR) {
  process.stderr.write('error: no broker directory (serve <dir>, or FM_ISX_BROKER_DIR for call)\n');
  process.exit(2);
}
if (verb === 'call' && rest.length === 1) {
  clientCall(rest[0], fs.readFileSync(0, 'utf8'));
} else if (verb === 'serve' && rest.length === 1) {
  if (target.protocol !== 'https:' && !(target.protocol === 'http:' && isLoopback)) {
    process.stderr.write(`error: ${URL_TEXT} must be https, or http on a loopback host\n`);
    process.exit(2);
  }
  serve();
} else {
  process.stderr.write('usage: fm-isx-broker.mjs serve <broker-dir> | call <tool> (arguments JSON on stdin)\n');
  process.exit(2);
}

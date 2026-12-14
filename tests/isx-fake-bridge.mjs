#!/usr/bin/env node
// tests/isx-fake-bridge.mjs - a fake isx proxy MCP bridge plus the isx tools
// bin/backends/isx.sh calls, for tests/fm-backend-isx.test.sh.
//
// Usage: node tests/isx-fake-bridge.mjs <state-dir>
// Environment: FAKE_SECRET_FILE (the X-Isx-Instance-Secret it accepts),
// FM_ISX_MOCK_REPO (the origin every crew instance clones), and
// FM_ISX_MOCK_REPO_NAME (the clone's directory under the instance home).
// Writes <state-dir>/port once listening on 127.0.0.1.
//
// The HTTP side follows the isx proxy's McpBridge contract: one session at a
// time, a new initialize ends the previous one and answers its pending calls
// with the -32603 "initialize again" error, an unknown session is 404, every
// request is answered as an event stream, notifications go to the GET stream
// or are buffered until one opens, and DELETE ends the session. Calls run
// concurrently. isx/task_changed is sent for every task state transition when
// the client asked for it, read by polling each task's state file the way isx's
// own TaskWatcher polls.
//
// Test hooks under <state-dir>: delay-<tool> (seconds to hold the call before
// it acts; a call whose session ended meanwhile does nothing), fail-<tool> (an
// isx error code to refuse with), calls.log ("<tool> <arguments-json>" per
// call), events.log ("start|end <seq> <tool> <instance>"), sessions.log
// ("initialize <id>" / "end <id>"), and POST /control/end-session, which ends
// the current session as an `isx mcp` exit would.
//
// Instances live under <state-dir>/instances/<name>/root, a fake filesystem
// root: `exec` runs bash locally with `~`, the cwd, and every absolute path in
// its environment mapped under that root, so an instance holds a real clone.

import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const M = process.argv[2];
const HOME_IN = '/home/agentuser';
const REPO = process.env.FM_ISX_MOCK_REPO;
const REPO_NAME = process.env.FM_ISX_MOCK_REPO_NAME || 'proj';
for (const d of ['instances', 'keys', 'tasks']) fs.mkdirSync(path.join(M, d), { recursive: true });

const append = (file, line) => fs.appendFileSync(path.join(M, file), `${line}\n`);
const exists = (p) => fs.existsSync(p);
const read = (p) => fs.readFileSync(p, 'utf8').trim();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let counter = 0;
let seq = 0;

// --- sessions -------------------------------------------------------------------

let current = null;
let sessionCount = 0;

function sse(res, message) {
  res.write(`event: message\ndata: ${JSON.stringify(message)}\n\n`);
}

function endSession(s) {
  if (!s || s.ended) return;
  s.ended = true;
  append('sessions.log', `end ${s.id}`);
  for (const [id, res] of s.pending) {
    sse(res, { jsonrpc: '2.0', id, error: { code: -32603, message: 'isx mcp ended before answering; initialize again' } });
    res.end();
  }
  s.pending.clear();
  if (s.stream) s.stream.end();
  if (current === s) current = null;
}

function emit(message) {
  const s = current;
  if (!s || s.ended || !s.wantsNotifications) return;
  if (s.stream) sse(s.stream, message);
  else s.buffered.push(message);
}

// --- tools ---------------------------------------------------------------------

const ok = (structured) => ({ content: [{ type: 'text', text: JSON.stringify(structured) }], isError: false, structuredContent: structured });
const refuse = (code, message) => ({ content: [{ type: 'text', text: message }], isError: true, _meta: { 'dev.incusspawn/error': { code, message } } });
const rootOf = (inst) => path.join(M, 'instances', inst, 'root');
const taskDir = (t) => path.join(M, 'tasks', t);

function mapPath(root, p) {
  if (p === '~') return root + HOME_IN;
  if (p.startsWith('~/')) return `${root}${HOME_IN}/${p.slice(2)}`;
  if (p.startsWith('/')) return root + p;
  return `${root}${HOME_IN}/${p}`;
}

function taskJson(t) {
  return {
    task_id: t,
    state: read(path.join(taskDir(t), 'state')),
    instance: read(path.join(taskDir(t), 'instance')),
    run: Number(read(path.join(taskDir(t), 'run'))),
    last_activity: '2026-01-01T00:00:00Z',
  };
}

function runExec(a) {
  return new Promise((resolve) => {
    const root = rootOf(a.instance);
    const cwd = mapPath(root, a.cwd || '~');
    if (!exists(cwd)) {
      resolve(ok({ exit_code: 1, stdout: '', stderr: 'no such directory', truncated: false, timed_out: false }));
      return;
    }
    const env = { ...process.env, HOME: root + HOME_IN, TMPDIR: path.join(root, 'tmp') };
    for (const [k, v] of Object.entries(a.env || {})) {
      env[k] = typeof v === 'string' && v.startsWith('/') && !v.startsWith(root) ? root + v : String(v);
    }
    const child = spawn('bash', ['-c', a.command], { cwd, env });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    child.on('close', (code) => resolve(ok({ exit_code: code, stdout, stderr, truncated: false, timed_out: false })));
    child.stdin.on('error', () => {});
    child.stdin.end(a.stdin || '');
  });
}

async function tool(name, a) {
  switch (name) {
    case 'list_templates':
      return ok(JSON.parse(fs.readFileSync(path.join(M, 'templates.json'), 'utf8')));
    case 'create_instance': {
      const key = a.idempotency_key || '';
      const keyFile = path.join(M, 'keys', key);
      if (key && exists(keyFile) && exists(rootOf(read(keyFile)))) {
        return ok({ instance: read(keyFile), replayed: true, supports_delegate: true });
      }
      counter += 1;
      const inst = `mcp-${a.template}-${a.name_hint || 'task'}-${counter}`;
      const root = rootOf(inst);
      fs.mkdirSync(root + HOME_IN, { recursive: true });
      fs.mkdirSync(path.join(root, 'tmp'), { recursive: true });
      const clone = `${root}${HOME_IN}/${REPO_NAME}`;
      spawnSync('git', ['clone', '-q', REPO, clone]);
      spawnSync('git', ['-C', clone, 'config', 'user.email', 'crew@example.invalid']);
      spawnSync('git', ['-C', clone, 'config', 'user.name', 'crew']);
      if (key) fs.writeFileSync(keyFile, inst);
      return ok({ instance: inst, template: a.template, workdir: `~/${REPO_NAME}`, supports_delegate: true, replayed: false });
    }
    case 'exec':
      if (!exists(rootOf(a.instance))) return refuse('not_found', `no instance ${a.instance}`);
      return runExec(a);
    case 'delegate': {
      const key = a.idempotency_key || '';
      const keyFile = path.join(M, 'keys', key);
      if (key && exists(keyFile) && exists(taskDir(read(keyFile)))) {
        const t = read(keyFile);
        return ok({ task_id: t, instance: read(path.join(taskDir(t), 'instance')), kind: 'agent', run: 1, replayed: true });
      }
      if (!exists(rootOf(a.instance))) return refuse('not_found', `no instance ${a.instance}`);
      counter += 1;
      const t = `t${counter}-mock`;
      fs.mkdirSync(taskDir(t), { recursive: true });
      fs.writeFileSync(path.join(taskDir(t), 'state'), 'running\n');
      fs.writeFileSync(path.join(taskDir(t), 'instance'), `${a.instance}\n`);
      fs.writeFileSync(path.join(taskDir(t), 'run'), '1\n');
      fs.writeFileSync(path.join(taskDir(t), 'args.json'), `${JSON.stringify(a)}\n`);
      if (key) fs.writeFileSync(keyFile, t);
      return ok({ task_id: t, instance: a.instance, kind: 'agent', agent: a.agent, run: 1, replayed: false });
    }
    case 'task_status':
    case 'task_result': {
      const t = a.task_id;
      if (!exists(taskDir(t))) return refuse('not_found', `no task ${t}`);
      if (name === 'task_result') {
        const report = exists(path.join(taskDir(t), 'report')) ? read(path.join(taskDir(t), 'report')) : '';
        return ok({ ...taskJson(t), report, exit_code: 0, is_error: false });
      }
      return ok(taskJson(t));
    }
    case 'send_message': {
      const t = a.task_id;
      if (!exists(taskDir(t))) return refuse('not_found', `no task ${t}`);
      const state = read(path.join(taskDir(t), 'state'));
      if (state === 'running' || state === 'attached') return refuse('wrong_state', `task ${t} is running`);
      fs.appendFileSync(path.join(taskDir(t), 'messages'), `${a.message}\n`);
      fs.writeFileSync(path.join(taskDir(t), 'state'), 'running\n');
      fs.writeFileSync(path.join(taskDir(t), 'run'), `${Number(read(path.join(taskDir(t), 'run'))) + 1}\n`);
      return ok(taskJson(t));
    }
    case 'cancel_task': {
      const t = a.task_id;
      if (!exists(taskDir(t))) return refuse('not_found', `no task ${t}`);
      if (read(path.join(taskDir(t), 'state')) !== 'running') return refuse('wrong_state', `task ${t} is not running`);
      fs.writeFileSync(path.join(taskDir(t), 'state'), 'finished\n');
      return ok({ task_id: t, cancelled: true });
    }
    case 'destroy_instance': {
      const inst = a.instance;
      if (!exists(rootOf(inst))) return refuse('not_found', `no instance ${inst}`);
      fs.rmSync(path.join(M, 'instances', inst), { recursive: true, force: true });
      for (const t of fs.readdirSync(path.join(M, 'tasks'))) {
        const f = path.join(taskDir(t), 'instance');
        if (exists(f) && read(f) === inst) fs.rmSync(taskDir(t), { recursive: true, force: true });
      }
      return ok({ instance: inst, already: false });
    }
    default:
      return refuse('invalid_argument', `unknown tool ${name}`);
  }
}

async function toolCall(s, id, name, a) {
  const n = ++seq;
  append('calls.log', `${name} ${JSON.stringify(a)}`);
  append('events.log', `start ${n} ${name} ${a.instance || a.task_id || '-'}`);
  const delayFile = path.join(M, `delay-${name}`);
  if (exists(delayFile)) await sleep(Number(read(delayFile)) * 1000);
  let result;
  if (s.ended) {
    append('events.log', `abort ${n} ${name}`);
    return;
  }
  const failFile = path.join(M, `fail-${name}`);
  if (exists(failFile)) result = refuse(read(failFile), `injected ${name} failure`);
  else result = await tool(name, a);
  append('events.log', `end ${n} ${name} ${a.instance || a.task_id || '-'}`);
  const res = s.pending.get(id);
  if (!res) return;
  s.pending.delete(id);
  sse(res, { jsonrpc: '2.0', id, result });
  res.end();
}

// --- notifications ---------------------------------------------------------------

const reported = new Map();
setInterval(() => {
  let tasks = [];
  try {
    tasks = fs.readdirSync(path.join(M, 'tasks'));
  } catch {
    return;
  }
  for (const t of tasks) {
    let state;
    try {
      state = read(path.join(taskDir(t), 'state'));
    } catch {
      continue;
    }
    if (reported.get(t) === state) continue;
    reported.set(t, state);
    const j = taskJson(t);
    emit({ jsonrpc: '2.0', method: 'notifications/isx/task_changed', params: { task_id: t, instance: j.instance, run: j.run, state } });
  }
}, 200);

// --- HTTP ------------------------------------------------------------------------

function body(req) {
  return new Promise((resolve) => {
    let text = '';
    req.setEncoding('utf8');
    req.on('data', (d) => { text += d; });
    req.on('end', () => resolve(text));
  });
}

function startEvents(res, headers = {}) {
  res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', ...headers });
}

const server = http.createServer(async (req, res) => {
  if (req.url === '/control/end-session' && req.method === 'POST') {
    endSession(current);
    res.writeHead(200).end('ended\n');
    return;
  }
  if (req.url !== '/mcp') {
    res.writeHead(404).end();
    return;
  }
  if (req.headers['x-isx-instance-secret'] !== read(process.env.FAKE_SECRET_FILE)) {
    res.writeHead(403).end('wrong instance secret\n');
    return;
  }
  const sid = req.headers['mcp-session-id'];
  const s = current && !current.ended && sid === current.id ? current : null;
  if (req.method === 'GET') {
    if (!s) {
      res.writeHead(404).end('no such MCP session; initialize again\n');
      return;
    }
    if (s.stream) s.stream.end();
    s.stream = res;
    startEvents(res);
    res.write(': stream\n\n');
    while (s.buffered.length) sse(res, s.buffered.shift());
    req.on('close', () => { if (s.stream === res) s.stream = null; });
    return;
  }
  if (req.method === 'DELETE') {
    if (s) endSession(s);
    res.writeHead(s ? 200 : 404).end();
    return;
  }
  const message = JSON.parse(await body(req));
  if (message.method === 'initialize' && 'id' in message) {
    endSession(current);
    sessionCount += 1;
    const wants = Boolean(((message.params || {}).capabilities || {}).experimental?.['isx/task_changed']);
    const next = { id: `fake-${sessionCount}`, ended: false, pending: new Map(), stream: null, buffered: [], wantsNotifications: wants };
    current = next;
    append('sessions.log', `initialize ${next.id} notifications=${wants}`);
    startEvents(res, { 'Mcp-Session-Id': next.id });
    sse(res, {
      jsonrpc: '2.0',
      id: message.id,
      result: {
        protocolVersion: '2025-03-26',
        capabilities: { tools: {}, experimental: { 'isx/task_changed': {} } },
        serverInfo: { name: 'isx-fake-bridge', version: '0' },
      },
    });
    res.end();
    return;
  }
  if (!s) {
    res.writeHead(404).end('no such MCP session; initialize again\n');
    return;
  }
  if (!('id' in message)) {
    res.writeHead(202).end();
    return;
  }
  startEvents(res);
  if (message.method === 'tools/call') {
    s.pending.set(message.id, res);
    toolCall(s, message.id, message.params.name, message.params.arguments || {});
    return;
  }
  sse(res, { jsonrpc: '2.0', id: message.id, result: {} });
  res.end();
});

server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(path.join(M, 'port'), `${server.address().port}\n`);
});

// Leave with the test that started this server.
const parent = process.ppid;
setInterval(() => {
  try {
    process.kill(parent, 0);
  } catch {
    process.exit(0);
  }
}, 1000);

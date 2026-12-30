import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  ANTIGRAVITY_LS_ID,
  LS_SERVICE_PREFIX,
  createAntigravityLsBackend as createHostBackend,
  discoverLanguageServer,
  normalizeLsAddress,
  parseConnectFrames,
} from '../agent-host/lib/agents/antigravity-ls.js';
import { createAntigravityLsBackend as createBridgeBackend } from '../bridge/dsh-go-bridge/lib/agents/antigravity-ls.js';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';
import { createAgentCommands as hostCommands, runAgentCommand as hostRun } from '../agent-host/lib/agents/commands.js';
import { createAgentCommands as bridgeCommands, runAgentCommand as bridgeRun } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

function encodeFrame(payload, flags = 0x00) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  const header = Buffer.allocUnsafe(5);
  header[0] = flags;
  header.writeUInt32BE(body.length, 1);
  return Buffer.concat([header, body]);
}

async function readJsonBody(req) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const raw = Buffer.concat(chunks);
  if (raw.length === 0) return {};
  if ((req.headers['content-type'] ?? '').includes('connect+json') && raw.length >= 5) {
    return JSON.parse(raw.subarray(5, 5 + raw.readUInt32BE(1)).toString('utf8'));
  }
  return JSON.parse(raw.toString('utf8'));
}

async function startMockLs(t, { token = 'secret-csrf', streaming = true } = {}) {
  const calls = [];
  const streams = new Set();
  const trajectories = new Map();
  let nextCascade = 0;

  const pushFrame = (cascadeId, payload) => {
    const frame = encodeFrame(payload);
    for (const entry of streams) {
      if (entry.cascadeId === cascadeId) entry.res.write(frame);
    }
  };

  const server = http.createServer(async (req, res) => {
    const gotToken = req.headers['x-codeium-csrf-token'];
    if (token && gotToken !== token) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ code: 'unauthenticated', message: 'bad csrf token' }));
      return;
    }
    const method = req.url?.startsWith(`${LS_SERVICE_PREFIX}/`)
      ? req.url.slice(LS_SERVICE_PREFIX.length + 1)
      : '';
    const body = await readJsonBody(req);
    calls.push({ method, body });

    if (method === 'GetUserStatus') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        userStatus: {
          email: 'dev@example.com',
          ideVersion: '2.42.0',
          cascadeModelConfigData: {
            clientModelConfigs: [
              { modelOrAlias: { model: 'MODEL_GEMINI_LIVE' }, label: 'Gemini Live' },
              { modelOrAlias: { model: 'MODEL_GEMINI_FAST' }, label: 'Gemini Fast' },
            ],
          },
        },
      }));
      return;
    }

    if (method === 'StartCascade') {
      const cascadeId = `cascade-${++nextCascade}`;
      trajectories.set(cascadeId, { status: 'IDLE', steps: [] });
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ cascadeId }));
      return;
    }

    if (method === 'GetAllCascadeTrajectories') {
      const trajectorySummaries = {};
      for (const [id] of trajectories) {
        trajectorySummaries[id] = { summary: `Session ${id}`, lastModifiedTime: new Date().toISOString() };
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ trajectorySummaries }));
      return;
    }

    if (method === 'GetCascadeTrajectory') {
      const state = trajectories.get(body.cascadeId) ?? { status: 'IDLE', steps: [] };
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ status: state.status, trajectory: { steps: state.steps } }));
      return;
    }

    if (method === 'StreamAgentStateUpdates') {
      if (!streaming) {
        res.writeHead(404, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ code: 'unimplemented', message: 'no stream' }));
        return;
      }
      res.writeHead(200, { 'content-type': 'application/connect+json' });
      const entry = { cascadeId: body.cascadeId ?? body.conversationId, res };
      streams.add(entry);
      req.once('close', () => streams.delete(entry));
      return;
    }

    if (method === 'SendUserCascadeMessage') {
      const state = trajectories.get(body.cascadeId) ?? { status: 'IDLE', steps: [] };
      trajectories.set(body.cascadeId, state);
      const userText = body.items?.[0]?.text ?? '';
      state.steps.push({ type: 'USER_INPUT', status: 'DONE', userInput: { userResponse: userText } });
      state.status = 'RUNNING';
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{}');

      queueMicrotask(() => {
        // 1. Live streaming assistant delta
        pushFrame(body.cascadeId, {
          status: 'RUNNING',
          mainTrajectoryUpdate: {
            stepsUpdate: {
              indices: [1],
              steps: [{ type: 'PLANNER_RESPONSE', status: 'RUNNING', plannerResponse: { thinking: 'Checking', response: 'Hel' } }],
            },
          },
        });
        // 2. Live tool step waiting for user interaction
        pushFrame(body.cascadeId, {
          status: 'RUNNING',
          mainTrajectoryUpdate: {
            stepsUpdate: {
              indices: [1, 2],
              steps: [
                { type: 'PLANNER_RESPONSE', status: 'RUNNING', plannerResponse: { thinking: 'Checking', response: 'Hello ' } },
                { type: 'RUN_COMMAND', status: 'WAITING', runCommand: { commandLine: 'echo hi' }, description: 'Run echo hi' },
              ],
            },
          },
        });
      });
      return;
    }

    if (method === 'HandleCascadeUserInteraction') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{}');
      queueMicrotask(() => {
        const allow = body.interaction?.sendCommandInput?.confirm === true;
        pushFrame(body.cascadeId, {
          status: 'IDLE',
          mainTrajectoryUpdate: {
            stepsUpdate: {
              indices: [1, 2],
              steps: [
                { type: 'PLANNER_RESPONSE', status: 'DONE', plannerResponse: { thinking: 'Checking', response: 'Hello live!' } },
                {
                  type: 'RUN_COMMAND',
                  status: allow ? 'DONE' : 'CANCELED',
                  runCommand: { commandLine: 'echo hi', output: allow ? 'hi\n' : '' },
                },
              ],
            },
          },
        });
      });
      return;
    }

    if (method === 'CancelCascadeInvocation') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{}');
      return;
    }

    res.writeHead(404, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ code: 'not_found', message: `unknown ${method}` }));
  });

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  t.after(() => {
    for (const entry of streams) entry.res.end();
    server.close();
  });
  return { address: `http://127.0.0.1:${port}`, token, calls, trajectories };
}

test('parseConnectFrames handles split chunks and trailer errors', () => {
  const f1 = encodeFrame({ a: 1 });
  const f2 = encodeFrame({ b: 2 });
  const combined = Buffer.concat([f1, f2]);
  const first = parseConnectFrames(combined.subarray(0, f1.length + 3));
  assert.deepEqual(first.frames, [{ end: false, data: { a: 1 } }]);
  const second = parseConnectFrames(Buffer.concat([first.rest, combined.subarray(f1.length + 3)]));
  assert.deepEqual(second.frames, [{ end: false, data: { b: 2 } }]);
  assert.equal(second.rest.length, 0);

  const errFrame = encodeFrame({ error: { code: 'internal', message: 'boom' } }, 0x02);
  assert.throws(() => parseConnectFrames(errFrame), /boom/);
});

test('discoverLanguageServer respects env > config.json > hub discovery precedence', t => {
  const root = mkdtempSync(join(tmpdir(), 'agy-ls-discover-'));
  const dataDir = join(root, 'data');
  const daemonDir = join(root, '.gemini', 'antigravity', 'daemon');
  mkdirSync(dataDir, { recursive: true });
  mkdirSync(daemonDir, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  assert.equal(discoverLanguageServer({ env: {}, dataDir, home: root }), null);

  writeFileSync(join(daemonDir, 'hub_1234.json'), JSON.stringify({ port: 1234, csrf_token: 'daemon-tok' }));
  assert.deepEqual(discoverLanguageServer({ env: {}, dataDir, home: root }), {
    address: 'http://127.0.0.1:1234',
    csrfToken: 'daemon-tok',
    source: 'daemon',
  });

  writeFileSync(join(dataDir, 'config.json'), JSON.stringify({ address: '127.0.0.1:5678', csrfToken: 'cfg-tok', model: 'm1' }));
  assert.deepEqual(discoverLanguageServer({ env: {}, dataDir, home: root }), {
    address: 'http://127.0.0.1:5678',
    csrfToken: 'cfg-tok',
    model: 'm1',
    source: 'config',
  });

  assert.deepEqual(
    discoverLanguageServer({
      env: { ANTIGRAVITY_LS_ADDRESS: 'https://127.0.0.1:9999/', ANTIGRAVITY_CSRF_TOKEN: 'env-tok' },
      dataDir,
      home: root,
    }),
    { address: 'https://127.0.0.1:9999', csrfToken: 'env-tok', source: 'env' },
  );

  // Local binary paths must be rejected and never coerced into http://usr/...
  assert.deepEqual(
    discoverLanguageServer({ env: { ANTIGRAVITY_LS_ADDRESS: '/usr/local/bin/agy' }, dataDir, home: root }),
    { address: 'http://127.0.0.1:5678', csrfToken: 'cfg-tok', model: 'm1', source: 'config' },
  );
  assert.equal(normalizeLsAddress('C:\\Program Files\\agy.exe'), undefined);
});

for (const [name, Hub, createBackend] of [
  ['host', HostHub, createHostBackend],
  ['bridge', BridgeHub, createBridgeBackend],
]) {
  test(`${name}: antigravity-ls detects unconfigured and auth-rejected endpoints cleanly`, async t => {
    const root = mkdtempSync(join(tmpdir(), `agy-ls-detect-${name}-`));
    const ls = await startMockLs(t);
    t.after(() => rmSync(root, { recursive: true, force: true }));

    const unconfigured = createBackend({ dataDir: root, env: {}, home: root });
    const missing = await unconfigured.detect({});
    assert.equal(missing.installed, false);
    assert.equal(missing.status, 'not-installed');

    const badToken = createBackend({
      dataDir: root,
      env: { ANTIGRAVITY_LS_ADDRESS: ls.address, ANTIGRAVITY_CSRF_TOKEN: 'wrong' },
      home: root,
    });
    const authRes = await badToken.detect({});
    assert.equal(authRes.auth, 'missing');
    assert.equal(authRes.installed, true);
  });

  test(`${name}: antigravity-ls streams deltas, handles two-way permissions, cancels, and resumes`, async t => {
    const root = mkdtempSync(join(tmpdir(), `agy-ls-live-${name}-`));
    const ls = await startMockLs(t);
    const backend = createBackend({
      dataDir: root,
      env: { ANTIGRAVITY_LS_ADDRESS: ls.address, ANTIGRAVITY_CSRF_TOKEN: ls.token },
      home: root,
    });
    const noop = id => ({ id, descriptor: { label: id }, detect: async () => ({ installed: false }) });
    const hub = new Hub({
      dataRoot: root,
      load: async () => ({
        claudeBackend: noop('claude'),
        codexBackend: noop('codex'),
        antigravityLsBackend: backend,
        ACP_PRESETS: [],
      }),
    });
    t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });

    const rows = await hub.list({ only: [ANTIGRAVITY_LS_ID] });
    const agyRow = rows.find(row => row.id === ANTIGRAVITY_LS_ID);
    assert.equal(agyRow.installed, true);
    assert.equal(agyRow.status, 'ready');
    assert.equal(agyRow.auth, 'ok');
    assert.equal(agyRow.kind, 'native');

    const key = await hub.start({ backendId: ANTIGRAVITY_LS_ID, target: { kind: 'create', cwd: root } });
    const events = [];
    const waitFor = async predicate => {
      const deadline = Date.now() + 3000;
      while (Date.now() < deadline) {
        if (events.some(predicate)) return;
        await new Promise(resolve => setTimeout(resolve, 15));
      }
      throw new Error(`timed out waiting for event; saw: ${events.map(e => e.type).join(', ')}`);
    };

    const attached = hub.attach(key, msg => {
      if (msg.op === 'events') events.push(...msg.events);
    });
    try {
      const sent = await hub.submit(key, { text: 'Say hello and run echo', clientMessageId: 'm1' });
      assert.equal(sent.accepted, true);

      const sendCall = ls.calls.find(c => c.method === 'SendUserCascadeMessage');
      assert.equal(sendCall.body.requestedModel.model, 'MODEL_GEMINI_LIVE');

      await waitFor(e => e.type === 'permission.request');
      const perm = events.find(e => e.type === 'permission.request');
      assert.equal(perm.request.toolName, 'execute');

      // Live two-way approval back to Language Server
      hub.respondPermission(key, perm.request.requestId, { kind: 'allow-once' });

      await waitFor(e => e.type === 'turn.end');
      assert.ok(events.some(e => e.type === 'assistant.delta' && e.delta?.text === 'Hel'));
      assert.ok(events.some(e => e.type === 'permission.settled' && e.outcome === 'approved'));
      assert.ok(events.some(e => e.type === 'tool.result' && e.text === 'hi\n' && e.isError === false));
      const finalMsg = events.find(e => e.type === 'assistant.message');
      assert.equal(finalMsg.blocks.find(b => b.type === 'text').text, 'Hello live!');

      // Start a second live turn and cancel it mid-flight with the active turn target
      await hub.submit(key, { text: 'Second turn to cancel', clientMessageId: 'm2' });
      const liveRow = hub.liveSessions().find(row => row.key === key);
      const cancelRes = await hub.cancel(key, 'user', {
        instanceId: liveRow.instanceId,
        turnToken: liveRow.activeTurn.turnToken,
      });
      assert.ok(ls.calls.some(c => c.method === 'CancelCascadeInvocation'));
      assert.equal(cancelRes.outcome, 'cancelled');

      // Catalog lists live cascade
      const sessions = await hub.sessions(ANTIGRAVITY_LS_ID);
      assert.equal(sessions.length, 1);
    } finally {
      attached.detach();
    }

    // Resume hydrates saved trajectory via GetCascadeTrajectory
    await hub.close(key);
    const sessionId = key.split('/')[1];
    ls.trajectories.get(sessionId).steps.push({
      type: 'PLANNER_RESPONSE',
      status: 'DONE',
      plannerResponse: { response: 'Persisted reply' },
    });
    const resumedKey = await hub.start({ backendId: ANTIGRAVITY_LS_ID, target: { kind: 'resume', sessionId, cwd: root } });
    const resumed = hub.attach(resumedKey, () => {});
    try {
      assert.ok(resumed.events.some(e => e.type === 'user.message' && e.text === 'Say hello and run echo'));
      assert.ok(resumed.events.some(e => e.type === 'assistant.message' && e.blocks.some(b => b.text === 'Persisted reply')));
    } finally {
      resumed.detach();
    }
  });
}

for (const [name, Hub, commands, run] of [
  ['host', HostHub, hostCommands, hostRun],
  ['bridge', BridgeHub, bridgeCommands, bridgeRun],
]) {
  test(`${name}: antigravity-ls-config saves atomically, redacts token, preserves/clears token, and re-probes`, async t => {
    const root = mkdtempSync(join(tmpdir(), `agy-ls-cfg-${name}-`));
    const ls = await startMockLs(t);
    const noop = id => ({ id, descriptor: { label: id }, detect: async () => ({ installed: false }) });
    const hub = new Hub({
      dataRoot: root,
      load: async () => ({
        claudeBackend: noop('claude'),
        codexBackend: noop('codex'),
        antigravityLsBackend: (name === 'host' ? createHostBackend : createBridgeBackend)({
          dataDir: join(root, 'backends', ANTIGRAVITY_LS_ID),
          home: root,
        }),
        ACP_PRESETS: [],
      }),
    });
    const ops = commands(hub);
    t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });

    const initial = await run(ops, { op: 'antigravity-ls-config' });
    assert.equal(initial.ok, true);
    assert.equal(initial.result.address, null);
    assert.equal(initial.result.hasToken, false);

    const saved = await run(ops, {
      op: 'antigravity-ls-config-save',
      address: ls.address,
      csrfToken: ls.token,
      model: 'MODEL_GEMINI_LIVE',
    });
    assert.equal(saved.ok, true);
    assert.equal(saved.result.config.address, ls.address);
    assert.equal(saved.result.config.hasToken, true);
    assert.equal(saved.result.config.tokenTail, ls.token.slice(-4));
    assert.equal(saved.result.config.csrfToken, undefined);
    assert.equal(saved.result.item.installed, true);
    assert.equal(saved.result.item.auth, 'ok');

    // Updating address/model with empty token preserves previously saved token
    const kept = await run(ops, {
      op: 'antigravity-ls-config-save',
      address: ls.address,
      model: 'MODEL_GEMINI_FAST',
    });
    assert.equal(kept.ok, true);
    assert.equal(kept.result.config.hasToken, true);
    assert.equal(kept.result.config.model, 'MODEL_GEMINI_FAST');

    // Explicitly clearing token causes auth-missing probe
    const noToken = await run(ops, {
      op: 'antigravity-ls-config-save',
      address: ls.address,
      csrfToken: null,
    });
    assert.equal(noToken.ok, true);
    assert.equal(noToken.result.config.hasToken, false);
    assert.equal(noToken.result.item.auth, 'missing');

    // Clearing config removes config.json and resets status to not-installed
    const cleared = await run(ops, { op: 'antigravity-ls-config-clear' });
    assert.equal(cleared.ok, true);
    assert.equal(cleared.result.config.address, null);
    assert.equal(cleared.result.item.installed, false);
    assert.equal(cleared.result.item.status, 'not-installed');
  });
}

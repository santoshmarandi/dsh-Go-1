// Live Antigravity Language Server backend (`antigravity-ls`).
//
// Connects directly to a running Antigravity standalone/headless `language_server`
// over Connect RPC (HTTP/HTTPS JSON POST) with streaming state updates
// (`StreamAgentStateUpdates`) and live two-way tool/permission interaction
// (`HandleCascadeUserInteraction`).
//
// Discovery order (never scrapes private tokens from Antigravity Desktop 2.34+):
//   1. Environment: `ANTIGRAVITY_LS_ADDRESS` (+ optional `ANTIGRAVITY_CSRF_TOKEN`)
//   2. Config file: `<dataDir>/config.json` (`{ address, csrfToken, model? }`)
//   3. Hub discovery file: `~/.gemini/antigravity/daemon/hub_*.json`
import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { cleanAgentDiagnostic } from './diagnostics.js';
import { AgentError } from './errors.js';

export const ANTIGRAVITY_LS_ID = 'antigravity-ls';
export const ANTIGRAVITY_LS_LABEL = 'Antigravity (Live LS)';
export const LS_SERVICE_PREFIX = '/exa.language_server_pb.LanguageServerService';

const DEFAULT_MODES = [
  { id: 'default', label: 'Ask before edits' },
  { id: 'accept-edits', label: 'Accept edits' },
  { id: 'bypassPermissions', label: 'Bypass permissions' },
];

const FALLBACK_MODELS = [
  { id: 'MODEL_GOOGLE_GEMINI_2_5_PRO', label: 'Gemini 2.5 Pro' },
  { id: 'MODEL_GOOGLE_GEMINI_2_5_FLASH', label: 'Gemini 2.5 Flash' },
];

const STREAM_RETRY_MIN_MS = 500;
const STREAM_RETRY_MAX_MS = 5_000;
const POLL_INTERVAL_MS = 750;
const DEFAULT_CALL_TIMEOUT_MS = 15_000;

/** Normalizes `host:port`, `http://...`, or `https://...` into a base URL without trailing slash. */
export function normalizeLsAddress(raw) {
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  // Reject local executable/file paths like `/usr/local/bin/agy` or `C:\...`.
  if (trimmed.startsWith('/') || /^[a-zA-Z]:[\\/]/.test(trimmed)) return undefined;
  const withScheme = /^https?:\/\//i.test(trimmed) ? trimmed : `http://${trimmed}`;
  try {
    const parsed = new URL(withScheme);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return undefined;
    if (!parsed.hostname) return undefined;
    return parsed.origin + parsed.pathname.replace(/\/+$/, '');
  } catch {
    return undefined;
  }
}

function readJsonFile(path) {
  try {
    return JSON.parse(readFileSync(path, 'utf8'));
  } catch {
    return undefined;
  }
}

/** Reads `<dataDir>/config.json` when present. */
export function readLsConfig(dataDir) {
  if (!dataDir) return undefined;
  const data = readJsonFile(join(dataDir, 'config.json'));
  if (!data || typeof data !== 'object') return undefined;
  const address = normalizeLsAddress(data.address);
  if (!address) return undefined;
  return {
    address,
    csrfToken: typeof data.csrfToken === 'string' && data.csrfToken.trim() ? data.csrfToken.trim() : undefined,
    model: typeof data.model === 'string' && data.model.trim() ? data.model.trim() : undefined,
    source: 'config',
  };
}

/** Redacts secret token before sending LS configuration over RPC/UI. */
export function redactLsConfig(endpoint) {
  if (!endpoint) return { address: null, hasToken: false, tokenTail: null, model: null, source: null };
  const token = typeof endpoint.csrfToken === 'string' ? endpoint.csrfToken : '';
  return {
    address: endpoint.address ?? null,
    hasToken: token.length > 0,
    tokenTail: token.length > 0 ? token.slice(-4) : null,
    model: endpoint.model ?? null,
    source: endpoint.source ?? null,
  };
}

/**
 * Atomically saves `<dataDir>/config.json` with mode 0o600.
 * Passing `csrfToken: undefined` or `''` keeps the previously saved token;
 * passing `csrfToken: null` explicitly removes it.
 */
export function saveLsConfig(dataDir, raw) {
  if (!dataDir) throw new AgentError('bad-request', 'dataDir is required');
  const address = normalizeLsAddress(raw?.address);
  if (!address) throw new AgentError('bad-request', 'address must be a valid http(s) URL or host:port');
  const existing = readLsConfig(dataDir);
  let csrfToken;
  if (raw?.csrfToken === null) {
    csrfToken = undefined;
  } else if (typeof raw?.csrfToken === 'string' && raw.csrfToken.trim()) {
    csrfToken = raw.csrfToken.trim();
  } else {
    csrfToken = existing?.csrfToken;
  }
  const model = raw?.model === null
    ? undefined
    : typeof raw?.model === 'string' && raw.model.trim()
      ? raw.model.trim()
      : undefined;
  const payload = {
    address,
    ...(csrfToken ? { csrfToken } : {}),
    ...(model ? { model } : {}),
  };
  mkdirSync(dataDir, { recursive: true });
  const target = join(dataDir, 'config.json');
  const tmp = `${target}.${randomUUID()}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(payload, null, 2)}\n`, { mode: 0o600 });
  renameSync(tmp, target);
  return { ...payload, source: 'config' };
}

/** Removes `<dataDir>/config.json` if present. */
export function clearLsConfig(dataDir) {
  if (!dataDir) return;
  rmSync(join(dataDir, 'config.json'), { force: true });
}

/** Scans `~/.gemini/antigravity/daemon/hub_*.json` (newest first) for a readable LS endpoint. */
export function readHubDiscovery(home = homedir()) {
  const dir = join(home, '.gemini', 'antigravity', 'daemon');
  if (!existsSync(dir)) return undefined;
  let files;
  try {
    files = readdirSync(dir)
      .filter(name => /^hub_.*\.json$/.test(name))
      .map(name => {
        const full = join(dir, name);
        let mtime = 0;
        try { mtime = statSync(full).mtimeMs; } catch { /* ignore */ }
        return { full, mtime };
      })
      .sort((a, b) => b.mtime - a.mtime);
  } catch {
    return undefined;
  }
  for (const { full } of files) {
    const data = readJsonFile(full);
    if (!data || typeof data !== 'object') continue;
    const rawAddr = data.address
      ?? (data.httpPort ? `http://127.0.0.1:${data.httpPort}` : undefined)
      ?? (data.port ? `${data.protocol || 'http'}://127.0.0.1:${data.port}` : undefined);
    const address = normalizeLsAddress(rawAddr);
    if (!address) continue;
    const csrfToken = data.csrfToken ?? data.csrf_token;
    return {
      address,
      csrfToken: typeof csrfToken === 'string' && csrfToken.trim() ? csrfToken.trim() : undefined,
      source: 'daemon',
    };
  }
  return undefined;
}

/** Resolves the target live Language Server endpoint from env, config, or daemon discovery. */
export function discoverLanguageServer({ env = process.env, dataDir, home = homedir() } = {}) {
  const envAddress = normalizeLsAddress(env?.ANTIGRAVITY_LS_ADDRESS);
  if (envAddress) {
    const token = typeof env?.ANTIGRAVITY_CSRF_TOKEN === 'string' && env.ANTIGRAVITY_CSRF_TOKEN.trim()
      ? env.ANTIGRAVITY_CSRF_TOKEN.trim()
      : undefined;
    return { address: envAddress, csrfToken: token, source: 'env' };
  }
  const configured = readLsConfig(dataDir);
  if (configured) return configured;
  return readHubDiscovery(home) ?? null;
}

/**
 * Parses Connect server-streaming envelopes: `[flags(1)][length(4 BE)][payload(length)]`.
 * Returns decoded JSON frames and any trailing incomplete bytes.
 */
export function parseConnectFrames(buffer) {
  const frames = [];
  let offset = 0;
  while (buffer.length - offset >= 5) {
    const flags = buffer[offset];
    const length = buffer.readUInt32BE(offset + 1);
    if (buffer.length - offset - 5 < length) break;
    const raw = buffer.subarray(offset + 5, offset + 5 + length).toString('utf8');
    offset += 5 + length;
    if (!raw.trim()) continue;
    const parsed = JSON.parse(raw);
    if ((flags & 0x02) !== 0) {
      if (parsed?.error) {
        const message = parsed.error.message || parsed.error.code || 'stream error';
        const error = new AgentError('ls-stream-error', message);
        error.connectCode = parsed.error.code;
        throw error;
      }
      frames.push({ end: true, data: parsed });
    } else {
      frames.push({ end: false, data: parsed });
    }
  }
  return { frames, rest: buffer.subarray(offset) };
}

function encodeConnectEnvelope(payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  const header = Buffer.allocUnsafe(5);
  header[0] = 0x00;
  header.writeUInt32BE(body.length, 1);
  return Buffer.concat([header, body]);
}

function extractErrorMessage(bodyText, status) {
  if (!bodyText) return `HTTP ${status}`;
  try {
    const json = JSON.parse(bodyText);
    return cleanAgentDiagnostic(json?.message || json?.error?.message || bodyText);
  } catch {
    return cleanAgentDiagnostic(bodyText).slice(0, 400);
  }
}

function combineSignals(parent, timeoutMs) {
  const controller = new AbortController();
  const timer = timeoutMs ? setTimeout(() => controller.abort(new Error('timeout')), timeoutMs) : undefined;
  timer?.unref?.();
  const onParent = () => controller.abort(parent.reason);
  if (parent) {
    if (parent.aborted) controller.abort(parent.reason);
    else parent.addEventListener('abort', onParent, { once: true });
  }
  return {
    signal: controller.signal,
    cleanup() {
      if (timer) clearTimeout(timer);
      parent?.removeEventListener('abort', onParent);
    },
  };
}

/** Minimal Connect RPC client for Antigravity's `LanguageServerService`. */
export class LanguageServerClient {
  constructor({ address, csrfToken, fetchImpl = fetch }) {
    this.address = normalizeLsAddress(address);
    if (!this.address) throw new AgentError('bad-request', 'invalid language server address');
    this.csrfToken = csrfToken;
    this.fetchImpl = fetchImpl;
  }

  #headers(contentType) {
    return {
      'content-type': contentType,
      'connect-protocol-version': '1',
      ...(this.csrfToken ? { 'x-codeium-csrf-token': this.csrfToken } : {}),
    };
  }

  async call(method, body = {}, { signal, timeoutMs = DEFAULT_CALL_TIMEOUT_MS } = {}) {
    const combined = combineSignals(signal, timeoutMs);
    try {
      const response = await this.fetchImpl(`${this.address}${LS_SERVICE_PREFIX}/${method}`, {
        method: 'POST',
        headers: this.#headers('application/json'),
        body: JSON.stringify(body),
        signal: combined.signal,
      });
      const text = await response.text();
      if (!response.ok) {
        const error = new AgentError(
          response.status === 401 || response.status === 403 ? 'auth-required'
            : response.status === 404 || response.status === 405 || response.status === 501 ? 'unimplemented'
              : 'ls-rpc-error',
          `${method}: ${extractErrorMessage(text, response.status)}`,
        );
        error.status = response.status;
        throw error;
      }
      return text.trim() ? JSON.parse(text) : {};
    } finally {
      combined.cleanup();
    }
  }

  /**
   * Calls a server-streaming RPC (`StreamAgentStateUpdates`).
   * Supports both Connect 5-byte framed JSON (`application/connect+json`) and
   * newline-delimited JSON streams for compatibility across LS versions.
   */
  async stream(method, body = {}, { signal, onFrame } = {}) {
    const response = await this.fetchImpl(`${this.address}${LS_SERVICE_PREFIX}/${method}`, {
      method: 'POST',
      headers: this.#headers('application/connect+json'),
      body: encodeConnectEnvelope(body),
      signal,
    });
    if (!response.ok) {
      const text = await response.text().catch(() => '');
      const error = new AgentError(
        response.status === 404 || response.status === 405 || response.status === 501 ? 'unimplemented' : 'ls-stream-error',
        `${method}: ${extractErrorMessage(text, response.status)}`,
      );
      error.status = response.status;
      throw error;
    }
    const contentType = (response.headers?.get?.('content-type') ?? '').toLowerCase();
    const isConnectFramed = contentType.includes('connect+json');
    if (!response.body) return;

    const reader = response.body.getReader();
    let buffer = Buffer.alloc(0);
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer = Buffer.concat([buffer, Buffer.from(value)]);
        if (isConnectFramed) {
          const parsed = parseConnectFrames(buffer);
          buffer = parsed.rest;
          for (const frame of parsed.frames) {
            if (!frame.end) await onFrame(frame.data);
          }
        } else {
          const text = buffer.toString('utf8');
          const lines = text.split('\n');
          buffer = Buffer.from(lines.pop() ?? '', 'utf8');
          for (const line of lines) {
            const trimmed = line.trim();
            if (!trimmed) continue;
            await onFrame(JSON.parse(trimmed));
          }
        }
      }
      if (!isConnectFramed && buffer.length > 0) {
        const tail = buffer.toString('utf8').trim();
        if (tail) await onFrame(JSON.parse(tail));
      }
    } finally {
      reader.releaseLock?.();
    }
  }
}

function modelsFromUserStatus(status) {
  const configs = status?.userStatus?.cascadeModelConfigData?.clientModelConfigs
    ?? status?.cascadeModelConfigData?.clientModelConfigs
    ?? status?.models;
  if (!Array.isArray(configs) || configs.length === 0) return [...FALLBACK_MODELS];
  const parsed = [];
  for (const item of configs) {
    const id = item?.modelOrAlias?.model ?? item?.id ?? item?.model;
    if (typeof id !== 'string' || !id) continue;
    parsed.push({ id, label: typeof item?.label === 'string' && item.label ? item.label : id });
  }
  return parsed.length > 0 ? parsed : [...FALLBACK_MODELS];
}

function stepText(step) {
  if (!step || typeof step !== 'object') return '';
  return step.plannerResponse?.modifiedResponse
    ?? step.plannerResponse?.response
    ?? step.assistantResponse?.text
    ?? step.userInput?.userResponse
    ?? step.text
    ?? '';
}

function stepReasoning(step) {
  if (!step || typeof step !== 'object') return '';
  return step.plannerResponse?.thinking ?? step.reasoning ?? '';
}

function stepStatus(step) {
  return String(step?.status ?? '').toUpperCase();
}

function isStepDone(status) {
  return status.includes('DONE') || status.includes('COMPLETED') || status.includes('SUCCEEDED');
}

function isStepWaiting(status) {
  return status.includes('WAITING');
}

function isStepFailed(status) {
  return status.includes('ERROR') || status.includes('FAILED') || status.includes('CANCELED') || status.includes('CANCELLED');
}

function toolInfoOf(step) {
  if (step?.runCommand) {
    return {
      name: 'execute',
      args: { command: step.runCommand.commandLine ?? step.runCommand.command ?? '' },
      output: step.runCommand.combinedOutput?.full ?? step.runCommand.output ?? '',
      interactionKey: 'sendCommandInput',
    };
  }
  if (step?.viewFile) {
    return {
      name: 'read',
      args: { path: step.viewFile.absolutePathUri ?? step.viewFile.path ?? '' },
      output: step.viewFile.content ?? '',
      interactionKey: 'filePermission',
    };
  }
  if (step?.writeToFile || step?.replaceFileContent) {
    const edit = step.writeToFile ?? step.replaceFileContent;
    return {
      name: 'edit',
      args: { path: edit.targetFile ?? edit.path ?? '' },
      output: edit.result ?? '',
      interactionKey: 'filePermission',
    };
  }
  if (step?.browserAction) {
    return {
      name: 'browser',
      args: step.browserAction,
      output: step.browserAction.result ?? '',
      interactionKey: 'browserAction',
    };
  }
  if (step?.toolCall) {
    return {
      name: step.toolCall.name || 'tool',
      args: step.toolCall.arguments ?? step.toolCall.args ?? {},
      output: step.toolCall.output ?? '',
      interactionKey: step.toolCall.interactionKey ?? 'mcp',
    };
  }
  return undefined;
}

function isUserStep(step) {
  const type = String(step?.type ?? '').toUpperCase();
  return type.includes('USER_INPUT') || type === 'USER' || Boolean(step?.userInput);
}

function isAssistantStep(step) {
  const type = String(step?.type ?? '').toUpperCase();
  return type.includes('PLANNER_RESPONSE') || type.includes('ASSISTANT') || Boolean(step?.plannerResponse || step?.assistantResponse);
}

function buildCascadeConfig(model, mode) {
  const reviewMode = mode === 'bypassPermissions'
    ? 'ARTIFACT_REVIEW_MODE_TURBO'
    : mode === 'accept-edits'
      ? 'ARTIFACT_REVIEW_MODE_AUTO'
      : 'ARTIFACT_REVIEW_MODE_ALWAYS';
  return {
    plannerConfig: {
      requestedModel: { model },
      planModel: model,
      artifactReviewMode: reviewMode,
      toolConfig: {
        viewFile: { allowViewGitignore: true },
      },
    },
  };
}

function buildInteractionPayload(interactionKey, decision, request = {}) {
  const allow = decision?.kind === 'allow-once' || decision?.kind === 'allow-always';
  const scope = decision?.kind === 'allow-always'
    ? 'PERMISSION_SCOPE_CONVERSATION'
    : 'PERMISSION_SCOPE_ONCE';
  if (interactionKey === 'filePermission') {
    return {
      filePermission: {
        allow,
        scope,
        ...(request.filePath ? { absolutePathUri: request.filePath } : {}),
      },
    };
  }
  if (interactionKey === 'browserAction') {
    return { browserAction: { confirm: allow } };
  }
  if (interactionKey === 'sendCommandInput') {
    return { sendCommandInput: { confirm: allow, terminate: !allow } };
  }
  return { [interactionKey || 'mcp']: { confirm: allow, allow, scope } };
}

class AntigravityLsSession {
  #client;
  #cwd;
  #model;
  #models;
  #mode = 'default';
  #listeners = new Set();
  #abort = new AbortController();
  #streamTask;
  #seq = 0;
  #turn = 0;
  #turnOpen = false;
  #disposed = false;
  #seenUsers = new Set();
  #seenClientIds = new Map();
  #stepStates = new Map(); // stepIndex -> { textLen, reasoningLen, called, result, waiting, settled }
  #pending = new Map(); // requestId -> { stepIndex, interactionKey, request }
  #status = 'idle';
  #streamReady = false;
  #historyLoaded = false;

  constructor({ client, sessionId, cwd, model, models }) {
    this.ref = { backendId: ANTIGRAVITY_LS_ID, sessionId };
    this.#client = client;
    this.#cwd = cwd;
    this.#models = models?.length ? models : [...FALLBACK_MODELS];
    this.#model = model || this.#models[0].id;
    this.capabilities = {
      permissions: {
        respond: (requestId, decision) => this.#respondPermission(requestId, decision),
        pending: () => [...this.#pending.values()].map(entry => entry.request),
      },
      models: {
        current: () => ({ model: this.#model }),
        list: async () => [...this.#models],
        set: async ({ model: next }) => {
          if (typeof next !== 'string' || !next.trim()) throw new AgentError('bad-request', 'model is required');
          this.#model = next.trim();
          this.#emit([{ type: 'model.changed', model: this.#model }]);
          return { model: this.#model };
        },
      },
      modes: {
        current: () => this.#mode,
        list: () => [...DEFAULT_MODES],
        set: async next => {
          if (!DEFAULT_MODES.some(item => item.id === next)) {
            throw new AgentError('bad-request', `unsupported mode ${String(next)}`);
          }
          this.#mode = next;
          this.#emit([{ type: 'mode.changed', modeId: next }]);
          return { mode: next };
        },
      },
    };
  }

  get cwd() { return this.#cwd; }
  get status() { return this.#status; }

  #nextSeq() { return ++this.#seq; }

  #emit(events) {
    if (!events.length) return;
    const stamped = events.map(event => (event.seq === undefined ? { seq: this.#nextSeq(), time: Date.now(), ...event } : event));
    for (const listener of this.#listeners) listener(stamped);
  }

  #setStatus(next) {
    if (this.#status === next) return [];
    this.#status = next;
    return [{ type: 'session.status', status: next }];
  }

  #startStreamOnce() {
    if (this.#streamReady || this.#disposed) return;
    this.#streamReady = true;
    this.#streamTask = this.#runStreamLoop();
  }

  subscribe(listener) {
    this.#listeners.add(listener);
    if (this.#historyLoaded) this.#startStreamOnce();
    return () => this.#listeners.delete(listener);
  }

  async history() {
    const events = [
      { type: 'session.ready', sessionId: this.ref.sessionId, model: this.#model, mode: this.#mode },
    ];
    try {
      const data = await this.#client.call('GetCascadeTrajectory', { cascadeId: this.ref.sessionId }, { signal: this.#abort.signal });
      const steps = data?.trajectory?.steps ?? data?.steps ?? [];
      if (Array.isArray(steps)) {
        for (let i = 0; i < steps.length; i += 1) {
          events.push(...this.#translateStep(i, steps[i], { replaying: true }));
        }
      }
      const remoteStatus = String(data?.status ?? '').toUpperCase();
      if (remoteStatus.includes('RUNNING')) {
        events.push(...this.#setStatus('running'));
      }
    } catch (error) {
      if (error?.status !== 404 && !this.#abort.signal.aborted) {
        events.push({ type: 'notice', level: 'warning', text: cleanAgentDiagnostic(error?.message ?? String(error)) });
      }
    }
    this.#historyLoaded = true;
    this.#startStreamOnce();
    return events.map(event => ({ seq: this.#nextSeq(), time: Date.now(), ...event }));
  }

  async submit(input, _placement = 'turn') {
    if (this.#disposed) return { accepted: false, dropped: true, reason: 'session is disposed' };
    const text = typeof input?.text === 'string' ? input.text : '';
    const clientMessageId = input?.clientMessageId || randomUUID();
    if (!this.#turnOpen) {
      this.#turn += 1;
      this.#turnOpen = true;
    }
    this.#seenClientIds.set(text.trim(), clientMessageId);
    this.#emit([
      ...this.#setStatus('running'),
      { type: 'turn.start', turn: this.#turn },
      { type: 'user.message', id: clientMessageId, text, turn: this.#turn },
    ]);
    try {
      await this.#client.call('SendUserCascadeMessage', {
        cascadeId: this.ref.sessionId,
        items: [{ text }],
        cascadeConfig: buildCascadeConfig(this.#model, this.#mode),
        requestedModel: { model: this.#model },
      }, { signal: this.#abort.signal });
      return { accepted: true };
    } catch (error) {
      const message = cleanAgentDiagnostic(error?.message ?? String(error));
      this.#emit([
        { type: 'notice', level: 'error', text: message },
        ...this.#closeTurn('failed'),
      ]);
      return { accepted: false, dropped: true, reason: message };
    }
  }

  async cancel(cause = 'user') {
    if (this.#disposed) return { ok: true, outcome: 'already-disposed', cause };
    try {
      await this.#client.call('CancelCascadeInvocation', { cascadeId: this.ref.sessionId }, { signal: this.#abort.signal });
    } catch (error) {
      if (!this.#abort.signal.aborted) {
        return { ok: false, outcome: 'failed', reason: cleanAgentDiagnostic(error?.message ?? String(error)), cause };
      }
    }
    this.#pending.clear();
    this.#emit([
      ...this.#closeTurn('cancelled'),
    ]);
    return { ok: true, outcome: 'cancelled', cause };
  }

  #closeTurn(reason = 'completed') {
    const out = [];
    if (this.#turnOpen) {
      this.#turnOpen = false;
      out.push({ type: 'turn.end', turn: this.#turn, reason });
    }
    out.push(...this.#setStatus('idle'));
    return out;
  }

  async #respondPermission(requestId, decision) {
    const entry = this.#pending.get(requestId);
    if (!entry) throw new AgentError('not-found', `unknown permission request ${requestId}`);
    const payload = {
      cascadeId: this.ref.sessionId,
      interaction: {
        trajectoryId: entry.trajectoryId ?? this.ref.sessionId,
        stepIndex: entry.stepIndex,
        ...buildInteractionPayload(entry.interactionKey, decision, entry.request),
      },
    };
    await this.#client.call('HandleCascadeUserInteraction', payload, { signal: this.#abort.signal });
    this.#pending.delete(requestId);
    const state = this.#stepStates.get(entry.stepIndex);
    if (state) state.settled = true;
    const outcome = decision?.kind === 'reject' ? 'rejected' : 'approved';
    this.#emit([
      { type: 'permission.settled', requestId, outcome },
      ...this.#setStatus(this.#pending.size > 0 ? 'requires-action' : 'running'),
    ]);
  }

  #applyTrajectoryFrame(frame) {
    const update = frame?.update ?? frame;
    const steps = update?.mainTrajectoryUpdate?.stepsUpdate?.steps
      ?? update?.trajectory?.steps
      ?? update?.steps;
    const indices = update?.mainTrajectoryUpdate?.stepsUpdate?.indices;
    const events = [];
    if (Array.isArray(steps)) {
      for (let i = 0; i < steps.length; i += 1) {
        const index = Array.isArray(indices) && Number.isInteger(indices[i]) ? indices[i] : i;
        events.push(...this.#translateStep(index, steps[i], { replaying: false }));
      }
    }
    const status = String(update?.status ?? frame?.status ?? '').toUpperCase();
    if (status.includes('IDLE') || status.includes('DONE')) {
      if (this.#pending.size === 0) events.push(...this.#closeTurn('completed'));
    } else if (status.includes('CANCELED') || status.includes('CANCELLED')) {
      events.push(...this.#closeTurn('cancelled'));
    } else if (status.includes('ERROR') || status.includes('FAILED')) {
      events.push(...this.#closeTurn('failed'));
    } else if (status.includes('RUNNING') && this.#pending.size === 0) {
      if (!this.#turnOpen) {
        this.#turn += 1;
        this.#turnOpen = true;
        events.push({ type: 'turn.start', turn: this.#turn });
      }
      events.push(...this.#setStatus('running'));
    }
    this.#emit(events);
  }

  #translateStep(index, step, { replaying }) {
    if (!step || typeof step !== 'object') return [];
    const events = [];
    const status = stepStatus(step);
    let state = this.#stepStates.get(index);
    if (!state) {
      state = { textLen: 0, reasoningLen: 0, called: false, result: false, waiting: false, settled: false };
      this.#stepStates.set(index, state);
    }

    if (isUserStep(step)) {
      const text = stepText(step);
      if (replaying && !this.#seenUsers.has(index) && text) {
        this.#seenUsers.add(index);
        this.#turn += 1;
        events.push({ type: 'user.message', id: `ls-u-${index}`, text, turn: this.#turn });
      }
      return events;
    }

    const tool = toolInfoOf(step);
    if (tool) {
      const callId = `ls-t-${index}`;
      if (!state.called) {
        state.called = true;
        events.push({ type: 'tool.call', callId, name: tool.name, argsJson: JSON.stringify(tool.args), turn: this.#turn });
      }
      if (!replaying && isStepWaiting(status) && !state.waiting && !state.settled) {
        state.waiting = true;
        const requestId = `${this.ref.sessionId}:${index}`;
        const filePath = tool.args?.path;
        const request = {
          requestId,
          callId,
          toolName: tool.name,
          input: tool.args,
          description: step.description || `Approve ${tool.name}`,
          ...(typeof filePath === 'string' && filePath ? { filePath } : {}),
          options: [
            { id: 'allow-once', kind: 'allow-once' },
            { id: 'allow-always', kind: 'allow-always' },
            { id: 'reject', kind: 'reject' },
          ],
        };
        this.#pending.set(requestId, {
          stepIndex: index,
          interactionKey: tool.interactionKey,
          trajectoryId: step.trajectoryId,
          request,
        });
        events.push(...this.#setStatus('requires-action'));
        events.push({ type: 'permission.request', request });
      }
      if ((isStepDone(status) || isStepFailed(status)) && !state.result) {
        state.result = true;
        if (state.waiting && !state.settled) {
          const requestId = `${this.ref.sessionId}:${index}`;
          this.#pending.delete(requestId);
          state.settled = true;
          events.push({ type: 'permission.settled', requestId, outcome: isStepFailed(status) ? 'cancelled' : 'approved' });
        }
        events.push({
          type: 'tool.result',
          callId,
          isError: isStepFailed(status),
          text: tool.output ? String(tool.output) : '',
          ...(isStepFailed(status) ? { errorText: step.error?.message || tool.output || status } : {}),
          turn: this.#turn,
        });
      }
      return events;
    }

    if (isAssistantStep(step)) {
      const attemptId = `ls-a-${index}`;
      const text = stepText(step);
      const reasoning = stepReasoning(step);
      if (!replaying) {
        if (reasoning.length > state.reasoningLen) {
          events.push({
            type: 'assistant.delta',
            attemptId,
            delta: { kind: 'reasoning', text: reasoning.slice(state.reasoningLen) },
            turn: this.#turn,
          });
          state.reasoningLen = reasoning.length;
        }
        if (text.length > state.textLen) {
          events.push({
            type: 'assistant.delta',
            attemptId,
            delta: { kind: 'text', text: text.slice(state.textLen) },
            turn: this.#turn,
          });
          state.textLen = text.length;
        }
      }
      if ((replaying || isStepDone(status) || isStepFailed(status)) && !state.result && (text || reasoning)) {
        state.result = true;
        const blocks = [];
        if (reasoning) blocks.push({ type: 'reasoning', text: reasoning });
        if (text) blocks.push({ type: 'text', text });
        events.push({
          type: 'assistant.message',
          attemptId,
          blocks,
          canonical: true,
          interrupted: status.includes('CANCEL'),
          model: this.#model,
          turn: this.#turn,
        });
      }
    }
    return events;
  }

  async #runStreamLoop() {
    let delayMs = STREAM_RETRY_MIN_MS;
    let pollFallback = false;
    while (!this.#disposed && !this.#abort.signal.aborted) {
      if (pollFallback) {
        try {
          const data = await this.#client.call('GetCascadeTrajectory', { cascadeId: this.ref.sessionId }, { signal: this.#abort.signal });
          this.#applyTrajectoryFrame(data);
        } catch {
          // Keep retrying quietly until disposed.
        }
        await new Promise(resolve => {
          const timer = setTimeout(resolve, POLL_INTERVAL_MS);
          timer.unref?.();
          this.#abort.signal.addEventListener('abort', () => { clearTimeout(timer); resolve(); }, { once: true });
        });
        continue;
      }
      try {
        await this.#client.stream('StreamAgentStateUpdates', {
          conversationId: this.ref.sessionId,
          cascadeId: this.ref.sessionId,
        }, {
          signal: this.#abort.signal,
          onFrame: frame => {
            delayMs = STREAM_RETRY_MIN_MS;
            this.#applyTrajectoryFrame(frame);
          },
        });
      } catch (error) {
        if (this.#disposed || this.#abort.signal.aborted) return;
        if (error?.code === 'unimplemented') {
          pollFallback = true;
          continue;
        }
      }
      if (this.#disposed || this.#abort.signal.aborted) return;
      await new Promise(resolve => {
        const timer = setTimeout(resolve, delayMs);
        timer.unref?.();
        this.#abort.signal.addEventListener('abort', () => { clearTimeout(timer); resolve(); }, { once: true });
      });
      delayMs = Math.min(delayMs * 2, STREAM_RETRY_MAX_MS);
    }
  }

  async dispose() {
    if (this.#disposed) return;
    this.#disposed = true;
    this.#abort.abort();
    this.#pending.clear();
    this.#emit(this.#setStatus('disposed'));
    await this.#streamTask?.catch(() => {});
    this.#listeners.clear();
  }
}

/** Creates the `antigravity-ls` native backend wired to a live Connect RPC Language Server. */
export function createAntigravityLsBackend({ dataDir, fetchImpl = fetch, env: envOverride, home = homedir() } = {}) {
  let cachedClient;
  let cachedKey;
  let cachedModels = [...FALLBACK_MODELS];
  let cachedModel;

  const resolveEndpoint = host => discoverLanguageServer({
    env: envOverride ?? host?.env ?? process.env,
    dataDir: host?.dataDir ?? dataDir,
    home,
  });

  const clientFor = endpoint => {
    const key = `${endpoint.address}\0${endpoint.csrfToken ?? ''}`;
    if (cachedClient && cachedKey === key) return cachedClient;
    cachedKey = key;
    cachedClient = new LanguageServerClient({ address: endpoint.address, csrfToken: endpoint.csrfToken, fetchImpl });
    return cachedClient;
  };

  return {
    id: ANTIGRAVITY_LS_ID,
    descriptor: { label: ANTIGRAVITY_LS_LABEL },

    async detect(host) {
      const endpoint = resolveEndpoint(host);
      if (!endpoint) {
        return {
          installed: false,
          cliFound: false,
          status: 'not-installed',
          hint: 'Set ANTIGRAVITY_LS_ADDRESS (and optional ANTIGRAVITY_CSRF_TOKEN) or configure config.json for a live headless language_server.',
        };
      }
      const client = clientFor(endpoint);
      try {
        const status = await client.call('GetUserStatus', {});
        cachedModels = modelsFromUserStatus(status);
        cachedModel = endpoint.model ?? cachedModels[0]?.id;
        const email = status?.userStatus?.email;
        const version = status?.userStatus?.ideVersion ?? status?.ideVersion ?? 'live';
        return {
          installed: true,
          cliFound: true,
          status: 'ready',
          auth: email || status?.userStatus ? 'ok' : 'unknown',
          source: endpoint.source,
          version: String(version),
          executablePath: endpoint.address,
        };
      } catch (error) {
        const authMissing = error?.code === 'auth-required';
        const message = cleanAgentDiagnostic(error?.message ?? String(error));
        return {
          installed: authMissing,
          cliFound: true,
          status: authMissing ? 'ready' : 'broken',
          auth: authMissing ? 'missing' : 'unknown',
          source: endpoint.source,
          executablePath: endpoint.address,
          diagnostic: message,
          hint: authMissing
            ? 'Provide a valid ANTIGRAVITY_CSRF_TOKEN matching the live language_server.'
            : `Cannot reach Antigravity language_server at ${endpoint.address}: ${message}`,
        };
      }
    },

    async open(target, host) {
      const endpoint = resolveEndpoint(host);
      if (!endpoint) {
        throw new AgentError('not-installed', 'No live Antigravity language_server configured (set ANTIGRAVITY_LS_ADDRESS or config.json)');
      }
      const client = clientFor(endpoint);
      const cwd = target.kind === 'create' ? target.cwd : (target.cwd ?? host?.cwd ?? process.cwd());
      let sessionId;
      if (target.kind === 'resume') {
        sessionId = target.sessionId;
      } else {
        const created = await client.call('StartCascade', {
          source: 'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
          workspaceUris: [pathToFileURL(cwd).href],
        });
        sessionId = created?.cascadeId ?? created?.conversationId ?? created?.id;
        if (typeof sessionId !== 'string' || !sessionId) {
          throw new AgentError('ls-rpc-error', 'StartCascade returned no cascadeId');
        }
      }
      return new AntigravityLsSession({
        client,
        sessionId,
        cwd,
        model: endpoint.model ?? cachedModel ?? cachedModels[0]?.id,
        models: cachedModels,
      });
    },

    catalog: {
      async list() {
        const endpoint = resolveEndpoint();
        if (!endpoint) return [];
        try {
          const data = await clientFor(endpoint).call('GetAllCascadeTrajectories', {});
          const map = data?.trajectorySummaries ?? {};
          return Object.entries(map).map(([id, summary]) => ({
            sessionId: id,
            title: summary?.summary || summary?.title || id,
            updatedAt: summary?.lastModifiedTime ?? summary?.updatedAt,
          }));
        } catch {
          return [];
        }
      },
    },
  };
}

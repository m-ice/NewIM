const assert = require('node:assert/strict');
const { createHash, randomUUID } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

const [source, compiler] = process.argv.slice(2);
const ts = require(compiler);
const nativeSessions = [];
const workers = new Set();
const util = { generateRandomUUID: randomUUID, TextEncoder: { create: () => ({ encodeInto: Buffer.from }) } };
const url = { URL: { parseURL: value => new URL(value) } };
const cryptoFramework = { createMd(algorithm) {
  assert.equal(algorithm, 'SHA256');
  const digest = createHash('sha256');
  return {
    updateSync(blob) { digest.update(blob.data); },
    digestSync() { return { data: digest.digest() }; },
  };
} };
const systemDateTime = { TimeType: { STARTUP: 0 }, getUptime: () => performance.now() };

function load(entry, packages, globals = {}) {
  const modules = new Map();
  function resolve(name) {
    const filename = name.endsWith('.ets') ? name : name + '.ets';
    if (modules.has(filename)) return modules.get(filename).exports;
    const contents = fs.readFileSync(path.join(source, filename), 'utf8');
    const js = ts.transpileModule(contents, {
      fileName: filename.replace(/\.ets$/, '.ts'),
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
    }).outputText;
    const module = { exports: {} };
    modules.set(filename, module);
    const requireModule = spec => spec.startsWith('./') ? resolve(spec.slice(2)) : packages[spec];
    new Function('module', 'exports', 'require', ...Object.keys(globals), js)(
      module, module.exports, requireModule, ...Object.values(globals),
    );
    return module.exports;
  }
  return resolve(entry);
}

function openNewIMSession(options, listener) {
  const { account, credentials } = options;
  assert.ok(nativeSessions.every(session => session.closed), 'the previous SDK must release its store first');
  assert.equal(options.trustedCaPath, '/sandbox/test-ca.pem');
  const session = {
    storageRoot: options.storageRoot,
    origin: options.httpsOrigin,
    closed: false,
    authorizations: [],
    notificationPermissions: [],
    failedRequests: 0,
    emit(type, data = {}) {
      listener({ type, json: JSON.stringify({ type, ...data }) });
    },
    resume() {
      credentials({ account, cause: 'fixture' }).then(
        value => { this.authorizations.push(value); this.emit('ready'); },
        () => { this.failedRequests++; },
      );
    },
    listMessages(room, limit, after) { this.emit('messages', { room, limit, after }); },
    listConversations(limit, after, pinnedFirst) { this.emit('conversations', { limit, after, pinnedFirst }); },
    getConversationSettings(requestId, conversationId) {
      this.emit('conversation_settings', { requestId, conversationId, settings: { version: '0' } });
    },
    updateConversationSettings(requestId, conversationId, expectedVersion, patch) {
      this.emit('conversation_settings', { requestId, conversationId, expectedVersion, settings: patch });
    },
    friendRequest(requestId, request) { this.emit('friend_result', { requestId, request: JSON.parse(request) }); },
    syncFriends(requestId, refresh, limit) {
      this.emit('friends_synced', { requestId, refresh, limit, revision: '9223372036854775807' });
    },
    listCachedFriends(requestId, collection, limit, afterId, afterRequestId) {
      this.emit('cached_friends', { requestId, collection, limit, afterId, afterRequestId });
    },
    send(frame) { this.emit('send_queued', { frame }); },
    setPushToken() { throw new NativeError('NEWIM_PUSH_NOT_CONFIGURED'); },
    setPushNotificationPermission(allowed) { this.notificationPermissions.push(allowed); },
    logout() {
      this.emit('cached_friends', { requestId: 'retired_cache' });
      this.emit('friend_result', { requestId: 'retired_write' });
      this.emit('push_unregistered');
    },
    close() { this.closed = true; },
  };
  nativeSessions.push(session);
  session.resume();
  return session;
}

class NativeError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

class ThreadWorker {
  constructor(scriptPath) {
    assert.equal(scriptPath, './SessionWorker.ets');
    this.active = true;
    this.timers = new Map();
    this.port = { postMessage: value => this.deliver(value, event => this.onmessage(event)) };
    load('SessionWorker', {
      '@kit.ArkTS': { url, util, worker: { workerPort: this.port } },
      '@kit.BasicServicesKit': { systemDateTime },
      '@kit.CryptoArchitectureKit': { cryptoFramework },
      '@newim/harmony': { openNewIMSession, NewIMSessionError: NativeError },
    }, {
      setTimeout: (callback, ms) => {
        const timer = setTimeout(() => {
          this.timers.delete(timer);
          callback();
        }, ms);
        this.timers.set(timer, callback);
        return timer;
      },
      clearTimeout: timer => {
        this.timers.delete(timer);
        clearTimeout(timer);
      },
    });
    workers.add(this);
  }

  deliver(value, receive) {
    const data = structuredClone(value);
    setImmediate(() => { if (this.active) receive({ data }); });
  }

  postMessage(value) { this.deliver(value, event => this.port.onmessage(event)); }

  terminate() {
    this.active = false;
    workers.delete(this);
  }
}

async function until(read, description, timeout = 1000) {
  const deadline = performance.now() + timeout;
  while (performance.now() < deadline) {
    const value = read();
    if (value) return value;
    await delay(5);
  }
  assert.fail(description);
}

async function check() {
  const app = load('Bridge', {
    '@kit.ArkTS': { util, worker: { ThreadWorker } },
    '@kit.BasicServicesKit': { systemDateTime },
  }, { UTSHarmony: { getUIAbilityContext: () => ({ filesDir: '/sandbox' }) } });
  const events = [];
  const listen = (session, type, json) => events.push({ session, type, data: JSON.parse(json) });
  const next = (session, type) => until(() => {
    const index = events.findIndex(event => event.session === session && event.type === type);
    return index < 0 ? undefined : events.splice(index, 1)[0].data;
  }, 'missing event: ' + type);
  const command = (session, name, args) => new Promise(resolve => app.invokeSession(session, name, args, resolve));
  const open = (account, origin = 'https://127.0.0.1:9443') => app.openSession(origin, account, listen);
  const future = String(Date.now() + 60000);

  const unconfigured = open('primary');
  assert.equal((await next(unconfigured, 'adapter_error')).code, 'invalid_input');
  assert.equal(app.closeSession(unconfigured), false);
  assert.equal(app.configureHarmony('relative.pem', false), false);
  assert.equal(app.configureHarmony('/sandbox/test-ca.pem', false), true);
  const first = open('primary');
  const { request: initial, account } = await next(first, 'credential_required');
  assert.equal(account, 'primary');
  assert.equal(app.provideCredential(first, initial, 'invalid token', future), false);
  assert.equal(app.rejectCredential(first, initial), true);
  assert.equal(app.rejectCredential(first, initial), false);
  const primary = nativeSessions[0];
  await until(() => primary.failedRequests === 1, 'credential refusal did not reach the SDK');

  assert.equal(await command(first, 'resume', '{}'), '');
  const { request: timedOut } = await next(first, 'credential_required');
  assert.notEqual(timedOut, initial);
  await until(() => primary.failedRequests === 2, 'credential timeout did not reach the SDK', 9000);
  assert.equal(app.provideCredential(first, timedOut, 'fixture', future), false);
  await command(first, 'resume', '{}');
  const { request: superseded } = await next(first, 'credential_required');
  const [thread] = workers;
  const [oldTimer] = thread.timers.values();
  await command(first, 'resume', '{}');
  const { request: renewed } = await next(first, 'credential_required');
  assert.notEqual(renewed, superseded);
  assert.equal(app.provideCredential(first, superseded, 'stale', future), false,
    'an older credential request must retire when the same session requests another');
  assert.equal(app.rejectCredential(first, superseded), false);
  await until(() => primary.failedRequests === 3, 'the old credential request was not rejected');
  assert.equal(thread.timers.size, 1);
  assert.ok(![...thread.timers.values()].includes(oldTimer), 'the old deadline must be cancelled');
  const posted = [];
  const post = thread.port.postMessage;
  thread.port.postMessage = value => posted.push(value);
  oldTimer();
  thread.port.postMessage = post;
  assert.deepEqual(posted, [], 'a queued old timer cannot post an expiry');
  thread.onmessage({ data: { kind: 'credential_expired', session: first, id: superseded } });
  thread.port.onmessage({ data: {
    kind: 'credential', session: first, id: superseded, bearer: 'stale', expiry: Number(future),
  } });
  assert.equal(app.provideCredential(first, renewed, 'fixture', future), true);
  assert.equal(app.provideCredential(first, renewed, 'duplicate', future), false);
  await next(first, 'ready');
  assert.deepEqual(primary.authorizations, [{ bearer: 'fixture', expiresAtMs: Number(future) }]);

  assert.equal(await command(first, 'getConversationSettings', '{"requestId":"1","conversationId":"room"}'), '');
  assert.deepEqual(await next(first, 'conversation_settings'),
    { type: 'conversation_settings', requestId: '1', conversationId: 'room', settings: { version: '0' } });
  const patch = { requestId: '2', conversationId: 'room', expectedVersion: '9007199254740999', draft: '' };
  assert.equal(await command(first, 'updateConversationSettings', JSON.stringify({ ...patch, pinned: 1 })), 'invalid_input');
  assert.equal(await command(first, 'updateConversationSettings', JSON.stringify({ ...patch, pinned: false })), '');
  assert.deepEqual(await next(first, 'conversation_settings'), {
    type: 'conversation_settings', requestId: '2', conversationId: 'room', expectedVersion: patch.expectedVersion,
    settings: { pinned: false, draft: '' },
  });
  assert.equal(await command(first, 'friendRequest', '{"requestId":"friends","request":[]}'), 'invalid_input');
  const friendArgs = { requestId: 'friends', request: { operation: 'apply', requestId: 'idempotent', peerId: 'peer' } };
  assert.equal(await command(first, 'friendRequest', JSON.stringify(friendArgs)), '');
  assert.deepEqual(await next(first, 'friend_result'), { type: 'friend_result', ...friendArgs });
  assert.equal(await command(first, 'syncFriends', '{"requestId":"sync","limit":1,"refresh":null}'), 'invalid_input');
  assert.equal(await command(first, 'syncFriends', '{"requestId":"sync","limit":1}'), '');
  assert.deepEqual(await next(first, 'friends_synced'), {
    type: 'friends_synced', requestId: 'sync', refresh: false, limit: 1, revision: '9223372036854775807',
  });
  const friendCursor = { requestId: 'page', collection: 'incoming', limit: 1, afterId: 'peer', afterRequestId: 'idempotent' };
  assert.equal(await command(first, 'listCachedFriends', JSON.stringify({ ...friendCursor, afterRequestId: 4 })), 'invalid_input');
  assert.equal(await command(first, 'listCachedFriends', JSON.stringify(friendCursor)), '');
  assert.deepEqual(await next(first, 'cached_friends'), { type: 'cached_friends', ...friendCursor });

  assert.equal(await command(first, 'listMessages', '{"conversationId":"room","limit":1,"after":23}'), 'invalid_input');
  assert.equal(await command(first, 'listMessages', '{"conversationId":"room","limit":1.5}'), 'invalid_input');
  assert.equal(await command(first, 'listMessages', '{"conversationId":"room","limit":1,"after":"9007199254740999"}'), '');
  assert.deepEqual(await next(first, 'messages'),
    { type: 'messages', room: 'room', limit: 1, after: '9007199254740999' });
  assert.equal(await command(first, 'listConversations', '{"limit":1,"pinnedFirst":"true"}'), 'invalid_input');
  assert.equal(await command(first, 'listConversations', '{"limit":1,"pinnedFirst":null}'), 'invalid_input');
  assert.equal(await command(first, 'listConversations', '{"limit":1,"after":"room"}'), '');
  assert.deepEqual(await next(first, 'conversations'), { type: 'conversations', limit: 1, after: 'room' });
  assert.equal(await command(first, 'listConversations', '{"limit":1,"after":"p:room","pinnedFirst":true}'), '');
  assert.deepEqual(await next(first, 'conversations'), {
    type: 'conversations', limit: 1, after: 'p:room', pinnedFirst: true,
  });
  const frame = '{"body":"fixture"}';
  assert.equal(await command(first, 'send', JSON.stringify({ frame })), '');
  assert.equal((await next(first, 'send_queued')).frame, frame);
  assert.equal(await command(first, 'setPushToken', '{"token":"fixture"}'), 'push_unavailable');
  assert.equal(await command(first, 'setPushNotificationPermission', '{"allowed":1}'), 'invalid_input');
  assert.equal(await command(first, 'setPushNotificationPermission', '{"allowed":false}'), '');
  assert.equal(await command(first, 'setPushNotificationPermission', '{"allowed":true}'), '');
  assert.deepEqual(primary.notificationPermissions, [false, true]);
  assert.equal(await command(first, 'unknown', '[]'), 'invalid_input');
  assert.equal(await command(first, 'unknown', '{}'), 'unsupported_method');

  await command(first, 'resume', '{}');
  const { request: stale } = await next(first, 'credential_required');
  primary.emit('old_event');
  primary.emit('cached_friends', { requestId: 'old_cache' });
  let replies = 0;
  const staleCommand = new Promise(resolve => app.invokeSession(first, 'resume', '{}', code => {
    replies++;
    resolve(code);
  }));
  const second = open('secondary');
  assert.equal(app.provideCredential(first, stale, 'fixture', future), false);
  assert.equal(await staleCommand, 'closed');
  assert.equal((await next(second, 'credential_required')).account, 'secondary');
  assert.equal(primary.closed, true);
  assert.equal(primary.authorizations.length, 1);
  assert.equal(events.filter(event => event.session === first).length, 0);
  assert.equal(replies, 1);
  assert.equal(workers.size, 1);

  await command(second, 'resume', '{}');
  const outstanding = await next(second, 'credential_required');
  const longMethod = 'x'.repeat(33);
  const largeJson = ' '.repeat(256 * 1024 + 1);
  assert.equal(await command(second, longMethod, '{}'), 'invalid_input');
  assert.equal(await command(second, 'listMessages', largeJson), 'invalid_input');
  assert.equal(await command(second, 'logout', '{}'), '');
  assert.equal(app.rejectCredential(second, outstanding.request), false);
  const afterLogout = await Promise.all([
    command(second, 'listMessages', '[]'),
    command(second, 'unknown', '{}'),
    command(second, longMethod, '{}'),
    command(second, 'listMessages', largeJson),
  ]);
  assert.deepEqual(afterLogout, ['closed', 'closed', 'closed', 'closed'],
    'commands after logout returned ' + afterLogout.join(', '));
  assert.equal((await next(second, 'push_unregistered')).type, 'push_unregistered');
  assert.equal(await command(second, 'listCachedFriends', '{}'), 'closed');
  assert.ok(!events.some(event => event.session === second &&
    (event.type === 'cached_friends' || event.type === 'friend_result')), 'friend event after logout');
  assert.equal(app.closeSession(second), true);
  assert.equal(app.closeSession(second), false);
  // An immediate reopen shares the FIFO until the old store has closed.
  const reopened = open('primary');
  assert.equal((await next(reopened, 'credential_required')).account, 'primary');
  assert.equal(nativeSessions.at(-1).storageRoot, primary.storageRoot);
  assert.equal(app.closeSession(reopened), true);
  await until(() => !workers.size, 'the closed session left a worker running');
  assert.equal(nativeSessions.length, 3);
  assert.ok(nativeSessions.every(session => session.closed));

  const remote = open('primary', 'https://another.example');
  assert.equal((await next(remote, 'credential_required')).account, 'primary');
  const another = nativeSessions.at(-1);
  assert.notEqual(another.storageRoot, primary.storageRoot,
    'the same account must not share SQLite or its outbox across gateways');

  const alias = open('primary', 'https://ANOTHER.example:0443/');
  await next(alias, 'credential_required');
  assert.equal(nativeSessions.at(-1).origin, 'https://another.example');
  assert.equal(nativeSessions.at(-1).storageRoot, another.storageRoot, 'equivalent origins share the same store');

  const otherPort = open('primary', 'https://another.example:9443');
  await next(otherPort, 'credential_required');
  assert.notEqual(nativeSessions.at(-1).storageRoot, another.storageRoot, 'each gateway port gets its own store');

  const otherAccount = open('secondary', 'https://another.example/');
  await next(otherAccount, 'credential_required');
  assert.notEqual(nativeSessions.at(-1).storageRoot, another.storageRoot, 'each account gets its own store');
  const originKey = createHash('sha256').update('https://another.example\nprimary').digest('hex');
  assert.equal(another.storageRoot, '/sandbox/newim_origin-' + originKey,
    'a digest-shaped legacy account must not occupy the new session directory');

  for (const invalid of [
    'http://another.example', 'https://user@another.example', 'https://another.example:0',
    'https://another.example:65536', 'https://another.example/a/..', 'https://another.example?',
  ]) {
    const before = nativeSessions.length;
    const failed = open('primary', invalid);
    assert.equal((await next(failed, 'adapter_error')).code, 'invalid_input');
    assert.equal(nativeSessions.length, before, 'invalid origin cannot open local storage');
    assert.equal(app.closeSession(failed), false);
  }
  await until(() => !workers.size, 'the failed open left a worker running');
  assert.ok(nativeSessions.every(session => session.closed));
  console.log('NewIM UTS Harmony bridge order passed in the host Worker harness');
}

check().catch(error => {
  console.error(error);
  process.exitCode = 1;
});

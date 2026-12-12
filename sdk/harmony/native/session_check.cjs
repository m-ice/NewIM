const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { createHash } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const https = require('node:https');
const os = require('node:os');
const path = require('node:path');
const readline = require('node:readline');
const { setTimeout: pause } = require('node:timers/promises');
const { compileFunction } = require('node:vm');

const [addon, fixture, source, compiler] = process.argv.slice(2).map(arg => path.resolve(arg));
const native = require(addon);
const ts = require(compiler);
const store = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'newim-session-'));
const runtime = path.join(store, 'runtime.cjs');
const account = 'fixture_account';
const room = 'fixture_room';
const bearer = 'synthetic-session-fixture';
const registration = '/api/v1/push/registration';
const recordPath = path.join(store, 'pushkit-registration.json');

class PushStore {
  constructor(origin) { this.origin = origin; }
  read() {
    return fs.existsSync(recordPath) ? JSON.parse(fs.readFileSync(recordPath, 'utf8')) :
      { disabled: false, pendingPut: false };
  }
  write(next) {
    if (this.failVersion !== undefined && next.version === this.failVersion && !next.pendingPut) {
      this.failVersion = undefined;
      throw new Error('fixture: temporarily unavailable push storage');
    }
    fs.writeFileSync(recordPath + '.tmp', JSON.stringify(next), { mode: 0o600 });
    fs.renameSync(recordPath + '.tmp', recordPath);
  }
  fingerprint(token) {
    return createHash('sha256').update(this.origin + '\n' + token).digest('base64');
  }
}

class Core {
  constructor(user = account) {
    assert.match(user, /^[a-zA-Z0-9_-]{1,128}$/);
    const directory = path.join(store, user);
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    this.handle = native.open(directory, user);
  }

  submit(input) { native.submit(this.handle, input); }
  next() { return native.next(this.handle); }
  close() { native.close(this.handle); }
}

class Transport {
  constructor(settings) {
    this.settings = settings;
    this.profileRequests = 0;
    this.directoryRequests = 0;
    this.pushCalls = [];
  }

  request(method, route, token, body, maximumBytes) {
    if (route === '/api/v1/users/me') this.profileRequests++;
    if (route.startsWith('/api/v1/sync/') && route !== '/api/v1/sync/messages') this.directoryRequests++;
    if (route === registration) this.pushCalls.push([method, JSON.parse(body)]);
    let operation;
    const response = new Promise((resolve, reject) => {
      operation = https.request(this.settings.origin + route, {
        method, ca: this.settings.pem, headers: {
          Authorization: 'Bearer ' + token,
          'Content-Type': 'application/json',
          'Content-Length': Buffer.byteLength(body),
        },
      }, reply => {
        let size = 0;
        const buffers = [];
        reply.on('data', part => {
          size += part.length;
          if (size <= maximumBytes) buffers.push(part);
          else operation.destroy(new Error('body limit'));
        });
        reply.on('end', () => resolve({ status: reply.statusCode, body: Buffer.concat(buffers).toString('utf8') }));
        reply.on('error', reject);
      });
      operation.on('error', reject);
      operation.setTimeout(4000, () => operation.destroy(new Error('request timed out')));
      operation.end(body);
    });
    return { response, cancel: () => operation?.destroy(new Error('canceled')) };
  }

  open(token) {
    const socket = native.wssOpen(this.settings.origin, token, this.settings.pem);
    return {
      subscribe: body => native.wssSubscribe(socket, body),
      next: () => native.wssNext(socket),
      close: () => native.wssClose(socket),
    };
  }
}

async function until(read, label) {
  const expires = Date.now() + 6500;
  while (Date.now() < expires) {
    const value = read();
    if (value) return value;
    await pause(15);
  }
  assert.fail(label);
}

function collect() {
  const events = [];
  return {
    store: event => events.push(JSON.parse(event.json)),
    read: type => until(() => {
      const failure = events.find(event => event.type === 'adapter_error');
      assert.equal(failure, undefined, failure?.code);
      const index = events.findIndex(event => event.type === type);
      return index >= 0 ? events.splice(index, 1)[0] : undefined;
    }, 'event missing: ' + type),
    count: type => events.filter(event => event.type === type).length,
  };
}

async function exercise(Session, settings) {
  let network;
  let completeObsolete;
  let attempts = 0;
  const transport = new Transport(settings);
  const credential = () => ({ bearer, expiresAtMs: Date.now() + 60000 });
  const provider = async request => {
    assert.equal(request.account, account);
    if (++attempts === 1) {
      return new Promise(resolve => { completeObsolete = resolve; });
    }
    return credential();
  };
  const events = collect();
  const push = new PushStore(settings.origin);
  const session = new Session(account, new Core(), transport, provider, events.store, push);
  const watch = receive => {
    network = receive;
    return () => { network = undefined; };
  };
  try {
    session.start(watch);
    assert.throws(() => session.setPushToken('invalid token'), { code: 'NEWIM_PUSH_TOKEN_INVALID' });
    session.setPushToken('fixture_first_token');
    session.selectConversation(room);
    network('network_available');
    await until(() => completeObsolete, 'credential callback was not started');
    network('network_lost');
    completeObsolete(credential());
    await pause(80);
    assert.equal(transport.profileRequests, 0, 'retired credential made a profile request');
    assert.equal(transport.pushCalls.length, 0, 'an unverified credential made a push request');
    network('network_available');
    await events.read('ready');
    assert.equal(transport.profileRequests, 1);
    session.listConversations(1);
    const legacy = await events.read('conversations');
    assert.deepEqual(legacy.items.map(item => item.conversationId), [room]);
    assert.equal(legacy.next, room);
    session.listConversations(1, legacy.next, false);
    assert.deepEqual((await events.read('conversations')).items.map(item => item.conversationId), ['fixture_room_pinned']);
    session.listConversations(1, undefined, true);
    const pinned = await events.read('conversations');
    assert.deepEqual(pinned.items.map(item => item.conversationId), ['fixture_room_pinned']);
    assert.equal(pinned.items[0].settings.pinned, true);
    assert.throws(() => session.listConversations(1, legacy.next, true), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
    session.listConversations(1, pinned.next, true);
    const ordinary = await events.read('conversations');
    assert.deepEqual(ordinary.items.map(item => item.conversationId), [room]);
    assert.equal(ordinary.next, null);
    await events.read('push_registered');
    assert.equal(push.read().version, '1');
    assert.equal(push.read().pendingPut, false);
    const saved = fs.readFileSync(recordPath, 'utf8');
    assert.equal(saved.includes(bearer) || saved.includes('fixture_first_token'), false);
    await events.read('messages_changed');
    session.listMessages(room, 10);
    const initial = await events.read('messages');
    assert.deepEqual(initial.items.map(item => [item.clientMsgId, item.conversationSeq]), [['incoming', '1']]);
    const beforeClick = transport.directoryRequests;
    session.syncFromNotification('unsupported');
    assert.equal(transport.directoryRequests, beforeClick);
    session.syncFromNotification('sync');
    await until(() => transport.directoryRequests > beforeClick, 'notification did not refresh from the gateway');

    session.setPushToken('fixture_rotated_token');
    await events.read('push_registration_retry');
    assert.equal(push.read().pendingPut, true);
    session.setPushEnabled(false);
    await events.read('push_cleanup_unconfirmed');
    session.setPushNotificationPermission(false);
    session.setPushNotificationPermission(true);
    await pause(5100);
    assert.deepEqual(transport.pushCalls, [
      ['PUT', { provider: 'pushkit', token: 'fixture_first_token' }],
      ['PUT', { provider: 'pushkit', token: 'fixture_rotated_token' }],
    ]);
    assert.equal(events.count('push_unregistered'), 0);
    assert.deepEqual(push.read(), {
      disabled: true, pendingPut: true, version: '1', authorization: push.fingerprint(bearer),
    });

    session.send(JSON.stringify({ protocolVersion: 1, kind: 'send', body: {
      clientMsgId: 'outgoing', conversationId: room, version: 1, type: 'text', payload: { text: 'fixture' },
    } }));
    assert.equal((await events.read('send_queued')).clientMsgId, 'outgoing');
    assert.equal((await events.read('send_ack')).clientMsgId, 'outgoing');
    network('network_lost');
    network('network_available');
    await events.read('ready');
    session.listMessages(room, 10);
    const restored = await events.read('messages');
    assert.deepEqual(restored.items.map(item => [item.clientMsgId, item.conversationSeq]),
      [['incoming', '1'], ['outgoing', '2']]);

    session.listMessages(room, 10);
    session.logout();
    await pause(40);
    assert.equal(events.count('messages'), 0, 'a callback escaped after logout');
    assert.throws(() => session.listMessages(room, 10), { code: 'NEWIM_SESSION_CLOSED' });
  } finally {
    session.close();
    assert.equal(network, undefined);
  }

  const next = collect();
  const reopenedTransport = new Transport(settings);
  const reopenedPush = new PushStore(settings.origin);
  const reopened = new Session(account, new Core(), reopenedTransport, async () => credential(), next.store,
    reopenedPush);
  try {
    reopened.start(watch);
    reopened.setPushToken('fixture_rotated_token');
    reopened.selectConversation(room);
    network('network_available');
    await next.read('ready');
    reopened.listMessages(room, 10);
    const restored = await next.read('messages');
    assert.deepEqual(restored.items.map(item => item.clientMsgId), ['incoming', 'outgoing']);
    assert.equal(reopenedTransport.pushCalls.length, 0, 'opt-out did not survive reopening');
    reopenedPush.failVersion = '2';
    reopened.setPushEnabled(true);
    await next.read('push_registration_retry');
    assert.equal(reopenedPush.read().pendingPut, true);
    await next.read('push_registered');
    assert.equal(reopenedPush.read().version, '2');
    assert.deepEqual(reopenedTransport.pushCalls, [
      ['PUT', { provider: 'pushkit', token: 'fixture_rotated_token' }],
    ]);
  } finally {
    reopened.close();
  }

  const mismatched = collect();
  const mismatchTransport = new Transport(settings);
  const mismatch = new Session(account, new Core(), mismatchTransport, async () => credential(), mismatched.store,
    new PushStore('https://different-origin.invalid'));
  try {
    mismatch.start(watch);
    network('network_available');
    await mismatched.read('ready');
    mismatch.setPushEnabled(false);
    await mismatched.read('push_cleanup_unconfirmed');
    assert.equal(mismatchTransport.pushCalls.length, 0, 'another origin retired a stored version');
    assert.equal(push.read().version, '2');
    mismatch.logout();
    await mismatched.read('push_cleanup_unconfirmed');
    assert.equal(mismatchTransport.pushCalls.length, 0, 'logout retired a registration from another origin');
  } finally {
    mismatch.close();
  }

  const retiring = collect();
  const retireTransport = new Transport(settings);
  const retire = new Session(account, new Core(), retireTransport, async () => credential(), retiring.store, push);
  try {
    retire.start(watch);
    network('network_available');
    await retiring.read('push_unregistered');
    assert.deepEqual(retireTransport.pushCalls, [['DELETE', { provider: 'pushkit', version: '2' }]]);

    retire.setPushToken('fixture_rotated_token');
    retire.setPushEnabled(true);
    await retiring.read('push_registered');
    assert.equal(push.read().version, '3');
    retire.setPushNotificationPermission(false);
    await retiring.read('push_unregistered');
    assert.equal(push.read().disabled, false, 'system permission changed account preference');
    assert.deepEqual(retireTransport.pushCalls.at(-1), ['DELETE', { provider: 'pushkit', version: '3' }]);
    const callsAfterRevocation = retireTransport.pushCalls.length;
    retire.setPushToken('fixture_while_denied');
    retire.setPushNotificationPermission(true);
    await pause(80);
    assert.equal(retireTransport.pushCalls.length, callsAfterRevocation, 'grant reused a cleared or late token');
    retire.setPushToken('fixture_rotated_token');
    await retiring.read('push_registered');
    assert.equal(push.read().version, '4');
    retire.logout();
    await until(() => push.read().version === undefined, 'logout did not retire the registration');
    assert.deepEqual(retireTransport.pushCalls.at(-1), ['DELETE', { provider: 'pushkit', version: '4' }]);
    const logoutState = { cleanupEvents: retiring.count('push_unregistered'), disabled: push.read().disabled };
    assert.deepEqual(logoutState, { cleanupEvents: 1, disabled: false },
      'unexpected logout cleanup and preference state: ' + JSON.stringify(logoutState));
  } finally {
    retire.close();
  }

  const closedEvents = collect();
  const closed = new Session(account, new Core(), new Transport(settings), async () => credential(), closedEvents.store, push);
  closed.logout();
  closed.close();
  await pause(0);
  assert.equal(closedEvents.count('push_unregistered'), 0, 'push cleanup callback escaped a closed session');

  const reloginEvents = collect();
  const reloginTransport = new Transport(settings);
  let credentialRequests = 0;
  const relogin = new Session(account, new Core(), reloginTransport, async () => {
    if (++credentialRequests > 1) return new Promise(() => {});
    return credential();
  }, reloginEvents.store, push);
  try {
    relogin.start(watch);
    relogin.setPushToken('fixture_rotated_token');
    network('network_available');
    await reloginEvents.read('ready');
    await reloginEvents.read('push_registered');
    assert.equal(push.read().version, '5');
    assert.deepEqual(reloginTransport.pushCalls, [['PUT', { provider: 'pushkit', token: 'fixture_rotated_token' }]]);

    // Hold the successful PUT response until the SDK has retired the session credential.
    let putResponse;
    let releasePut;
    let rejectDirectory = false;
    const delay = new Promise(resolve => { releasePut = resolve; });
    const request = reloginTransport.request.bind(reloginTransport);
    reloginTransport.request = (...args) => {
      if (rejectDirectory && args[1].startsWith('/api/v1/sync/')) {
        rejectDirectory = false;
        return { response: Promise.resolve({ status: 401, body: '' }), cancel() {} };
      }
      const call = request(...args);
      if (args[0] !== 'PUT' || args[1] !== registration) return call;
      putResponse = call.response;
      return { ...call, response: putResponse.then(reply => delay.then(() => reply)) };
    };
    relogin.setPushToken('fixture_logout_token');
    assert.equal((await putResponse).status, 200);
    assert.equal(push.read().pendingPut, true);
    rejectDirectory = true;
    relogin.refreshDirectory();
    // Wait for credential acquisition before logging out.
    await until(() => credentialRequests > 1, 'session did not request a fresh credential');
    relogin.logout();
    releasePut();
    await reloginEvents.read('push_unregistered');
    assert.deepEqual(reloginTransport.pushCalls.slice(1), [
      ['PUT', { provider: 'pushkit', token: 'fixture_logout_token' }],
      ['DELETE', { provider: 'pushkit', version: '6' }],
    ]);
    assert.deepEqual(push.read(), { disabled: false, pendingPut: false });
    assert.equal(reloginEvents.count('push_registered'), 0);
  } finally {
    relogin.close();
  }
}

function transpile(input) {
  return ts.transpileModule(fs.readFileSync(input, 'utf8'), {
    fileName: path.basename(input, '.ets') + '.ts',
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  }).outputText;
}

async function checkSettingsTransport() {
  const input = path.join(path.dirname(source), 'SystemTransport.ets');
  const exported = {};
  const caPath = '/fixture/newim-ca.pem';
  const origin = 'https://fixture.invalid';
  const route = '/api/v1/conversations/Fixture_Room-1/settings';
  const patch = '{"expectedVersion":"0","draft":"鸿蒙草稿"}';
  const friend = '/api/v1/friends/list';
  const rejected = '{"version":1,"error":{"code":"AUTH_INVALID_TOKEN"}}';
  const protocolError = { code: 'NEWIM_HTTP_PROTOCOL' };
  let send;
  let closed = 0;
  let friendBody = rejected;
  class Request {
    constructor(url, method, headers, body) { Object.assign(this, { url, method, headers, body }); }
  }
  const http = {
    RequestMethod: { GET: 'GET', POST: 'POST' }, HttpDataType: { STRING: 'string' }, HttpProtocol: { HTTP1_1: '1.1' },
    createHttp: () => ({ request: async (url, options) => {
      assert.equal(options.caPath, caPath);
      assert.equal(options.maxRedirects, 0);
      if (url === origin + friend) {
        assert.equal(options.method, 'POST');
        assert.equal(options.extraData, '{}');
        assert.equal(options.usingProxy, false);
        assert.equal(options.maxLimit, 65536);
        return { responseCode: 401, result: friendBody };
      }
      assert.equal(url, origin + route);
      assert.equal(options.method, 'GET');
      assert.equal(options.extraData, undefined);
      return { responseCode: 200, result: '{}' };
    }, destroy() {} }),
  };
  const rcp = { Request, createSession: () => ({
    fetch: request => send(request), close: () => { closed++; },
  }) };
  const platform = {
    '@kit.CoreFileKit': { fileIo: { statSync: () => ({ size: 11, isFile: () => true }),
      readTextSync: () => 'fixture PEM' } },
    '@kit.NetworkKit': { http },
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: 23 } },
    '@kit.ArkTS': { util: { TextDecoder: { create: (encoding, options) => {
      const decoder = new TextDecoder(encoding, options);
      return { decodeToString: bytes => decoder.decode(bytes) };
    } } } },
    '@kit.RemoteCommunicationKit': { rcp },
    'libnewim_harmony.so': {},
  };
  compileFunction(transpile(input), ['require', 'exports'])(name => {
    assert.ok(Object.hasOwn(platform, name), name);
    return platform[name];
  }, exported);
  const transport = new exported.SystemTransport(origin, caPath);
  assert.deepEqual(await transport.request('GET', route, bearer, '', 65536).response, { status: 200, body: '{}' });
  assert.throws(() => transport.request('GET', route, bearer, '{}', 65536), protocolError);
  assert.throws(() => transport.request('PATCH', '/api/v1/sync/bootstrap', bearer, patch, 65536), protocolError);
  assert.throws(() => transport.request('GET', friend, bearer, '', 65536), protocolError);
  assert.throws(() => transport.request('POST', friend, bearer, '', 65536), protocolError);
  assert.throws(() => transport.request('POST', '/api/v1/friends/unknown', bearer, '{}', 65536), protocolError);
  assert.deepEqual(await transport.request('POST', friend, bearer, '{}', 65536).response,
    { status: 401, body: rejected });
  friendBody = undefined;
  assert.deepEqual(await transport.request('POST', friend, bearer, '{}', 65536).response,
    { status: 401, body: '' });
  send = async request => {
    assert.equal(request.url, origin + route);
    assert.equal(request.method, 'PATCH');
    assert.equal(request.headers.authorization, 'Bearer ' + bearer);
    assert.equal(request.body, patch);
    assert.equal(request.configuration.transfer.autoRedirect, false);
    assert.equal(request.configuration.proxy, 'no-proxy');
    assert.deepEqual(request.configuration.security.remoteValidation, { filePath: caPath });
    const bytes = Buffer.from('鸿蒙');
    request.destination(Uint8Array.from(bytes.subarray(0, 2)).buffer);
    request.destination(Uint8Array.from(bytes.subarray(2)).buffer);
    return { statusCode: 200 };
  };
  assert.deepEqual(await transport.request('PATCH', route, bearer, patch, 65536).response,
    { status: 200, body: '鸿蒙' });
  await assert.rejects(transport.request('PATCH', route, bearer, patch, 2).response, protocolError);
  send = async () => ({ statusCode: 302 });
  await assert.rejects(transport.request('PATCH', route, bearer, patch, 65536).response, protocolError);
  let resolve;
  send = () => new Promise(done => { resolve = done; });
  const pending = transport.request('PATCH', route, bearer, patch, 65536);
  pending.cancel();
  pending.cancel();
  resolve({ statusCode: 200 });
  await assert.rejects(pending.response, protocolError);
  assert.equal(closed, 4);
  console.log('ArkTS settings transport host check passed method scope, CA, response bound and cancellation');
}

function loadReferenceGateway(harmony) {
  const reference = path.join(harmony, 'example', 'entry', 'src', 'main', 'ets');
  const friends = {};
  compileFunction(transpile(path.join(reference, 'ReferenceFriends.ets')), ['exports'])(friends);
  const fileIo = {
    OpenMode: { CREATE: fs.constants.O_CREAT, TRUNC: fs.constants.O_TRUNC, WRITE_ONLY: fs.constants.O_WRONLY },
    openSync: (name, flags) => ({ fd: fs.openSync(name, flags, 0o600) }),
    writeSync: fs.writeSync,
    closeSync: file => fs.closeSync(file.fd),
    renameSync: fs.renameSync,
  };
  const exported = {};
  compileFunction(transpile(path.join(reference, 'ReferenceGateway.ets')), ['require', 'exports'])(name => {
    if (name === './ReferenceFriends') return friends;
    if (name === '@kit.CoreFileKit') return { fileIo };
    assert.fail('unexpected gateway import: ' + name);
  }, exported);
  return exported.ReferenceGateway;
}

async function checkReferenceGateway(Session) {
  const harmony = path.resolve(path.dirname(source), '../../../..');
  const ReferenceGateway = loadReferenceGateway(harmony);
  const server = spawn('python3', ['-B', path.join(harmony, 'device_fixture.py'), '--stdio'],
    { stdio: ['pipe', 'pipe', 'inherit'] });
  const exited = once(server, 'exit');
  const lines = readline.createInterface({ input: server.stdout });
  const startup = setTimeout(() => server.stdin.end(), 100000);
  try {
    const line = await Promise.race([
      once(lines, 'line').then(([value]) => value),
      exited.then(() => { throw new Error('real friend fixture exited before startup'); }),
    ]);
    clearTimeout(startup);
    const settings = JSON.parse(line);
    const peerStep = async phase => {
      const reply = once(lines, 'line', { signal: AbortSignal.timeout(15000) });
      server.stdin.write(phase + '\n');
      assert.equal((await reply)[0], phase);
    };
    let scenario;
    let switched;
    const run = async (mode, credential) => {
      if (mode !== 'second') {
        const next = { ...settings.secondary, conversationId: settings.otherRoom };
        scenario = new ReferenceGateway(store, settings.room, { run: 'a'.repeat(32), mode, next },
          account => { switched = account; });
      }
      const transport = new Transport(settings);
      const observed = collect();
      // Keep any early friend response pending until the post-write connection is ready.
      let release;
      const refreshed = new Promise(resolve => { release = resolve; });
      const request = transport.request.bind(transport);
      transport.request = (...args) => {
        const call = request(...args);
        if (mode !== 'live' || !args[1].startsWith('/api/v1/friends/')) return call;
        return { ...call, response: call.response.then(reply => refreshed.then(() => reply)) };
      };
      let failure;
      const waitFor = (...phases) => until(() => {
        if (failure) throw failure;
        const report = JSON.parse(fs.readFileSync(path.join(store, 'newim-gateway-result.json'), 'utf8'));
        assert.ok(!report.phases.includes('failed'), 'gateway failed at ' + report.phases.join(', '));
        return phases.every(phase => report.phases.includes(phase));
      }, 'missing gateway phases: ' + phases.join(', '));
      let network;
      let providerCalls = 0;
      const session = new Session(credential.account, new Core(credential.account), transport,
        async () => {
          providerCalls++;
          return mode === 'second' ? { ...credential, expiresAtMs: Date.now() + 4000 } : credential;
        }, event => {
          try {
            observed.store(event);
            scenario.handle(event, session);
            if (event.type === 'ready' && observed.count('conversation_settings') === 2) release();
            if (event.type === 'friend_failed') {
              throw new Error('friend request failed: ' + JSON.parse(event.json).requestId);
            }
          } catch (error) {
            failure = error;
          }
        });
      try {
        assert.throws(() => session.friendRequest('bad', '[]'), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
        session.start(receive => {
          network = receive;
          network('network_available');
          return () => {};
        });
        session.selectConversation(mode === 'second' ? settings.otherRoom : settings.room);
        if (mode === 'live') {
          await waitFor('settings_written', 'ack', 'friends_written');
          await peerStep('live');
          await waitFor('received');
          network('network_lost');
          await peerStep('offline');
          network('network_available');
          await waitFor('recovered');
        } else if (mode === 'reopen') {
          await waitFor('settings_reopened', 'reopened', 'friends_reopened');
          assert.equal(switched?.account, settings.secondary.account);
        } else {
          await waitFor('friends_isolated', 'isolated');
          const application = JSON.stringify({ operation: 'apply', requestId: 'harmony_outgoing',
            peerId: settings.peer.account, message: '好友申请' });
          session.friendRequest('created', application);
          const created = await observed.read('friend_result');
          assert.equal(created.requestId, 'created');
          assert.equal(created.result.application.state, 'pending');
          session.friendRequest('retried', application);
          const retried = await observed.read('friend_result');
          assert.equal(retried.requestId, 'retried');
          assert.deepEqual(retried.result, created.result);

          network('network_lost');
          await observed.read('authorization_pending');
          assert.equal(providerCalls, 1, 'offline expiry unexpectedly requested another credential');
          assert.throws(() => session.listCachedFriends('expired', 'friends', 1), { code: 'NEWIM_NATIVE_BUSY' });
        }
        if (failure) throw failure;
      } finally {
        release();
        session.close();
      }
    };
    await run('live', settings.primary);
    await run('reopen', settings.primary);
    await run('second', switched);
    const reply = await new Transport(settings).request('POST', '/api/v1/friends/list',
      settings.primary.bearer, '{}', 65536).response;
    assert.equal(reply.status, 200);
    assert.deepEqual(JSON.parse(reply.body).page.items, []);
    await checkOfflinePushRejection(Session, settings);
    console.log('ArkTS gateway passed TLS and PostgreSQL, settings, friends, offline recovery, reopen and account isolation');
  } finally {
    clearTimeout(startup);
    server.stdin.end();
    const stop = setTimeout(() => server.kill(), 30000);
    const [code] = await exited;
    clearTimeout(stop);
    lines.close();
    assert.equal(code, 0, 'real friend fixture cleanup did not complete');
  }
}

async function checkOfflinePushRejection(Session, settings) {
  const user = settings.primary;
  const transport = new Transport(settings);
  const request = transport.request.bind(transport);
  transport.request = (...args) => args[1] === registration
    ? { response: Promise.resolve({ status: 401, body: '' }), cancel() {} }
    : request(...args);
  let record = { disabled: false, pendingPut: false };
  const push = {
    read: () => record,
    write: next => { record = next; },
    fingerprint: value => createHash('sha256').update(value).digest('base64'),
  };
  const observed = collect();
  let network;
  let providers = 0;
  const session = new Session(user.account, new Core(user.account), transport, async () => {
    providers++;
    return user;
  }, observed.store, push);
  try {
    session.start(receive => {
      network = receive;
      receive('network_available');
      return () => {};
    });
    await observed.read('ready');
    network('network_lost');
    session.setPushToken('rejected_push_fixture');
    await observed.read('authorization_pending');
    await observed.read('push_registration_rejected');
    assert.equal(providers, 1);
    assert.throws(() => session.listCachedFriends('rejected', 'friends', 1), { code: 'NEWIM_NATIVE_BUSY' });
  } finally {
    session.close();
  }
}

async function checkOrderedFriendEvents(Session) {
  const effects = [];
  const publish = (...next) => effects.push(...next.map(value => JSON.stringify(value)));
  const core = {
    submit(input) {
      const { event } = JSON.parse(input);
      switch (event.type) {
      case 'network_available': publish({ type: 'credentials_required', operation: '1', cause: 'missing' }); break;
      case 'credentials': publish({ type: 'ready' }); break;
      case 'network_changed': publish({ type: 'credentials_required', operation: '2', cause: 'expired' }); break;
      case 'refresh_directory':
        publish({ type: 'directory_changed' }, { type: 'cached_friends', items: [] },
          { type: 'friend_result', requestId: 'confirmed', operation: 'remove', result: { removed: true } });
        break;
      }
    },
    next: () => effects.shift(),
    close() {},
  };
  const transport = { request: () => ({ response: Promise.resolve({
    status: 200, body: JSON.stringify({ version: 1, profile: { userId: account } }),
  }), cancel() {} }) };
  const events = [];
  let network;
  const session = new Session(account, core, transport,
    async () => ({ bearer, expiresAtMs: Date.now() + 60000 }),
    event => {
      events.push(event.type);
      if (event.type === 'directory_changed') network('network_changed');
    });
  try {
    session.start(receive => { network = receive; return () => {}; });
    network('network_available');
    await until(() => events.includes('ready'), 'initial authorization did not complete');
    session.refreshDirectory();
    await until(() => events.includes('authorization_pending'), 'authorization event did not arrive');
    assert.deepEqual(events.slice(0, 4), ['ready', 'directory_changed', 'friend_result', 'authorization_pending']);
    assert.ok(!events.includes('cached_friends'), 'a stale cache page escaped during reauthorization');
  } finally {
    session.close();
  }
}

async function checkNetworkRegistrationRecovery() {
  const input = path.join(path.dirname(source), 'SystemTransport.ets');
  const exported = {};
  const registrations = [];
  const timers = new Map();
  const listeners = new Map();
  let nextTimer = 0;
  let netId = 0;
  let removals = 0;
  let registerError;
  let readDefault = async () => ({ netId });
  const connection = {
    createNetConnection: () => ({
      on(type, callback) { listeners.set(type, callback); },
      register(callback) {
        if (registerError) {
          const error = registerError;
          registerError = undefined;
          throw error;
        }
        registrations.push(callback);
      },
      unregister(callback) { removals++; callback(); },
    }),
    getDefaultNet: () => readDefault(),
  };
  function runRetry() {
    assert.equal(timers.size, 1, 'a temporary network service error should schedule a retry');
    const [id, callback] = timers.entries().next().value;
    timers.delete(id);
    callback();
  }
  compileFunction(transpile(input), ['require', 'exports', 'setTimeout', 'clearTimeout'])(
    name => name === '@kit.NetworkKit' ? { connection } : {}, exported,
    (callback, delay) => {
      assert.ok(delay >= 1000, 'network service retries must be rate limited');
      timers.set(++nextTimer, callback);
      return nextTimer;
    },
    id => timers.delete(id),
  );
  const events = [];
  const stop = exported.watchDefaultNetwork(event => events.push(event));
  registrations.shift()({ code: 2100002 });
  await Promise.resolve();
  assert.deepEqual(events, ['network_lost']);
  registerError = { code: 2100003 };
  runRetry();
  assert.equal(registrations.length, 0);
  await Promise.resolve();
  assert.deepEqual(events, ['network_lost']);
  netId = 101;
  runRetry();
  assert.equal(registrations.length, 1);
  registrations.shift()();
  await Promise.resolve();
  assert.deepEqual(events, ['network_lost', 'network_available']);
  assert.equal(timers.size, 0);
  netId = 102;
  listeners.get('netAvailable')();
  await Promise.resolve();
  assert.deepEqual(events, ['network_lost', 'network_available', 'network_changed']);
  stop();
  assert.equal(removals, 1);

  const stopRetry = exported.watchDefaultNetwork(() => {});
  registrations.shift()({ code: 2100002 });
  assert.equal(timers.size, 1);
  stopRetry();
  assert.equal(timers.size, 0);
  assert.equal(removals, 1);

  const stopPending = exported.watchDefaultNetwork(() => assert.fail('closed network watcher published'));
  registrations.shift()({ code: 2100002 });
  runRetry();
  stopPending();
  registrations.shift()();
  await Promise.resolve();
  assert.equal(removals, 2, 'late successful registration must be removed');
  assert.equal(timers.size, 0);

  const stopDenied = exported.watchDefaultNetwork(() => {});
  registrations.shift()({ code: 201 });
  stopDenied();
  assert.equal(timers.size, 0, 'permission denial should not schedule another registration');

  netId = 0;
  registerError = { code: 2100002 };
  const initialEvents = [];
  const stopInitial = exported.watchDefaultNetwork(event => initialEvents.push(event));
  await Promise.resolve();
  assert.deepEqual(initialEvents, ['network_lost']);
  netId = 103;
  runRetry();
  assert.equal(registrations.length, 1);
  registrations.shift()();
  await Promise.resolve();
  assert.deepEqual(initialEvents, ['network_lost', 'network_available']);
  stopInitial();
  assert.equal(removals, 3);

  registerError = { code: 201 };
  assert.throws(() => exported.watchDefaultNetwork(() => {}), { message: 'NEWIM_NETWORK_START_FAILED' });
  assert.equal(timers.size, 0);
  console.log('ArkTS network registration host check passed recovery and shutdown');

  const flushed = () => new Promise(resolve => setImmediate(resolve));
  const lookupEvents = [];
  readDefault = () => Promise.reject({ code: 2100002 });
  const stopLookup = exported.watchDefaultNetwork(event => lookupEvents.push(event));
  registrations.shift()();
  await flushed();
  readDefault = async () => ({ netId });
  netId = 101;
  runRetry();
  await flushed();
  assert.deepEqual(lookupEvents, ['network_available']);
  assert.equal(registrations.length, 0, 'a lookup retry must not register another observer');

  readDefault = () => { throw { code: 2100003 }; };
  listeners.get('netCapabilitiesChange')();
  assert.equal(timers.size, 1);
  assert.deepEqual(lookupEvents, ['network_available'], 'a failed lookup does not prove that the last network was lost');
  readDefault = async () => ({ netId });
  netId = 102;
  listeners.get('netAvailable')();
  await flushed();
  assert.equal(timers.size, 0, 'a fresh network event supersedes a scheduled lookup');
  assert.deepEqual(lookupEvents, ['network_available', 'network_changed']);

  let failObsolete;
  readDefault = () => new Promise((_, reject) => { failObsolete = reject; });
  listeners.get('netLost')();
  readDefault = async () => ({ netId });
  listeners.get('netAvailable')();
  await flushed();
  failObsolete({ code: 2100002 });
  await flushed();
  assert.equal(timers.size, 0, 'an obsolete lookup must not retry');
  assert.deepEqual(lookupEvents, ['network_available', 'network_changed']);

  netId = 0;
  listeners.get('netLost')();
  await flushed();
  assert.equal(timers.size, 0, 'an available system service can confirm network loss without polling');
  assert.equal(lookupEvents.at(-1), 'network_lost');
  netId = 104;
  listeners.get('netAvailable')();
  await flushed();
  assert.equal(lookupEvents.at(-1), 'network_available');

  readDefault = () => Promise.reject({ code: 201 });
  listeners.get('netLost')();
  await flushed();
  assert.equal(timers.size, 0, 'an unauthorized lookup must not retry');
  assert.equal(lookupEvents.at(-1), 'network_lost');

  let failAfterStop;
  readDefault = () => new Promise((_, reject) => { failAfterStop = reject; });
  listeners.get('netAvailable')();
  readDefault = () => Promise.reject({ code: 2100002 });
  listeners.get('netAvailable')();
  await flushed();
  assert.equal(timers.size, 1);
  stopLookup();
  failAfterStop({ code: 2100002 });
  await flushed();
  assert.equal(timers.size, 0);
  assert.equal(removals, 4);

  const recoveryEvents = [];
  readDefault = async () => ({ netId: 105 });
  const stopRecovery = exported.watchDefaultNetwork(event => recoveryEvents.push(event));
  registrations.shift()({ code: 2100002 });
  await flushed();
  assert.deepEqual(recoveryEvents, ['network_available']);
  runRetry();
  readDefault = () => Promise.reject({ code: 2100003 });
  registrations.shift()({ code: 2100002 });
  await flushed();
  assert.deepEqual(recoveryEvents, ['network_available'], 'a lookup failure must keep the last network during registration retry');
  runRetry();
  readDefault = async () => ({ netId: 106 });
  registrations.shift()();
  await flushed();
  assert.deepEqual(recoveryEvents, ['network_available', 'network_changed']);
  assert.equal(timers.size, 0);
  stopRecovery();
  assert.equal(removals, 5);
  console.log('ArkTS default network lookup host check passed retry, ordering and shutdown');
}

async function checkPushKitSubscriptionRecovery() {
  const input = path.join(path.dirname(source), 'PushKit.ets');
  const compiled = compileFunction(transpile(input), ['require', 'exports', 'setTimeout', 'clearTimeout']);
  const registration = require(path.join(store, 'PushRegistration.js'));
  const transient = 1000900001;
  const flush = () => new Promise(resolve => setImmediate(resolve));

  function start(...errors) {
    const ability = {};
    const exported = {};
    const timers = new Map();
    const reads = [];
    const received = [];
    const unavailable = [];
    let nextTimer = 0;
    let observer;
    let attempts = 0;
    let removals = 0;
    const pushService = {
      on(type, target, callback) {
        assert.equal(type, 'tokenUpdate');
        assert.equal(target, ability);
        assert.equal(observer, undefined, 'registered duplicate Push Kit observer');
        attempts++;
        if (errors.length) throw { code: errors.shift() };
        observer = callback;
      },
      off(type, callback) {
        assert.equal(type, 'tokenUpdate');
        assert.equal(callback, observer);
        observer = undefined;
        removals++;
      },
      getToken() {
        return new Promise((resolve, reject) => reads.push({ resolve, reject }));
      },
    };
    compiled(name => {
      if (name === './PushRegistration') return registration;
      if (name === '@kit.PushKit') return { pushService };
      assert.fail('unexpected Push Kit dependency: ' + name);
    }, exported, (callback, delay) => {
      assert.ok(delay >= 1000, 'Push Kit retries must be rate limited');
      timers.set(++nextTimer, callback);
      return nextTimer;
    }, id => timers.delete(id));
    const stop = exported.watchPushKitToken(ability, token => received.push(token), () => unavailable.push(true));
    return {
      timers, reads, received, unavailable, stop,
      get attempts() { return attempts; },
      get removals() { return removals; },
      get observer() { return observer; },
      retry() {
        assert.equal(timers.size, 1, 'only one Push Kit retry may be pending');
        const [id, callback] = timers.entries().next().value;
        timers.delete(id);
        callback();
      },
    };
  }

  const recovered = start(transient, transient);
  assert.equal(recovered.reads.length, 1);
  recovered.reads[0].resolve('fixture_initial');
  await flush();
  assert.deepEqual(recovered.received, ['fixture_initial'], 'registration failure must not hide the fallback lookup');
  recovered.retry();
  assert.equal(recovered.reads.length, 1);
  recovered.retry();
  assert.equal(recovered.attempts, 3);
  assert.equal(recovered.timers.size, 0);
  recovered.reads[1].resolve('fixture_rotated_during_retry');
  await flush();
  assert.deepEqual(recovered.received, ['fixture_initial', 'fixture_rotated_during_retry']);
  const retiredObserver = recovered.observer;
  recovered.stop();
  recovered.stop();
  retiredObserver('fixture_after_stop');
  assert.equal(recovered.removals, 1);
  assert.deepEqual(recovered.received, ['fixture_initial', 'fixture_rotated_during_retry']);

  const newerLookup = start(transient);
  newerLookup.retry();
  newerLookup.reads[1].resolve('fixture_newer_lookup');
  await flush();
  newerLookup.reads[0].resolve('fixture_older_lookup');
  await flush();
  assert.deepEqual(newerLookup.received, ['fixture_newer_lookup']);
  newerLookup.stop();

  const newerEvent = start(transient);
  newerEvent.retry();
  newerEvent.observer('fixture_event');
  newerEvent.reads[1].reject({ code: 1000900008 });
  newerEvent.reads[0].resolve('fixture_initial_before_event');
  await flush();
  assert.deepEqual(newerEvent.received, ['fixture_event']);
  assert.equal(newerEvent.timers.size, 0, 'an obsolete lookup error must not schedule a retry');
  newerEvent.stop();

  const unchanged = start(transient);
  unchanged.reads[0].resolve('fixture_unchanged');
  await flush();
  unchanged.retry();
  unchanged.reads[1].resolve('fixture_unchanged');
  await flush();
  assert.deepEqual(unchanged.received, ['fixture_unchanged'], 'the recovery lookup must not duplicate a known token');
  unchanged.stop();

  const lookupRetry = start(transient);
  lookupRetry.reads[0].reject({ code: 1000900008 });
  await flush();
  lookupRetry.retry();
  assert.equal(lookupRetry.attempts, 2, 'the fallback lookup must not replace the pending registration retry');
  lookupRetry.reads[1].reject({ code: 1000900008 });
  await flush();
  lookupRetry.retry();
  assert.equal(lookupRetry.attempts, 2, 'the recovery lookup must reuse the existing observer');
  lookupRetry.reads[2].reject({ code: 1000900008 });
  await flush();
  assert.equal(lookupRetry.timers.size, 1);
  lookupRetry.observer('fixture_observed_after_lookup_failure');
  assert.equal(lookupRetry.timers.size, 0, 'a newer event cancels the scheduled recovery lookup');
  assert.deepEqual(lookupRetry.received, ['fixture_observed_after_lookup_failure']);
  lookupRetry.stop();

  const stopped = start(transient);
  assert.equal(stopped.timers.size, 1);
  const retiredRetry = stopped.timers.values().next().value;
  stopped.stop();
  assert.equal(stopped.timers.size, 0);
  retiredRetry();
  stopped.reads[0].resolve('fixture_stopped_lookup');
  await flush();
  assert.equal(stopped.attempts, 1, 'a queued retry must be inert after stop');
  assert.deepEqual(stopped.received, []);
  assert.deepEqual(stopped.unavailable, []);

  const denied = start(401);
  denied.reads[0].resolve('fixture_lookup_without_observer');
  await flush();
  assert.equal(denied.timers.size, 0, 'a Push Kit parameter error must not retry');
  assert.deepEqual(denied.received, ['fixture_lookup_without_observer']);
  denied.stop();
  console.log('ArkTS Push Kit subscription host check passed retries, token ordering and shutdown');
}

function checkReferencePush() {
  const input = path.join(__dirname, '../example/entry/src/main/ets/ReferencePush.ets');
  const exported = {};
  let allowed = true;
  let unavailable = false;
  compileFunction(transpile(input), ['require', 'exports'])(name => {
    if (name === '@kit.CoreFileKit') return {};
    assert.equal(name, '@kit.NotificationKit');
    return { notificationManager: { isNotificationEnabledSync: () => {
      if (unavailable) throw new Error('fixture: notification service unavailable');
      return allowed;
    } } };
  }, exported);
  const push = exported.referencePush;
  const commands = [];
  push.receivePermission(true);
  push.receiveToken('fixture_cached');
  allowed = false;
  const detach = push.listen(command => commands.push(command));
  assert.deepEqual(commands, [{ kind: 'push_permission', value: 'denied' }]);
  push.receiveToken('fixture_late');
  assert.equal(commands.length, 1);
  assert.equal(push.takeTokenRefreshRequest(), true);
  assert.equal(push.takeTokenRefreshRequest(), false);
  detach();
  allowed = true;
  push.receivePermission(true);
  push.receiveToken('fixture_granted');
  unavailable = true;
  commands.length = 0;
  push.listen(command => commands.push(command));
  assert.deepEqual(commands, []);
  push.receiveToken('fixture_unchecked');
  assert.deepEqual(commands, []);
  assert.equal(push.takeTokenRefreshRequest(), true);
  push.reset();
}

function checkReferenceAbilityPermissionRecovery() {
  let allowed = true;
  const notificationManager = { isNotificationEnabledSync: () => allowed };
  const push = {};
  const ability = {};
  const sourceDir = path.join(__dirname, '../example/entry/src/main/ets');
  const watchers = [];
  const modules = {
    '@kit.AbilityKit': { UIAbility: class { context = { filesDir: '/fixture' }; } },
    '@kit.ArkUI': {},
    '@kit.CoreFileKit': {},
    '@kit.NotificationKit': { notificationManager },
    '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error() {} } },
    '@newim/harmony': {
      pushKitSyncMarker() {},
      watchPushKitToken(_, receive) {
        const watcher = {
          stopped: false,
          deliver(token) { if (!this.stopped) receive(token); },
        };
        watchers.push(watcher);
        return () => { watcher.stopped = true; };
      },
    },
    './ReferencePush': push,
  };
  const load = name => modules[name];
  compileFunction(transpile(path.join(sourceDir, 'ReferencePush.ets')), ['require', 'exports'])(load, push);
  push.readReferenceSession = () => ({ pushKit: true });
  compileFunction(transpile(path.join(sourceDir, 'ReferenceAbility.ets')), ['require', 'exports', 'AppStorage'])(
    load, ability, { setOrCreate() {} },
  );
  const host = new ability.default();
  const commands = [];
  const detach = push.referencePush.listen(command => commands.push(command));
  try {
    host.onCreate({});
    host.onWindowStageCreate({ loadContent(_, done) { done({ code: 0 }); } });
    assert.equal(watchers.length, 1);
    const first = watchers[0];
    first.deliver('fixture_original');
    assert.deepEqual(commands.at(-1), { kind: 'push_token', value: 'fixture_original' });

    allowed = false;
    first.deliver('fixture_during_denial');
    assert.deepEqual(commands.at(-1), { kind: 'push_permission', value: 'denied' });
    const afterDenial = commands.length;
    allowed = true;
    first.deliver('fixture_retired');
    assert.equal(commands.length, afterDenial, 'the retired watcher still forwarded a token after permission recovered');
    assert.equal(first.stopped, true);

    host.onForeground();
    assert.equal(watchers.length, 2);
    assert.deepEqual(commands.at(-1), { kind: 'push_permission', value: 'granted' });
    watchers[1].deliver('fixture_refreshed');
    assert.deepEqual(commands.at(-1), { kind: 'push_token', value: 'fixture_refreshed' });
  } finally {
    host.onDestroy();
    detach();
  }
}

async function checkPushRetryAfterRotation(PushRegistration, settings) {
  const push = new PushStore(settings.origin);
  const transport = new Transport(settings);
  const events = [];
  const registrationState = new PushRegistration(push, transport, type => events.push(type));
  const originalToken = 'fixture_retry_original';
  const retiredToken = 'fixture_retry_retired';
  const wallClock = Date.now;
  const request = transport.request.bind(transport);
  let offset = 0;
  let received;
  let dropReply;
  const waitForRotation = new Promise(resolve => { dropReply = resolve; });

  transport.request = (...args) => {
    const call = request(...args);
    if (args[0] !== 'PUT' || args[1] !== registration || JSON.parse(args[3]).token !== retiredToken) {
      return call;
    }
    received = call.response;
    return { ...call, response: received.then(() => waitForRotation).then(() => {
      throw new Error('fixture: acknowledgement lost after commit');
    }) };
  };
  Date.now = () => wallClock() + offset;
  try {
    registrationState.authorize({ bearer, expiresAtMs: Date.now() + 60000 });
    registrationState.setToken(originalToken);
    await until(() => events.includes('push_registered'), 'initial token did not register');

    registrationState.setToken(retiredToken);
    const committed = await received;
    assert.equal(committed.status, 200);
    registrationState.setToken(originalToken);
    dropReply();
    await until(() => events.includes('push_registration_retry'), 'the uncertain PUT did not enter retry');
    assert.equal(push.read().pendingPut, true);
    assert.equal(transport.pushCalls.length, 2, 'token rotation skipped the retry delay');

    offset += 5100;
    registrationState.synchronize();
    assert.deepEqual(transport.pushCalls.at(-1), ['PUT', { provider: 'pushkit', token: originalToken }],
      'retry must submit the latest reported token, even if previously registered');
    assert.equal(transport.pushCalls.length, 3);
    await until(() => !push.read().pendingPut, 'latest registration was not confirmed');
    assert.equal(BigInt(push.read().version), BigInt(JSON.parse(committed.body).version) + 1n);

    const version = push.read().version;
    registrationState.logout();
    await until(() => events.includes('push_unregistered'), 'latest registration was not cleaned up');
    assert.deepEqual(transport.pushCalls.at(-1), ['DELETE', { provider: 'pushkit', version }]);
    assert.deepEqual(push.read(), { disabled: false, pendingPut: false });
  } finally {
    Date.now = wallClock;
    dropReply();
    registrationState.close();
  }
}

async function main() {
  for (const [input, output] of [[source, runtime], [
    path.join(path.dirname(source), 'PushRegistration.ets'), path.join(store, 'PushRegistration.js'),
  ]]) {
    fs.writeFileSync(output, transpile(input));
  }
  await checkPushKitSubscriptionRecovery();
  checkReferencePush();
  checkReferenceAbilityPermissionRecovery();
  await checkSettingsTransport();
  await checkNetworkRegistrationRecovery();
  const { NewIMSession } = require(runtime);
  await checkOrderedFriendEvents(NewIMSession);
  const { PushRegistration } = require(path.join(store, 'PushRegistration.js'));
  const server = spawn(fixture, [], { stdio: ['pipe', 'pipe', 'inherit'] });
  const exited = once(server, 'exit');
  const lines = readline.createInterface({ input: server.stdout });
  const startup = setTimeout(() => server.kill(), 6000);
  try {
    const line = await Promise.race([
      once(lines, 'line').then(([value]) => value),
      exited.then(() => { throw new Error('TLS fixture exited before startup'); }),
    ]);
    const settings = JSON.parse(line);
    clearTimeout(startup);
    await exercise(NewIMSession, settings);
    await checkPushRetryAfterRotation(PushRegistration, settings);
    console.log('ArkTS session host check passed HTTPS, native WSS, persistent snapshots and canceled callbacks');
    console.log('ArkTS Push Kit host check passed registration, system permission, account opt-out, local write recovery and click sync');
  } finally {
    clearTimeout(startup);
    lines.close();
    server.stdin.end();
    const stop = setTimeout(() => server.kill(), 5000);
    await exited;
    clearTimeout(stop);
  }
  await checkReferenceGateway(NewIMSession);
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
}).finally(() => fs.rmSync(store, { recursive: true, force: true }));

const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: pause } = require('node:timers/promises');

const bridge = require(path.resolve(process.argv[2]));
const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'newim-napi-'));
const account = 'harmony_smoke';
const online = JSON.stringify({ nowMs: 10, random: 1, event: { type: 'network_available' } });

function checkCore() {
  assert.equal(bridge.abiVersion(), 1);
  assert.throws(() => bridge.open(42, account), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  const client = bridge.open(root, account);
  assert.throws(() => bridge.open(root, account), { code: 'NEWIM_NATIVE_BUSY' });
  assert.throws(() => bridge.next({}), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  assert.throws(() => bridge.wssNext(client), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  const oversized = '的'.repeat(Math.floor(1024 * 1024 / 3) + 1);
  assert.throws(() => bridge.submit(client, oversized), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  assert.equal(bridge.next(client), undefined);

  bridge.submit(client, online);
  assert.throws(() => bridge.submit(client, online), { code: 'NEWIM_NATIVE_BUSY' });
  const request = JSON.parse(bridge.next(client));
  assert.equal(request.type, 'credentials_required');
  assert.equal(request.cause, 'missing');
  assert.match(request.operation, /^[1-9][0-9]*$/);
  assert.equal(bridge.next(client), undefined);

  bridge.close(client);
  bridge.close(client);
  assert.throws(() => bridge.submit(client, online), { code: 'NEWIM_NATIVE_CLOSED' });
  assert.throws(() => bridge.open(root, 'other-account'), { code: 'NEWIM_NATIVE_STORE_UNAVAILABLE' });
  const reopened = bridge.open(root, account);
  assert.equal(bridge.next(reopened), undefined);
  bridge.close(reopened);
  console.log('Harmony N-API and pinned SQLite host check passed');
}

async function checkTransport() {
  const certDir = path.join(root, 'ca');
  fs.mkdirSync(certDir, { mode: 0o700 });
  execFileSync('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
    '-nodes', '-subj', '/CN=NewIM test CA', '-days', '1',
    '-addext', 'basicConstraints=critical,CA:TRUE', '-out', 'ca.pem', '-keyout', 'key.pem'],
  { cwd: certDir, stdio: 'ignore' });
  const pem = fs.readFileSync(path.join(certDir, 'ca.pem'), 'utf8');
  const token = 'synthetic-napi-wss';
  assert.throws(() => bridge.wssOpen('http://localhost', token, pem), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  assert.throws(() => bridge.wssOpen('https://localhost', token, 'bad PEM'), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
  const endpoint = net.createServer(socket => socket.destroy());
  await new Promise((resolve, reject) => {
    endpoint.once('error', reject);
    endpoint.listen(0, '127.0.0.1', resolve);
  });
  let socket;
  try {
    socket = bridge.wssOpen(`https://127.0.0.1:${endpoint.address().port}`, token, pem);
    assert.throws(() => bridge.next(socket), { code: 'NEWIM_NATIVE_INVALID_INPUT' });
    const deadline = Date.now() + 4000;
    let event;
    while (!event && Date.now() < deadline) {
      event = bridge.wssNext(socket);
      if (!event) await pause(10);
    }
    assert.deepEqual(event, { kind: 5, detail: 1, body: '' });
    bridge.wssClose(socket);
    assert.throws(() => bridge.wssNext(socket), { code: 'NEWIM_NATIVE_CLOSED' });
    console.log('Harmony N-API delivers typed WSS events and rejects closed handles');
  } finally {
    if (socket) bridge.wssClose(socket);
    endpoint.close();
  }
}

async function main() {
  try {
    checkCore();
    await checkTransport();
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});

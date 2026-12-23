// Room logic of multiplayer/worker.js against an in-memory stand-in for the
// Durable Object. Nothing is deployed and nothing leaves the machine.
//   node tools/worker_test.mjs
import assert from 'node:assert/strict';

const OPEN = 1, CLOSING = 2;
class Socket {
  readyState = OPEN;
  sent = [];
  closed = null;
  send(text) {
    if (this.readyState !== OPEN) throw new Error('socket is closed');
    this.sent.push(JSON.parse(text));
  }
  close(code) {
    if (this.closed === null) this.closed = code;
    this.readyState = CLOSING;
  }
  types() { return this.sent.map(m => m.type); }
  last(type) { return this.sent.filter(m => m.type === type).at(-1); }
}

// what the Workers runtime provides and Node does not
globalThis.WebSocketPair = class { constructor() { this[0] = new Socket(); this[1] = new Socket(); } };
globalThis.Response = class { constructor(body, init = {}) { this.status = init.status; this.webSocket = init.webSocket; } };

const { Room } = await import(new URL('../multiplayer/worker.js', import.meta.url));

function newRoom() {
  const tags = new Map();   // like the runtime: a socket stays listed until its close finishes
  const state = {
    acceptWebSocket: (ws, t) => tags.set(ws, t),
    getWebSockets: () => [...tags.keys()],
    getTags: ws => tags.get(ws),
  };
  const room = new Room(state, {});
  const request = { headers: { get: () => 'websocket' } };
  return {
    room,
    // the server-side socket of a new arrival
    async connect() {
      const before = new Set(tags.keys());
      await room.fetch(request);
      return [...tags.keys()].find(ws => !before.has(ws));
    },
    // the client hung up and the close finished
    async hangUp(ws) {
      ws.readyState = CLOSING;
      await room.webSocketClose(ws);
      tags.delete(ws);
    },
  };
}

const tests = {
  async 'first in hosts, second joins, third is turned away'() {
    const r = newRoom();
    const host = await r.connect();
    const guest = await r.connect();
    const third = await r.connect();
    assert.equal(host.last('welcome').host, true);
    assert.equal(guest.last('welcome').host, false);
    assert.deepEqual(third.types(), ['full']);
    assert.equal(third.closed, 4001);
  },

  async 'a guest left behind does not leave the next arrival without a host'() {
    const r = newRoom();
    const host = await r.connect();
    const lingering = await r.connect();
    await r.hangUp(host);
    assert.ok(lingering.types().includes('host_left'));
    const next = await r.connect();
    assert.equal(next.last('welcome').host, true, 'the newcomer must host');
    assert.deepEqual(next.last('welcome').roster, []);
    assert.equal(lingering.closed, 4002, 'the stale guest is sent home');
    const after = await r.connect();
    assert.equal(after.last('welcome').host, false, 'and the seat it held is free');
    assert.ok(next.types().includes('join'));
  },

  async 'the stale guest hanging up later does not end the new session'() {
    const r = newRoom();
    const host = await r.connect();
    const lingering = await r.connect();
    await r.hangUp(host);
    const next = await r.connect();
    await r.hangUp(lingering);
    assert.ok(!next.types().includes('host_left'));
  },

  async 'a host socket that is still closing does not count'() {
    const r = newRoom();
    const host = await r.connect();
    host.readyState = CLOSING;
    const next = await r.connect();
    assert.equal(next.last('welcome').host, true);
  },

  async 'a turned-away socket is neither a member nor a seat'() {
    const r = newRoom();
    await r.connect();
    const guest = await r.connect();
    await r.connect();          // rejected, and its close has not finished
    await r.hangUp(guest);
    const again = await r.connect();
    assert.equal(again.last('welcome').host, false);
    assert.deepEqual(again.last('welcome').roster.map(m => m.id === 'reject'), [false]);
  },

  async 'closing handshake is completed'() {
    const r = newRoom();
    const host = await r.connect();
    await r.hangUp(host);
    assert.notEqual(host.closed, null);
  },
};

let failed = 0;
for (const [name, fn] of Object.entries(tests)) {
  try {
    await fn();
    console.log('PASS  ' + name);
  } catch (e) {
    failed++;
    console.log('FAIL  ' + name + '\n        ' + e.message.split('\n')[0]);
  }
}
console.log(`\n${Object.keys(tests).length - failed}/${Object.keys(tests).length} worker tests clean`);
process.exit(failed ? 1 : 0);

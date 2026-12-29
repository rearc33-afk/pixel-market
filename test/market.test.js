// Runs supabase/setup.sql in a small Postgres and plays the market through its one public function.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { spot, unitsFor, cashFor } from '../docs/curve.js';

const SQL = readFileSync(new URL('../supabase/setup.sql', import.meta.url), 'utf8');
const HOUR = 3600e3;
const START = 100000;

async function setup(players = 2, { fastPasswords = true } = {}) {
  const db = new PGlite({ extensions: { pgcrypto } });
  await db.exec('create role anon; create role authenticated;');
  const code = (await db.exec(SQL)).at(-1).rows[0].owner_code;
  // A clock the test can move.
  await db.exec(`create table market.clock (t bigint); insert into market.clock values (1000000000000);
    create or replace function market.now_ms() returns bigint language sql volatile as 'select t from market.clock'`);
  if (fastPasswords) await db.exec(`create or replace function market.hash_password(password text) returns text language sql as 'select ''x''::text'`);
  const raw = async (action, body = {}, token = null) =>
    (await db.query('select public.pixel_market($1, $2, $3) as r', [action, body, token])).rows[0].r;
  const call = async (...a) => {
    const r = await raw(...a);
    if (r.error) throw Object.assign(new Error(r.error), { status: r.status });
    return r;
  };
  const join = async (name, extra) => (await call('signup', { email: `${name}@x.co`, username: name, password: 'password1', ...extra })).token;
  const owner = await join('boss', { code });
  const p = [];
  for (let i = 0; i < players; i++) p.push(await join(`p${i}0`));
  const state = (t) => call('state', {}, t);
  return {
    db, code, raw, call, join, owner, p, state,
    add: async (kind, ticker = 'ABC', startPrice = 1000) => (await call('admin/add', { name: 'Test Co', kind, ticker, startPrice }, owner)).id,
    cash: async (i) => (await state(p[i])).me.cash,
    units: async (i) => (await state(p[i])).holdings[0].units,
    wait: (ms) => db.query('update market.clock set t = t + $1', [ms]),
    audit: async () => (await db.query('select market.audit() a')).rows[0].a,
    firstTransfer: async () => (await state(owner)).admin.transfers[0]?.id,
  };
}

test('starts empty, and joining gives $1,000', async () => {
  const m = await setup(1);
  assert.deepEqual((await m.state(m.p[0])).companies, []);
  assert.equal(await m.cash(0), START);
});

test('accounts: passwords, codes and the owner', async () => {
  const m = await setup(0, { fastPasswords: false });
  const ann = await m.join('ann');
  await assert.rejects(m.join('ann'), /already has an account/);
  await assert.rejects(m.join('cat', { password: 'short' }), /8 characters/);
  await assert.rejects(m.join('cat', { username: 'ANN' }), /taken/);
  await assert.rejects(m.join('cat', { email: 'nope' }), /look right/);
  await assert.rejects(m.join('cat', { code: 'ADMIN_CODE' }), /code isn't right/);
  await assert.rejects(m.join('cat', { code: m.code }), /different email/);
  await assert.rejects(m.call('login', { email: 'ann@x.co', password: 'wrong' }), /Wrong/);
  assert.ok((await m.call('login', { email: ' ANN@x.co ', password: 'password1' })).token);

  await m.call('admin/joincode', { code: 'sesame' }, m.owner);
  await assert.rejects(m.join('cat'), /join code/);
  const cat = await m.join('cat', { code: 'sesame' });

  const { id } = (await m.state(m.owner)).admin.users.find((u) => u.username === 'ann');
  const { password } = await m.call('admin/reset', { user: id }, m.owner);
  await assert.rejects(m.state(ann), /log in/);
  const ann2 = (await m.call('login', { email: 'ann@x.co', password })).token;
  await assert.rejects(m.call('password', { current: 'bad', password: 'newpassword' }, ann2), /wrong/);
  await m.call('password', { current: password, password: 'newpassword' }, ann2);
  assert.ok((await m.call('login', { email: 'ann@x.co', password: 'newpassword' })).token);

  await m.call('admin/freeze', { user: id, frozen: true }, m.owner);
  await assert.rejects(m.call('login', { email: 'ann@x.co', password: 'newpassword' }), /frozen/);

  // The owner code gets a locked-out owner back in, without new money.
  const again = await m.join('boss', { password: 'brandnew99', code: m.code });
  await assert.rejects(m.state(m.owner), /log in/);
  assert.equal((await m.state(again)).me.cash, START);
  await m.call('logout', {}, cat);
  await assert.rejects(m.state(cat), /log in/);
  assert.ok((await m.audit()).ok);
});

test('guessing passwords gets locked out', async () => {
  const m = await setup(1, { fastPasswords: false });
  await assert.rejects(m.call('login', { email: 'nobody@x.co', password: 'nope' }), /Wrong/);
  for (let i = 0; i < 10; i++) await assert.rejects(m.call('login', { email: 'p00@x.co', password: 'nope' }), /Wrong/);
  await assert.rejects(m.call('login', { email: 'p00@x.co', password: 'nope' }), { status: 429 });
});

test('only the owner can run the market, and players never see emails', async () => {
  const m = await setup(2);
  for (const a of ['add', 'edit', 'close', 'decide', 'freeze', 'joincode', 'thread', 'reply', 'reset']) {
    await assert.rejects(m.call(`admin/${a}`, {}, m.p[0]), { status: 403 }, a);
    await assert.rejects(m.call(`admin/${a}`, {}), { status: 401 }, a);
  }
  const seen = JSON.stringify(await m.state(m.p[0]));
  assert.ok(!seen.includes('boss@') && !seen.includes('p10@') && !seen.includes(m.code) && !seen.includes('admin"'));
});

test('the internet can reach nothing but the one function', async () => {
  const m = await setup(1);
  await m.db.exec('set role anon');
  for (const sql of ['select * from market.users', 'select * from market.settings', 'update market.users set cash = 1', "select market.move(1, 5, 'x')", 'select market.audit()']) {
    await assert.rejects(m.db.query(sql), /permission denied/, sql);
  }
  assert.equal((await m.raw('state')).status, 401);
});

test('running the script again keeps everything', async () => {
  const m = await setup(1);
  const c = await m.add('index');
  await m.call('buy', { company: c, amount: 5000 }, m.p[0]);
  const code = (await m.db.exec(SQL)).at(-1).rows[0].owner_code;
  assert.equal(code, m.code);
  assert.equal((await m.db.query('select cash from market.users where id = 2')).rows[0].cash, START - 5000);
});

test('buying then selling right away never makes money', async () => {
  const m = await setup(2);
  const c = await m.add('stock');
  await m.call('buy', { company: c, amount: 33333 }, m.p[1]);
  for (const amount of [100, 101, 777, 50000]) {
    const before = await m.cash(0);
    await m.call('buy', { company: c, amount }, m.p[0]);
    await m.call('sell', { company: c, units: await m.units(0) }, m.p[0]);
    const lost = before - (await m.cash(0));
    assert.ok(lost >= 0 && lost <= 2, `lost ${lost}`);
  }
});

test('bonds pay 5% every 3 hours, stocks every 4, index funds never', async () => {
  const m = await setup(3);
  for (const [i, [kind, hours]] of [['bond', 3], ['stock', 4], ['index', null]].entries()) {
    await m.call('buy', { company: await m.add(kind, 'ABC'[i]), amount: 10000 }, m.p[i]);
    await m.wait((hours ?? 100) * HOUR - 1);
    assert.equal(await m.cash(i), START - 10000, kind);
    await m.wait(1);
    assert.equal(await m.cash(i), START - 10000 + (hours ? 500 : 0), kind);
  }
});

test('buying just before a payout does not earn it', async () => {
  const m = await setup(2);
  const c = await m.add('bond');
  await m.call('buy', { company: c, amount: 10000 }, m.p[0]);
  await m.wait(3 * HOUR - 1000);
  await m.call('buy', { company: c, amount: 10000 }, m.p[1]);
  await m.wait(1000);
  assert.equal(await m.cash(1), START - 10000);
  await m.wait(3 * HOUR);
  assert.equal(await m.cash(1), START - 9500);
});

test('missed payouts are caught up, and a drained company goes broke', async () => {
  const m = await setup(1);
  const c = await m.add('bond');
  await m.call('buy', { company: c, amount: 10000 }, m.p[0]);
  await m.wait(500 * HOUR);
  const s = await m.state(m.p[0]);
  assert.equal(s.me.cash, START);
  assert.equal(s.companies[0].status, 'broke');
  await assert.rejects(m.call('buy', { company: c, amount: 1000 }, m.p[0]), /broke/);
  await assert.rejects(m.call('sell', { company: c, units: 100 }, m.p[0]), /broke/);
  await m.call('admin/close', { id: c }, m.owner);
  assert.ok((await m.audit()).ok);
});

test('sent money arrives at once and comes back if disapproved, even if spent', async () => {
  const m = await setup(2);
  const c = await m.add('index');
  await m.call('send', { to: 'P10', amount: 50000, reason: 'a gift' }, m.p[0]);
  assert.equal(await m.cash(1), START + 50000);
  await m.call('buy', { company: c, amount: 140000 }, m.p[1]);
  const id = await m.firstTransfer();
  assert.deepEqual(await m.call('admin/decide', { id, approve: false }, m.owner), { owed: 40000 });
  assert.equal(await m.cash(1), 0);
  await m.call('sell', { company: c, units: await m.units(1) }, m.p[1]);
  assert.equal(await m.cash(0), START);
  assert.equal(await m.cash(1), START);
  await assert.rejects(m.call('admin/decide', { id, approve: true }, m.owner), /already/);
  await assert.rejects(m.call('send', { to: 'p10', amount: 100, reason: ' ' }, m.p[0]), /reason/);
  await assert.rejects(m.call('send', { to: 'p00', amount: 100, reason: 'to me' }, m.p[0]), /yourself/);
});

test('chat is private between a player and the owner', async () => {
  const m = await setup(2);
  await m.call('chat/send', { text: 'hello <b>' }, m.p[0]);
  const { users } = (await m.state(m.owner)).admin;
  const them = users.find((u) => u.username === 'p00');
  assert.equal(them.unread, 1);
  assert.equal((await m.call('admin/thread', { user: them.id }, m.owner))[0].body, 'hello <b>');
  await m.call('admin/reply', { user: them.id, text: 'hi' }, m.owner);
  assert.equal((await m.state(m.p[0])).unread, 1);
  assert.equal((await m.call('chat', {}, m.p[0])).length, 2);
  assert.equal((await m.state(m.p[0])).unread, 0);
  assert.deepEqual(await m.call('chat', { user: them.id }, m.p[1]), []);
});

test('bad numbers are refused', async () => {
  const m = await setup(2);
  const c = await m.add('stock');
  for (const n of [0, -500, 99, 1.5, 1e30, '500', null, START + 1, {}]) {
    for (const [a, b] of [['buy', { company: c, amount: n }], ['send', { to: 'p10', amount: n, reason: 'because' }]]) {
      await assert.rejects(m.call(a, b, m.p[0]), { status: 400 }, `${a} ${n}`);
    }
  }
  for (const n of [0, -1, 1.5, '1', 5]) await assert.rejects(m.call('sell', { company: c, units: n }, m.p[0]), { status: 400 });
  for (const co of [null, 'x', 999]) await assert.rejects(m.call('buy', { company: co, amount: 500 }, m.p[0]), { status: 404 });
  assert.equal(await m.cash(0), START);
});

test('an unchanged market sends a tiny reply', async () => {
  const m = await setup(1);
  const { version } = await m.state(m.p[0]);
  assert.equal((await m.call('state', { seen: version }, m.p[0])).same, true);
  await m.add('stock');
  assert.equal((await m.call('state', { seen: version }, m.p[0])).companies.length, 1);
});

test('hundreds of random actions never create or destroy a cent, and previews match', async () => {
  let seed = 42;
  const rnd = (n) => { // mulberry32: small, repeatable random numbers
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  const m = await setup(5);
  const kinds = ['stock', 'bond', 'index'];
  const cos = [];
  for (const [i, k] of kinds.entries()) cos.push(await m.add(k, 'ABC'[i], 100 + rnd(9000)));
  const happened = {};
  for (let i = 0; i < 1500; i++) {
    const u = m.p[rnd(5)];
    const c = rnd(3);
    const what = rnd(150) === 0 ? 'close' : ['buy', 'buy', 'sell', 'send', 'decide', 'wait'][rnd(6)];
    try {
      const s = await m.state(u);
      const co = s.companies.find((x) => x.id === cos[c]);
      if (what === 'buy') {
        const amount = 100 + rnd(60000);
        const guess = unitsFor(co, amount);
        assert.ok(Math.abs(spot(co) - co.price) < 1e-6);
        assert.equal((await m.call('buy', { company: co.id, amount }, u)).units, guess);
      }
      if (what === 'sell') {
        const h = s.holdings.find((x) => x.company_id === co.id);
        if (!h) continue;
        const r = await m.call('sell', { company: co.id, units: rnd(2) ? h.units : 1 + rnd(h.units) }, u);
        assert.equal(r.cash, cashFor(co, r.units));
      }
      if (what === 'send') await m.call('send', { to: `p${rnd(5)}0`, amount: 100 + rnd(50000), reason: 'random' }, u);
      if (what === 'decide') await m.call('admin/decide', { id: await m.firstTransfer(), approve: rnd(2) === 0 }, m.owner);
      if (what === 'wait') await m.wait(rnd(3 * HOUR));
      if (what === 'close') {
        await m.call('admin/close', { id: co.id }, m.owner);
        cos[c] = await m.add(kinds[c], 'ABC'[c], 100 + rnd(9000));
      }
      happened[what] = (happened[what] ?? 0) + 1;
    } catch (e) {
      // Being told no is fine; anything else is a bug.
      if (![400, 403, 404].includes(e.status)) throw e;
    }
    const a = await m.audit();
    assert.ok(a.ok, `step ${i} (${what}): ${JSON.stringify(a)}`);
  }
  for (const k of ['buy', 'sell', 'send', 'decide', 'wait', 'close']) assert.ok(happened[k] > 3, `${k} barely ran`);
});

test('every update and delete has a where, because Supabase refuses ones that do not', () => {
  const code = SQL.replace(/--.*$/gm, '').replace(/\/\*[\s\S]*?\*\//g, '').replace(/do update\s+set/g, '');
  const found = code.match(/\b(update\s+market\.|delete\s+from\s+market\.)[^;]*?(;|\$\$)/g);
  assert.ok(found.length > 20);
  assert.deepEqual(found.filter((s) => !/\bwhere\b/.test(s)), []);
});

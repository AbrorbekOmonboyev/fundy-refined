/**
 * Real payments (Payme, Click) — tested without merchant keys.
 *
 * The real Edge Function handlers receive Payme-style JSON-RPC and Click-style form
 * requests, and talk to an in-memory copy of the database (all migrations), so the
 * whole path — signature, protocol, database state — runs as it would on Supabase.
 *
 *   npm run db:test
 */
import assert from 'node:assert/strict';
import { before, beforeEach, describe, test } from 'node:test';
import type { PGlite } from '@electric-sql/pglite';
import { handleClick, clickSign } from '../functions/click/handler.ts';
import { handlePayme, PAYME_TIMEOUT_MS } from '../functions/payme/handler.ts';
import type { Rpc } from '../functions/_shared/payments.ts';
import { as, createTestDb, createUser } from './db.ts';

const PAYME_KEY = 'test-payme-key-not-real';
const CLICK_KEY = 'test-click-secret-not-real';
const CLICK_SERVICE = '12345';

let db: PGlite;
let founder: string;
let bob: string;
let carol: string;
let admin: string;
let projectId: string;

const anon = { role: 'anon' } as const;
const user = (userId: string) => ({ role: 'authenticated', userId }) as const;

/** The database as the Edge Functions see it: service_role calling payment_* functions. */
const rpc: Rpc = (fn, args) =>
  db.transaction(async tx => {
    // Like a Supabase API request made with the service key: role claim, no user.
    await tx.query(`select set_config('request.jwt.claims', '{"role":"service_role"}', true)`);
    await tx.exec('set local role service_role');
    const names = Object.keys(args);
    const values = Object.values(args).map(v => (v !== null && typeof v === 'object' ? JSON.stringify(v) : v));
    const sql = `select public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(', ')}) as r`;
    const res = await tx.query<{ r: unknown }>(sql, values);
    return res.rows[0].r;
  });

async function setRealPayments(on: boolean) {
  await db.query(`update private.settings set value = $1 where key = 'real_payments'`, [String(on)]);
}

async function projectTotals() {
  const { rows } = await db.query<{ raised: number; backers: number }>(
    `select raised_amount::int as raised, backer_count as backers from public.projects where id = $1`,
    [projectId],
  );
  return rows[0];
}

async function contributionStatus(id: string) {
  const { rows } = await db.query<{ status: string }>(`select status::text from public.contributions where id = $1`, [
    id,
  ]);
  return rows[0]?.status;
}

/** A backer starts a donation; returns its id and the total in tiyin. */
async function startPayment(provider: 'payme' | 'click', amount = 50_000, tip = 5_000, backer?: string) {
  // A new backer each time by default (one account may hold only 10 unpaid orders an hour).
  backer ??= await createUser(db, 'Some Backer');
  const [row] = await as<{ r: { contribution_id: string; amount_tiyin: number } }>(
    db,
    user(backer),
    `select public.start_payment($1, $2, $3, false, $4) as r`,
    [projectId, amount, provider, tip],
  );
  return { order: row.r.contribution_id, tiyin: row.r.amount_tiyin };
}

// ---------------------------------------------------------------------------
// Payme helpers
// ---------------------------------------------------------------------------
/** A Payme JSON-RPC reply. `result` differs per method; tests check its fields one by one. */
type PaymeReply = {
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  result?: any;
  error?: { code: number; message: Record<string, string>; data?: unknown };
};

let rpcId = 1;
const paymeAuth = (key = PAYME_KEY, login = 'Paycom') => 'Basic ' + btoa(`${login}:${key}`);

async function payme(method: string, params: Record<string, unknown>, auth = paymeAuth()) {
  const res = await handlePayme(
    new Request('http://localhost/functions/v1/payme', {
      method: 'POST',
      headers: { Authorization: auth, 'Content-Type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', id: rpcId++, method, params }),
    }),
    { key: PAYME_KEY, rpc },
  );
  assert.equal(res.status, 200, 'Payme always gets HTTP 200');
  return (await res.json()) as PaymeReply;
}

let paymeTx = 0;
const newPaymeId = () =>
  (Date.now().toString(16) + (paymeTx++).toString(16).padStart(4, '0')).padEnd(24, '0').slice(0, 24);

// ---------------------------------------------------------------------------
// Click helpers
// ---------------------------------------------------------------------------
let clickTx = 1_000_000;

type ClickReply = {
  error: number;
  error_note: string;
  click_trans_id?: number;
  merchant_trans_id?: string;
  merchant_prepare_id?: number;
  merchant_confirm_id?: number;
};

async function click(fields: Record<string, string>, opts: { sign?: string; secret?: string } = {}) {
  const p: Record<string, string> = {
    service_id: CLICK_SERVICE,
    click_paydoc_id: String(clickTx + 500),
    error: '0',
    error_note: 'Success',
    sign_time: '2026-12-21 12:00:00',
    ...fields,
  };
  p.sign_string = opts.sign ?? clickSign(p, opts.secret ?? CLICK_KEY);
  const res = await handleClick(
    new Request('http://localhost/functions/v1/click', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams(p).toString(),
    }),
    { secretKey: CLICK_KEY, serviceId: CLICK_SERVICE, rpc },
  );
  assert.equal(res.status, 200);
  return (await res.json()) as ClickReply;
}

const soum = (tiyin: number) => (tiyin / 100).toFixed(2);

const prepare = (order: string, tiyin: number, id = String(clickTx++)): Promise<ClickReply & { id: string }> =>
  click({ click_trans_id: id, merchant_trans_id: order, amount: soum(tiyin), action: '0' }).then(r => ({ ...r, id }));

const complete = (order: string, tiyin: number, id: string, prepareId: number | string | undefined, error = '0') =>
  click({
    click_trans_id: id,
    merchant_trans_id: order,
    merchant_prepare_id: String(prepareId),
    amount: soum(tiyin),
    action: '1',
    error,
  });

// ---------------------------------------------------------------------------
before(async () => {
  db = await createTestDb();
  founder = await createUser(db, 'Farida Founder');
  bob = await createUser(db, 'Bob Backer');
  carol = await createUser(db, 'Carol Other');
  admin = await createUser(db, 'Ada Admin', { admin: true });
  const { rows } = await db.query<{ id: string }>(
    `insert into public.projects
       (owner_id, slug, model, organizer_type, category_id, target_amount, min_contribution, status, starts_at, ends_at)
     values ($1, 'water-for-school', 'donation', 'individual', 'technology', 10000000, 10000, 'active',
             now(), now() + interval '30 days')
     returning id`,
    [founder],
  );
  projectId = rows[0].id;
});

beforeEach(() => setRealPayments(true));

// ---------------------------------------------------------------------------
describe('setting: simulated payments stay the default', () => {
  test('with real payments off, contribute() works exactly as before and start_payment refuses', async () => {
    await setRealPayments(false);
    const before = await projectTotals();
    const [{ id }] = await as<{ id: string }>(db, user(carol), `select public.contribute($1, 20000, 'click') as id`, [
      projectId,
    ]);
    assert.equal(await contributionStatus(id), 'confirmed');
    const after = await projectTotals();
    assert.equal(after.raised, before.raised + 20_000);

    await assert.rejects(startPayment('payme'), /real_payments_off/);
  });

  test('the setting is off in a fresh database', async () => {
    const fresh = await createTestDb();
    const { rows } = await fresh.query<{ value: string }>(
      `select value from private.settings where key = 'real_payments'`,
    );
    assert.equal(rows[0].value, 'false');
  });

  test('with real payments on, simulated donations are refused', async () => {
    await assert.rejects(
      as(db, user(carol), `select public.contribute($1, 20000, 'click')`, [projectId]),
      /simulated_payments_off/,
    );
  });

  test('start_payment checks the donation like contribute() does', async () => {
    await assert.rejects(
      as(db, anon, `select public.start_payment($1, 50000, 'payme')`, [projectId]),
      /permission denied/,
    );
    await assert.rejects(startPayment('payme', 500), /amount_below_minimum/);
    await assert.rejects(startPayment('payme', 50_000, 0, founder), /cannot_back_own_project/);
    await assert.rejects(
      as(db, user(bob), `select public.start_payment($1, 50000, 'uzcard')`, [projectId]),
      /provider_not_supported/,
    );
  });
});

// ---------------------------------------------------------------------------
describe('security', () => {
  test('anonymous and signed-in users cannot read or write payments', async () => {
    const { order, tiyin } = await startPayment('payme');
    await payme('CreateTransaction', {
      id: newPaymeId(),
      time: Date.now(),
      amount: tiyin,
      account: { order_id: order },
    });

    for (const who of [anon, user(bob), user(founder), user(admin)]) {
      await assert.rejects(as(db, who, `select * from public.payments`), /permission denied/);
      await assert.rejects(as(db, who, `update public.payments set state = 2`), /permission denied/);
    }
  });

  test('only the payment server can call the payment functions', async () => {
    const { order, tiyin } = await startPayment('payme');
    for (const who of [anon, user(bob), user(admin)]) {
      await assert.rejects(
        as(db, who, `select public.payment_create('payme', 'x1', $1, $2, 0)`, [order, tiyin]),
        /permission denied/,
      );
      await assert.rejects(as(db, who, `select public.payment_perform('payme', 'x1')`), /permission denied/);
      await assert.rejects(
        as(db, who, `select public.payment_cancel('payme', 'x1', 5::smallint)`),
        /permission denied/,
      );
    }
  });

  test('a waiting donation is visible only to its backer', async () => {
    const { order } = await startPayment('payme', 50_000, 0, bob);
    const seen = async (who: string) =>
      (await as(db, user(who), `select id from public.contributions where id = $1`, [order])).length;
    assert.equal(await seen(bob), 1, 'backer');
    assert.equal(await seen(founder), 0, 'project owner');
    assert.equal(await seen(carol), 0, 'someone else');
    assert.equal(await seen(admin), 0, 'admin');
    await assert.rejects(
      as(db, anon, `select id from public.contributions where id = $1`, [order]),
      /permission denied/,
    );
  });

  test('nothing but the payment confirmation can mark a waiting donation confirmed', async () => {
    const { order } = await startPayment('payme');
    // Even the database owner and service_role are stopped.
    await assert.rejects(
      db.query(`update public.contributions set status = 'confirmed' where id = $1`, [order]),
      /only_payment_confirms/,
    );
    await assert.rejects(
      db.transaction(async tx => {
        await tx.exec('set local role service_role');
        await tx.query(`update public.contributions set status = 'confirmed' where id = $1`, [order]);
      }),
      /only_payment_confirms|permission denied/,
    );
    await assert.rejects(
      as(db, user(bob), `update public.contributions set status = 'confirmed' where id = $1`, [order]),
      /permission denied/,
    );
    // A real payment can't be inserted already confirmed either.
    await assert.rejects(
      db.query(
        `insert into public.contributions (project_id, backer_id, amount, payment_method, status, is_simulated)
         values ($1, $2, 50000, 'payme', 'confirmed', false)`,
        [projectId, bob],
      ),
      /real_payment_must_start_waiting/,
    );
    assert.equal(await contributionStatus(order), 'awaiting_payment');
  });
});

// ---------------------------------------------------------------------------
describe('Payme Merchant API', () => {
  test('wrong or missing password: -32504, and nothing is revealed', async () => {
    const { order, tiyin } = await startPayment('payme');
    const params = { amount: tiyin, account: { order_id: order } };
    for (const auth of [paymeAuth('wrong-key'), paymeAuth(PAYME_KEY, 'NotPaycom'), '', 'Bearer x', 'Basic !!!']) {
      const r = await payme('CheckPerformTransaction', params, auth);
      assert.equal(r.error?.code, -32504, `auth "${auth}"`);
      assert.ok(r.error?.message.ru && r.error.message.uz && r.error.message.en, 'localized message');
    }
  });

  test('no key configured: every request is refused', async () => {
    const res = await handlePayme(
      new Request('http://x', {
        method: 'POST',
        headers: { Authorization: 'Basic ' + btoa('Paycom:') },
        body: JSON.stringify({ id: 1, method: 'CheckPerformTransaction', params: {} }),
      }),
      { key: '', rpc },
    );
    assert.equal(((await res.json()) as PaymeReply).error?.code, -32504);
  });

  test('protocol errors: not POST, bad JSON, unknown method', async () => {
    const get = await handlePayme(new Request('http://x', { method: 'GET' }), { key: PAYME_KEY, rpc });
    assert.equal(((await get.json()) as PaymeReply).error?.code, -32300);

    const bad = await handlePayme(
      new Request('http://x', { method: 'POST', headers: { Authorization: paymeAuth() }, body: '{oops' }),
      { key: PAYME_KEY, rpc },
    );
    assert.equal(((await bad.json()) as PaymeReply).error?.code, -32700);

    const r = await payme('ChangePassword', { password: 'x' });
    assert.equal(r.error?.code, -32601);
  });

  test('CheckPerformTransaction: wrong amount -31001, unknown order -31050', async () => {
    const { order, tiyin } = await startPayment('payme');
    assert.deepEqual((await payme('CheckPerformTransaction', { amount: tiyin, account: { order_id: order } })).result, {
      allow: true,
    });
    assert.equal(
      (await payme('CheckPerformTransaction', { amount: tiyin + 100, account: { order_id: order } })).error?.code,
      -31001,
    );
    assert.equal(
      (await payme('CheckPerformTransaction', { amount: tiyin / 100, account: { order_id: order } })).error?.code,
      -31001,
    );

    const missing = await payme('CheckPerformTransaction', {
      amount: tiyin,
      account: { order_id: crypto.randomUUID() },
    });
    assert.equal(missing.error?.code, -31050);
    assert.equal(missing.error?.data, 'order_id');
    assert.equal(
      (await payme('CheckPerformTransaction', { amount: tiyin, account: { order_id: 'abc' } })).error?.code,
      -31050,
    );

    // A Click order can't be paid through Payme.
    const c = await startPayment('click');
    assert.equal(
      (await payme('CheckPerformTransaction', { amount: c.tiyin, account: { order_id: c.order } })).error?.code,
      -31050,
    );
  });

  test('happy path: create → repeat → perform → repeat; money counts only after perform', async () => {
    const { order, tiyin } = await startPayment('payme', 60_000, 6_000);
    assert.equal(tiyin, 6_600_000);
    const start = await projectTotals();
    const id = newPaymeId();
    const time = Date.now();

    const created = await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });
    assert.equal(created.result.state, 1);
    assert.equal(typeof created.result.transaction, 'string');
    assert.ok(Number.isInteger(created.result.create_time));

    // Pending money never counts.
    assert.deepEqual(await projectTotals(), start);
    assert.equal(await contributionStatus(order), 'awaiting_payment');

    const again = await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });
    assert.deepEqual(again.result, created.result, 'repeat returns the same answer');

    // A second transaction for the same order while the first one waits: -31008.
    const other = await payme('CreateTransaction', {
      id: newPaymeId(),
      time,
      amount: tiyin,
      account: { order_id: order },
    });
    assert.equal(other.error?.code, -31008);

    const check1 = await payme('CheckTransaction', { id });
    assert.deepEqual(check1.result, {
      create_time: created.result.create_time,
      perform_time: 0,
      cancel_time: 0,
      transaction: created.result.transaction,
      state: 1,
      reason: null,
    });

    const performed = await payme('PerformTransaction', { id });
    assert.equal(performed.result.state, 2);
    assert.equal(performed.result.transaction, created.result.transaction);
    assert.ok(performed.result.perform_time > 0);

    const totals = await projectTotals();
    assert.equal(totals.raised, start.raised + 60_000, 'the donation counts, the tip does not');
    assert.equal(totals.backers, start.backers + 1);
    assert.equal(await contributionStatus(order), 'confirmed');

    const performedAgain = await payme('PerformTransaction', { id });
    assert.deepEqual(performedAgain.result, performed.result, 'repeat returns the same answer');
    assert.deepEqual(await projectTotals(), totals, 'a repeat never counts twice');

    // The founder and backer are told, as with simulated donations.
    const { rows } = await db.query<{ type: string }>(
      `select type::text from public.notifications where data->>'contribution_id' = $1 order by type`,
      [order],
    );
    assert.deepEqual(
      rows.map(r => r.type),
      ['contribution_confirmed', 'new_contribution'],
    );

    // Paid order can't be paid again.
    const paidAgain = await payme('CheckPerformTransaction', { amount: tiyin, account: { order_id: order } });
    assert.equal(paidAgain.error?.code, -31051);
  });

  test('cancel before perform: -1, order cancelled, nothing counted; repeat is identical', async () => {
    const { order, tiyin } = await startPayment('payme');
    const start = await projectTotals();
    const id = newPaymeId();
    await payme('CreateTransaction', { id, time: Date.now(), amount: tiyin, account: { order_id: order } });

    const cancelled = await payme('CancelTransaction', { id, reason: 3 });
    assert.equal(cancelled.result.state, -1);
    assert.ok(cancelled.result.cancel_time > 0);
    assert.deepEqual((await payme('CancelTransaction', { id, reason: 3 })).result, cancelled.result);

    const check = await payme('CheckTransaction', { id });
    assert.equal(check.result.state, -1);
    assert.equal(check.result.reason, 3);
    assert.equal(check.result.perform_time, 0);

    assert.equal((await payme('PerformTransaction', { id })).error?.code, -31008);
    assert.equal(await contributionStatus(order), 'cancelled');
    assert.deepEqual(await projectTotals(), start);
  });

  test('cancel after perform (refund): -2, money taken back off the project', async () => {
    const { order, tiyin } = await startPayment('payme', 80_000, 0, carol);
    const start = await projectTotals();
    const id = newPaymeId();
    await payme('CreateTransaction', { id, time: Date.now(), amount: tiyin, account: { order_id: order } });
    await payme('PerformTransaction', { id });
    assert.equal((await projectTotals()).raised, start.raised + 80_000);

    const refunded = await payme('CancelTransaction', { id, reason: 5 });
    assert.equal(refunded.result.state, -2);
    assert.deepEqual((await payme('CancelTransaction', { id, reason: 5 })).result, refunded.result);

    assert.deepEqual(await projectTotals(), start);
    assert.equal(await contributionStatus(order), 'refunded');
    assert.equal((await payme('CheckTransaction', { id })).result.reason, 5);
    assert.equal((await payme('PerformTransaction', { id })).error?.code, -31008);
  });

  test('12-hour timeout: perform is refused, the transaction is cancelled with reason 4', async () => {
    const { order, tiyin } = await startPayment('payme');
    const start = await projectTotals();
    const id = newPaymeId();
    const time = Date.now() - PAYME_TIMEOUT_MS - 60_000; // Payme created it 12 h 1 min ago
    const created = await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });
    assert.equal(created.result.state, 1);

    const perform = await payme('PerformTransaction', { id });
    assert.equal(perform.error?.code, -31008);
    const check = await payme('CheckTransaction', { id });
    assert.equal(check.result.state, -1);
    assert.equal(check.result.reason, 4);
    assert.equal(await contributionStatus(order), 'cancelled');
    assert.deepEqual(await projectTotals(), start);

    // A repeated CreateTransaction after the timeout is refused too.
    assert.equal(
      (await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } })).error?.code,
      -31008,
    );
  });

  test('timeout is noticed on a repeated CreateTransaction as well', async () => {
    const { order, tiyin } = await startPayment('payme');
    const id = newPaymeId();
    const time = Date.now() - PAYME_TIMEOUT_MS - 1_000;
    await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });
    const again = await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });
    assert.equal(again.error?.code, -31008);
    assert.equal((await payme('CheckTransaction', { id })).result.reason, 4);
  });

  test('unknown transaction: -31003', async () => {
    for (const method of ['PerformTransaction', 'CheckTransaction']) {
      assert.equal((await payme(method, { id: 'ffffffffffffffffffffffff' })).error?.code, -31003);
    }
    assert.equal((await payme('CancelTransaction', { id: 'ffffffffffffffffffffffff', reason: 1 })).error?.code, -31003);
  });

  test('GetStatement lists transactions Payme created in the period', async () => {
    const { order, tiyin } = await startPayment('payme');
    const id = newPaymeId();
    const time = Date.UTC(2030, 0, 1, 10);
    // created in "2030": far from the other tests' transactions
    await payme('CreateTransaction', { id, time, amount: tiyin, account: { order_id: order } });

    const r = await payme('GetStatement', { from: Date.UTC(2030, 0, 1), to: Date.UTC(2030, 0, 2) });
    assert.equal(r.result.transactions.length, 1);
    const t = r.result.transactions[0];
    assert.equal(t.id, id);
    assert.equal(t.time, time);
    assert.equal(t.amount, tiyin);
    assert.deepEqual(t.account, { order_id: order });
    assert.equal(t.state, 1);

    const none = await payme('GetStatement', { from: Date.UTC(2031, 0, 1), to: Date.UTC(2031, 0, 2) });
    assert.deepEqual(none.result, { transactions: [] });
  });

  test('a closed project accepts no new payments', async () => {
    const { rows } = await db.query<{ id: string }>(
      `insert into public.projects
         (owner_id, slug, model, organizer_type, category_id, target_amount, status, starts_at, ends_at)
       values ($1, 'closing-soon', 'donation', 'individual', 'technology', 10000000, 'active', now(), now() + interval '1 day')
       returning id`,
      [founder],
    );
    const [row] = await as<{ r: { contribution_id: string; amount_tiyin: number } }>(
      db,
      user(bob),
      `select public.start_payment($1, 50000, 'payme') as r`,
      [rows[0].id],
    );
    await db.query(`update public.projects set ends_at = now() - interval '1 minute' where id = $1`, [rows[0].id]);
    const r = await payme('CreateTransaction', {
      id: newPaymeId(),
      time: Date.now(),
      amount: row.r.amount_tiyin,
      account: { order_id: row.r.contribution_id },
    });
    assert.equal(r.error?.code, -31051);
  });
});

// ---------------------------------------------------------------------------
describe('Click SHOP API', () => {
  test('wrong signature: -1, and nothing is created', async () => {
    const { order, tiyin } = await startPayment('click');
    const bad = await click(
      { click_trans_id: '999001', merchant_trans_id: order, amount: soum(tiyin), action: '0' },
      { secret: 'not-the-key' },
    );
    assert.equal(bad.error, -1);
    assert.equal(bad.error_note, 'SIGN CHECK FAILED!');
    const tampered = await click(
      { click_trans_id: '999002', merchant_trans_id: order, amount: soum(tiyin), action: '0' },
      { sign: '0'.repeat(32) },
    );
    assert.equal(tampered.error, -1);
    // The order is still free to pay.
    assert.equal((await prepare(order, tiyin)).error, 0);
  });

  test('bad requests: unknown action -3, other service -8, missing fields -8', async () => {
    const { order, tiyin } = await startPayment('click');
    assert.equal(
      (await click({ click_trans_id: '1', merchant_trans_id: order, amount: soum(tiyin), action: '7' })).error,
      -3,
    );
    assert.equal(
      (
        await click({
          click_trans_id: '2',
          merchant_trans_id: order,
          amount: soum(tiyin),
          action: '0',
          service_id: '999',
        })
      ).error,
      -8,
    );
    assert.equal(
      (await click({ click_trans_id: '', merchant_trans_id: order, amount: soum(tiyin), action: '0' })).error,
      -8,
    );
  });

  test('Prepare: wrong amount -2, unknown order -5', async () => {
    const { order, tiyin } = await startPayment('click');
    assert.equal((await prepare(order, tiyin + 100)).error, -2);
    assert.equal((await prepare(crypto.randomUUID(), tiyin)).error, -5);
    assert.equal((await prepare('user23151', tiyin)).error, -5);
  });

  test('happy path: prepare → repeat → complete → repeat (-4); money counts only after complete', async () => {
    const { order, tiyin } = await startPayment('click', 70_000, 7_000);
    const start = await projectTotals();

    const prep = await prepare(order, tiyin);
    assert.equal(prep.error, 0);
    assert.equal(prep.error_note, 'Success');
    assert.equal(prep.merchant_trans_id, order);
    assert.ok(Number.isInteger(prep.merchant_prepare_id));
    assert.deepEqual(await projectTotals(), start, 'pending money never counts');

    const again = await prepare(order, tiyin, prep.id);
    assert.equal(again.merchant_prepare_id, prep.merchant_prepare_id, 'repeat returns the same prepare id');

    // Click sends whole amounts without decimals too.
    const done = await click({
      click_trans_id: prep.id,
      merchant_trans_id: order,
      merchant_prepare_id: String(prep.merchant_prepare_id),
      amount: String(tiyin / 100),
      action: '1',
    });
    assert.equal(done.error, 0);
    assert.equal(done.merchant_confirm_id, prep.merchant_prepare_id);

    const totals = await projectTotals();
    assert.equal(totals.raised, start.raised + 70_000);
    assert.equal(await contributionStatus(order), 'confirmed');

    const repeat = await complete(order, tiyin, prep.id, prep.merchant_prepare_id);
    assert.equal(repeat.error, -4);
    assert.equal(repeat.error_note, 'Already paid');
    assert.deepEqual(await projectTotals(), totals, 'a repeat never counts twice');

    // A new Prepare for a paid order: already paid.
    assert.equal((await prepare(order, tiyin)).error, -4);
  });

  test('Complete: wrong signature -1, wrong prepare id -6, wrong amount -2', async () => {
    const { order, tiyin } = await startPayment('click');
    const prep = await prepare(order, tiyin);
    const start = await projectTotals();

    const unsigned = await click(
      {
        click_trans_id: prep.id,
        merchant_trans_id: order,
        merchant_prepare_id: String(prep.merchant_prepare_id),
        amount: soum(tiyin),
        action: '1',
      },
      { secret: 'not-the-key' },
    );
    assert.equal(unsigned.error, -1);
    assert.equal((await complete(order, tiyin, prep.id, 999_999)).error, -6);
    assert.equal((await complete(order, tiyin, '424242', prep.merchant_prepare_id)).error, -6);
    assert.equal((await complete(order, tiyin + 100, prep.id, prep.merchant_prepare_id)).error, -2);
    assert.deepEqual(await projectTotals(), start);
    assert.equal(await contributionStatus(order), 'awaiting_payment');
  });

  test('payment failed at Click (error < 0): cancelled, -9, never counted; later complete -9', async () => {
    const { order, tiyin } = await startPayment('click');
    const prep = await prepare(order, tiyin);
    const start = await projectTotals();

    const failed = await complete(order, tiyin, prep.id, prep.merchant_prepare_id, '-5017');
    assert.equal(failed.error, -9);
    assert.equal(await contributionStatus(order), 'cancelled');

    const late = await complete(order, tiyin, prep.id, prep.merchant_prepare_id);
    assert.equal(late.error, -9);
    assert.equal(late.error_note, 'Transaction cancelled');
    assert.deepEqual(await projectTotals(), start);
    assert.equal((await prepare(order, tiyin)).error, -9, 'a cancelled order cannot be prepared again');
  });

  test('one open payment per order: a second Prepare with another id is refused', async () => {
    const { order, tiyin } = await startPayment('click');
    assert.equal((await prepare(order, tiyin)).error, 0);
    assert.equal((await prepare(order, tiyin)).error, -7);
  });
});

// ---------------------------------------------------------------------------
describe('waiting payments never count', () => {
  test('raised_amount and backer_count equal the confirmed donations only', async () => {
    // Leave some payments waiting with each provider.
    const p = await startPayment('payme', 30_000, 0, carol);
    await payme('CreateTransaction', {
      id: newPaymeId(),
      time: Date.now(),
      amount: p.tiyin,
      account: { order_id: p.order },
    });
    const c = await startPayment('click', 40_000, 0, carol);
    await prepare(c.order, c.tiyin);
    await startPayment('payme', 90_000);

    const { rows } = await db.query<{ ok: boolean; waiting: number }>(
      `select p.raised_amount = (select coalesce(sum(amount), 0) from public.contributions
                                  where project_id = p.id and status = 'confirmed') as ok,
              (select count(*)::int from public.contributions
                where project_id = p.id and status = 'awaiting_payment') as waiting
       from public.projects p where p.id = $1`,
      [projectId],
    );
    assert.ok(rows[0].waiting >= 3);
    assert.ok(rows[0].ok, 'raised_amount = sum of confirmed donations');

    const { rows: b } = await db.query<{ ok: boolean }>(
      `select backer_count = (select count(distinct backer_id) from public.contributions
                               where project_id = p.id and status = 'confirmed') as ok
       from public.projects p where p.id = $1`,
      [projectId],
    );
    assert.ok(b[0].ok, 'backer_count = distinct backers with confirmed donations');
  });

  test('unpaid waiting donations and stale payments are cancelled after a day', async () => {
    const lone = await startPayment('payme');
    const stale = await startPayment('click');
    await prepare(stale.order, stale.tiyin);
    await db.query(`update public.contributions set created_at = now() - interval '2 days' where id = any($1)`, [
      [lone.order, stale.order],
    ]);
    await db.query(`update public.payments set created_at = now() - interval '2 days' where contribution_id = $1`, [
      stale.order,
    ]);
    const fresh = await startPayment('payme');

    await db.query(`select private.expire_unpaid_contributions()`);
    assert.equal(await contributionStatus(lone.order), 'cancelled');
    assert.equal(await contributionStatus(stale.order), 'cancelled');
    assert.equal(await contributionStatus(fresh.order), 'awaiting_payment');
  });
});

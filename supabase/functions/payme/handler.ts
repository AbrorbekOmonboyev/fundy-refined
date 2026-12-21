/**
 * Payme Merchant API (JSON-RPC 2.0) — the part Payme calls on our server.
 * Docs: https://developer.help.paycom.uz/protokol-merchant-api/ and /metody-merchant-api/
 *
 * Kept free of Deno-only APIs so tests can call handlePayme() directly in Node.
 * Money logic and locking live in the database (payment_* functions,
 * migration 20261221000038_real_payments.sql); this file checks the request and
 * turns database answers into Payme's format and error codes.
 */
import { type DbResult, isError, json, type Payment, type Rpc, safeEqual } from '../_shared/payments.ts';

/** Payme cancels a transaction that isn't performed 12 hours after Payme created it. */
export const PAYME_TIMEOUT_MS = 43_200_000;

/** The account field configured in the Payme checkout: our donation (contribution) id. */
export const ACCOUNT_FIELD = 'order_id';

export type PaymeConfig = {
  /** The checkout key from Payme Business (or TEST_KEY for the sandbox). */
  key: string;
  /** The Basic-auth login. Payme uses "Paycom". */
  login?: string;
  rpc: Rpc;
};

type Msg = { ru: string; uz: string; en: string };

const ERR = {
  notPost: {
    code: -32300,
    message: msg('Метод запроса должен быть POST', "So'rov usuli POST bo'lishi kerak", 'Request method must be POST'),
  },
  parse: { code: -32700, message: msg('Ошибка разбора JSON', 'JSON tahlil xatosi', 'JSON parse error') },
  invalid: { code: -32600, message: msg('Неверный запрос', "Noto'g'ri so'rov", 'Invalid request') },
  method: { code: -32601, message: msg('Метод не найден', 'Usul topilmadi', 'Method not found') },
  auth: { code: -32504, message: msg('Недостаточно привилегий', 'Ruxsat etilmagan', 'Insufficient privileges') },
  system: { code: -32400, message: msg('Системная ошибка', 'Tizim xatosi', 'System error') },
  amount: { code: -31001, message: msg('Неверная сумма', "Noto'g'ri summa", 'Incorrect amount') },
  notFound: { code: -31003, message: msg('Транзакция не найдена', 'Tranzaksiya topilmadi', 'Transaction not found') },
  cannot: {
    code: -31008,
    message: msg('Невозможно выполнить операцию', "Amalni bajarib bo'lmaydi", 'Unable to perform operation'),
  },
  order: { code: -31050, message: msg('Заказ не найден', 'Buyurtma topilmadi', 'Order not found') },
  orderClosed: {
    code: -31051,
    message: msg('Заказ недоступен для оплаты', "Buyurtmani to'lab bo'lmaydi", 'Order is not available for payment'),
  },
} as const;

function msg(ru: string, uz: string, en: string): Msg {
  return { ru, uz, en };
}

type RpcError = { code: number; message: Msg; data?: unknown };

class PaymeError extends Error {
  readonly error: RpcError;
  constructor(error: RpcError) {
    super(error.message.en);
    this.error = error;
  }
}

function fail(e: { code: number; message: Msg }, data?: unknown): never {
  throw new PaymeError(data === undefined ? { ...e } : { ...e, data });
}

/** Maps a database error key to a Payme error. */
function failFromDb(key: string): never {
  switch (key) {
    case 'wrong_amount':
      fail(ERR.amount);
    case 'order_not_found':
      fail(ERR.order, ACCOUNT_FIELD);
    case 'order_paid':
    case 'order_cancelled':
    case 'order_unavailable':
      fail(ERR.orderClosed, ACCOUNT_FIELD);
    case 'order_busy':
    case 'cannot_perform':
      fail(ERR.cannot);
    case 'not_found':
      fail(ERR.notFound);
    default:
      fail(ERR.system);
  }
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);
const isAmount = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v > 0;
const isTime = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
const isId = (v: unknown): v is string => typeof v === 'string' && v.length > 0 && v.length <= 64;

function orderOf(params: Record<string, unknown>): string {
  if (!isObject(params.account)) fail(ERR.invalid);
  const order = params.account[ACCOUNT_FIELD];
  if (typeof order !== 'string' && typeof order !== 'number') fail(ERR.order, ACCOUNT_FIELD);
  return String(order);
}

function checkAuth(header: string | null, cfg: PaymeConfig): boolean {
  if (!cfg.key || !header?.startsWith('Basic ')) return false;
  let decoded: string;
  try {
    decoded = atob(header.slice(6).trim());
  } catch {
    return false;
  }
  const colon = decoded.indexOf(':');
  if (colon < 0) return false;
  const login = decoded.slice(0, colon);
  const password = decoded.slice(colon + 1);
  // Check both, always, so timing doesn't tell which one was wrong.
  const loginOk = safeEqual(login, cfg.login ?? 'Paycom');
  const keyOk = safeEqual(password, cfg.key);
  return loginOk && keyOk;
}

const transactionResult = (p: Payment) => ({
  create_time: p.create_time,
  transaction: p.transaction,
  state: p.state,
});

async function call(cfg: PaymeConfig, method: string, params: Record<string, unknown>) {
  const db = async (fn: string, args: Record<string, unknown>): Promise<DbResult> => {
    try {
      return await cfg.rpc(fn, args);
    } catch {
      fail(ERR.system);
    }
  };

  switch (method) {
    case 'CheckPerformTransaction': {
      if (!isAmount(params.amount)) fail(ERR.amount);
      const order = orderOf(params);
      const r = await db('payment_check', { p_provider: 'payme', p_order: order, p_amount_tiyin: params.amount });
      if (isError(r)) failFromDb(r.error);
      return { allow: true };
    }

    case 'CreateTransaction': {
      if (!isId(params.id) || !isTime(params.time)) fail(ERR.invalid);
      if (!isAmount(params.amount)) fail(ERR.amount);
      const order = orderOf(params);
      const r = await db('payment_create', {
        p_provider: 'payme',
        p_provider_tx_id: params.id,
        p_order: order,
        p_amount_tiyin: params.amount,
        p_provider_time_ms: params.time,
        p_timeout_ms: PAYME_TIMEOUT_MS,
        p_details: {},
      });
      if (isError(r)) failFromDb(r.error);
      return transactionResult(r);
    }

    case 'PerformTransaction': {
      if (!isId(params.id)) fail(ERR.invalid);
      const r = await db('payment_perform', {
        p_provider: 'payme',
        p_provider_tx_id: params.id,
        p_timeout_ms: PAYME_TIMEOUT_MS,
      });
      if (isError(r)) failFromDb(r.error);
      return { transaction: r.transaction, perform_time: r.perform_time, state: r.state };
    }

    case 'CancelTransaction': {
      if (!isId(params.id) || typeof params.reason !== 'number' || !Number.isInteger(params.reason)) fail(ERR.invalid);
      const r = await db('payment_cancel', {
        p_provider: 'payme',
        p_provider_tx_id: params.id,
        p_reason: params.reason,
      });
      if (isError(r)) failFromDb(r.error);
      return { transaction: r.transaction, cancel_time: r.cancel_time, state: r.state };
    }

    case 'CheckTransaction': {
      if (!isId(params.id)) fail(ERR.invalid);
      const r = await db('payment_get', { p_provider: 'payme', p_provider_tx_id: params.id });
      if (isError(r)) failFromDb(r.error);
      return {
        create_time: r.create_time,
        perform_time: r.perform_time,
        cancel_time: r.cancel_time,
        transaction: r.transaction,
        state: r.state,
        reason: r.reason,
      };
    }

    case 'GetStatement': {
      if (!isTime(params.from) || !isTime(params.to)) fail(ERR.invalid);
      let rows: Payment[];
      try {
        rows = await cfg.rpc('payment_statement', { p_provider: 'payme', p_from_ms: params.from, p_to_ms: params.to });
      } catch {
        fail(ERR.system);
      }
      return {
        transactions: rows.map(p => ({
          id: p.provider_transaction_id,
          time: p.provider_time,
          amount: p.amount_tiyin,
          account: { [ACCOUNT_FIELD]: p.contribution_id },
          create_time: p.create_time,
          perform_time: p.perform_time,
          cancel_time: p.cancel_time,
          transaction: p.transaction,
          state: p.state,
          reason: p.reason,
          receivers: null,
        })),
      };
    }

    default:
      fail(ERR.method, method);
  }
}

/** Handles one HTTP request from Payme. Always answers HTTP 200, as Payme requires. */
export async function handlePayme(req: Request, cfg: PaymeConfig): Promise<Response> {
  let id: unknown = null;
  try {
    if (req.method !== 'POST') fail(ERR.notPost);

    let body: unknown;
    try {
      body = JSON.parse(await req.text());
    } catch {
      fail(ERR.parse);
    }
    if (isObject(body)) id = body.id ?? null;

    // Security first: nothing about orders is revealed to an unauthorised caller.
    if (!checkAuth(req.headers.get('Authorization'), cfg)) fail(ERR.auth);

    if (!isObject(body) || typeof body.method !== 'string' || !isObject(body.params)) fail(ERR.invalid);

    const result = await call(cfg, body.method, body.params);
    return json({ jsonrpc: '2.0', id, result });
  } catch (e) {
    const error = e instanceof PaymeError ? e.error : { ...ERR.system };
    return json({ jsonrpc: '2.0', id, error });
  }
}

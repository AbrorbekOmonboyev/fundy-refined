/**
 * Click SHOP API — Prepare (action=0) and Complete (action=1), called by Click.
 * Docs: https://docs.click.uz/en/shop-api/requests and https://docs.click.uz/en/shop-api/errors
 *
 * Kept free of Deno-only APIs so tests can call handleClick() directly in Node
 * (node:crypto works in both). Money logic and locking live in the database
 * (payment_* functions, migration 20261221000038_real_payments.sql).
 */
import { createHash } from 'node:crypto';
import { type DbResult, isError, json, type Payment, type Rpc, safeEqual } from '../_shared/payments.ts';

export type ClickConfig = {
  /** SECRET_KEY issued by Click. */
  secretKey: string;
  /** Our service_id at Click. Requests for any other service are refused. */
  serviceId: string;
  rpc: Rpc;
  /** For tests; defaults to Date.now(). */
  now?: () => number;
};

const NOTE: Record<number, string> = {
  0: 'Success',
  [-1]: 'SIGN CHECK FAILED!',
  [-2]: 'Incorrect parameter amount',
  [-3]: 'Action not found',
  [-4]: 'Already paid',
  [-5]: 'User does not exist',
  [-6]: 'Transaction does not exist',
  [-7]: 'Failed to update user',
  [-8]: 'Error in request from click',
  [-9]: 'Transaction cancelled',
};

export const md5 = (s: string) => createHash('md5').update(s, 'utf8').digest('hex');

/** sign_string as Click computes it (Prepare has no merchant_prepare_id). */
export function clickSign(p: Record<string, string>, secretKey: string): string {
  return md5(
    p.click_trans_id +
      p.service_id +
      secretKey +
      p.merchant_trans_id +
      (p.action === '1' ? p.merchant_prepare_id : '') +
      p.amount +
      p.action +
      p.sign_time,
  );
}

const REQUIRED = [
  'click_trans_id',
  'service_id',
  'click_paydoc_id',
  'merchant_trans_id',
  'amount',
  'action',
  'error',
  'sign_time',
  'sign_string',
];

/** Database error key → Click error code. */
function codeFor(key: string, payment?: Payment): number {
  switch (key) {
    case 'wrong_amount':
      return -2;
    case 'order_paid':
      return -4;
    case 'order_cancelled':
      return -9;
    case 'order_not_found':
    case 'order_unavailable':
      return -5;
    case 'not_found':
      return -6;
    case 'cannot_perform':
      return payment?.state === 2 ? -4 : -9;
    default: // order_busy, payments off, database trouble
      return -7;
  }
}

/** Handles one HTTP request from Click. Always HTTP 200 with a JSON body. */
export async function handleClick(req: Request, cfg: ClickConfig): Promise<Response> {
  const p: Record<string, string> = {};
  const reply = (error: number, extra: Record<string, unknown> = {}) =>
    json({
      click_trans_id: p.click_trans_id ? Number(p.click_trans_id) : undefined,
      merchant_trans_id: p.merchant_trans_id,
      ...extra,
      error,
      error_note: NOTE[error],
    });

  if (req.method !== 'POST') return reply(-8);
  try {
    for (const [k, v] of new URLSearchParams(await req.text())) p[k] = v;
  } catch {
    return reply(-8);
  }

  const complete = p.action === '1';
  for (const field of complete ? [...REQUIRED, 'merchant_prepare_id'] : REQUIRED) {
    if (!p[field]) return reply(-8);
  }
  if (p.action !== '0' && p.action !== '1') return reply(-3);

  if (!cfg.secretKey || !safeEqual(clickSign(p, cfg.secretKey), p.sign_string.toLowerCase())) return reply(-1);
  if (!cfg.serviceId || p.service_id !== cfg.serviceId) return reply(-8);
  if (!/^\d+$/.test(p.click_trans_id)) return reply(-8);

  const amount = Number(p.amount);
  if (!/^\d+(\.\d{1,2})?$/.test(p.amount) || !(amount > 0)) return reply(-2);
  const amountTiyin = Math.round(amount * 100);
  const clickError = Number(p.error);

  const db = async (fn: string, args: Record<string, unknown>): Promise<DbResult | null> => {
    try {
      return await cfg.rpc(fn, args);
    } catch {
      return null;
    }
  };

  if (!complete) {
    // ---- Prepare: check the order and reserve it ----
    const r = await db('payment_create', {
      p_provider: 'click',
      p_provider_tx_id: p.click_trans_id,
      p_order: p.merchant_trans_id,
      p_amount_tiyin: amountTiyin,
      p_provider_time_ms: (cfg.now ?? Date.now)(),
      p_timeout_ms: null,
      p_details: { click_paydoc_id: p.click_paydoc_id, sign_time: p.sign_time },
    });
    if (!r) return reply(-7);
    if (isError(r)) return reply(codeFor(r.error, r.payment));
    return reply(0, { merchant_prepare_id: r.id });
  }

  // ---- Complete: Click took the money (error = 0) or the payment failed (error < 0) ----
  const found = await db('payment_get', { p_provider: 'click', p_provider_tx_id: p.click_trans_id });
  if (!found) return reply(-7);
  if (isError(found) || String(found.id) !== p.merchant_prepare_id) return reply(-6);
  if (found.contribution_id !== p.merchant_trans_id) return reply(-5);
  if (found.amount_tiyin !== amountTiyin) return reply(-2);

  if (found.state === 2) return reply(-4);
  if (found.state < 0) return reply(-9);

  if (clickError < 0) {
    // Payment failed at Click: cancel it in our billing and answer -9, as the docs say.
    const c = await db('payment_cancel', { p_provider: 'click', p_provider_tx_id: p.click_trans_id, p_reason: null });
    if (!c || isError(c)) return reply(-7);
    return reply(-9);
  }

  const r = await db('payment_perform', {
    p_provider: 'click',
    p_provider_tx_id: p.click_trans_id,
    p_timeout_ms: null,
  });
  if (!r) return reply(-7);
  if (isError(r)) return reply(codeFor(r.error, r.payment));
  return reply(0, { merchant_confirm_id: r.id });
}

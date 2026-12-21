/**
 * Shared by the payme and click Edge Functions.
 * Plain web-standard code (no Deno-only APIs) so the tests can run it in Node.
 */

/** Calls a database function (supabase.rpc in production, PGlite in tests) and returns its result. */
export type Rpc = (fn: string, args: Record<string, unknown>) => Promise<any>;

/** What the payment_* database functions return for a payment. */
export type Payment = {
  id: number;
  transaction: string;
  provider_transaction_id: string;
  contribution_id: string;
  amount_tiyin: number;
  state: 1 | 2 | -1 | -2;
  reason: number | null;
  provider_time: number;
  create_time: number;
  perform_time: number;
  cancel_time: number;
};

export type DbResult = Payment | { error: string; payment?: Payment };

export function isError(r: DbResult): r is { error: string; payment?: Payment } {
  return typeof (r as { error?: string }).error === 'string';
}

/** Compares two secrets without leaking where they differ. */
export function safeEqual(a: string, b: string): boolean {
  const enc = new TextEncoder();
  const x = enc.encode(a);
  const y = enc.encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0 && a.length > 0;
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json; charset=UTF-8' },
  });
}

/**
 * Helpers for "where to go after signing in".
 * Only paths inside this site are allowed, so a link like
 * /login?next=https://evil.example can't send people elsewhere.
 */

export function safeNext(
  next: string | null | undefined,
  fallback = '/',
  origin: string = window.location.origin,
): string {
  // A tab or newline is dropped by the URL parser, so "/\t/evil.example" would become "//evil.example".
  // eslint-disable-next-line no-control-regex -- control characters are exactly what this refuses
  if (!next || !next.startsWith('/') || /[\\\u0000-\u001f\u007f]/.test(next)) return fallback;
  try {
    const url = new URL(next, origin);
    if (url.origin !== origin || url.pathname.startsWith('//')) return fallback;
    return url.pathname + url.search + url.hash;
  } catch {
    return fallback;
  }
}

/** Full URL of a page on this site, for links inside emails. */
export function absoluteUrl(path: string): string {
  return new URL(path, window.location.origin).toString();
}

/** /auth/callback URL that continues to `next` once the email link is opened. */
export function callbackUrl(next: string): string {
  return absoluteUrl(`/auth/callback?next=${encodeURIComponent(safeNext(next))}`);
}

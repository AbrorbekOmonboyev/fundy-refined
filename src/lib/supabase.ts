/**
 * The Supabase client — the app's single connection to the database,
 * login and file storage.
 *
 * Configure in .env.local (see .env.example). Until it is configured the
 * site keeps running on the built-in demo data, and `supabase` is null.
 */
import { createClient, type SupabaseClient } from '@supabase/supabase-js';
import type { Database } from '@/lib/database.types';

const url = import.meta.env.VITE_SUPABASE_URL;
const publishableKey = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY;

export const isSupabaseConfigured = Boolean(url && publishableKey);

// Fully typed from the live schema — regenerate with `npm run db:types` after database changes.
export const supabase: SupabaseClient<Database> | null = isSupabaseConfigured
  ? createClient<Database>(url!, publishableKey!, {
      // PKCE: email links come back to /auth/callback?code=… and are exchanged for a session.
      auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, flowType: 'pkce' },
    })
  : null;

/**
 * Public URL of a file in a public bucket. Paths starting with "/images/" are the site's own
 * static files. Anything else that looks like a link (another server, "//host", "data:") is
 * ignored, so a stored path can never make visitors load images from someone else's server.
 */
export function publicFileUrl(bucket: 'project-images' | 'avatars', path: string | null | undefined): string | null {
  if (!path) return null;
  // eslint-disable-next-line no-control-regex -- a hidden tab or newline must not reach the URL
  if (path.startsWith('/images/') && !/[\\\u0000-\u001f]/.test(path)) return path;
  if (/^(\/|\\|[a-z][a-z0-9+.-]*:)/i.test(path)) return null;
  return supabase ? supabase.storage.from(bucket).getPublicUrl(path).data.publicUrl : null;
}

/** Same-site link for a stored page path ("/explore?q=…"), or "/" when it would leave the site. */
export function sameSitePath(page: string, origin: string = window.location.origin): string {
  try {
    const url = new URL(page, origin);
    // "/.//host" resolves to the path "//host", which a browser opens as another site.
    if (url.origin !== origin || url.pathname.startsWith('//')) return '/';
    return url.pathname + url.search + url.hash;
  } catch {
    return '/';
  }
}

/**
 * Light versions of the site's own photos (made by `npm run images`):
 * phones load the 640 px WebP, big screens the 1280 px one. Other images are used as they are.
 */
export function responsiveImage(url: string | null | undefined): { src: string; srcSet?: string } | null {
  if (!url) return null;
  const m = /^(\/images\/.+)\.jpg$/.exec(url);
  if (!m) return { src: url };
  return { src: url, srcSet: `${m[1]}-640.webp 640w, ${m[1]}-1280.webp 1280w` };
}

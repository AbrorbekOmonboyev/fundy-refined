/**
 * Click SHOP API endpoint (Supabase Edge Function): Prepare and Complete for donations.
 * Give Click this one address for both the Prepare URL and the Complete URL.
 * See docs/PLAN-payments.md.
 *
 * Secrets (Supabase → Edge Functions → Secrets):
 *   CLICK_SECRET_KEY   SECRET_KEY issued by Click
 *   CLICK_SERVICE_ID   our service_id at Click
 * SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
 *
 * Deploy: npx supabase functions deploy click --no-verify-jwt
 * (Click sends no Supabase token; every request is checked by its MD5 signature instead.)
 */
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
import { handleClick } from './handler.ts';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});

Deno.serve(req =>
  handleClick(req, {
    secretKey: Deno.env.get('CLICK_SECRET_KEY') ?? '',
    serviceId: Deno.env.get('CLICK_SERVICE_ID') ?? '',
    rpc: async (fn, args) => {
      const { data, error } = await db.rpc(fn, args);
      if (error) {
        console.error(`click: ${fn} failed`, error.message);
        throw error;
      }
      return data;
    },
  }),
);

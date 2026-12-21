/**
 * Payme Merchant API endpoint (Supabase Edge Function).
 * Payme calls it to check, create, perform and cancel payments for donations.
 * See docs/PLAN-payments.md.
 *
 * Secrets (Supabase → Edge Functions → Secrets):
 *   PAYME_KEY     the web checkout key from Payme Business (TEST_KEY while testing in the sandbox)
 *   PAYME_LOGIN   optional; the Basic-auth login, "Paycom" unless Payme says otherwise
 * SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
 *
 * Deploy: npx supabase functions deploy payme --no-verify-jwt
 * (Payme sends no Supabase token; it is checked with the key instead.)
 */
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
import { handlePayme } from './handler.ts';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});

Deno.serve(req =>
  handlePayme(req, {
    key: Deno.env.get('PAYME_KEY') ?? '',
    login: Deno.env.get('PAYME_LOGIN') || 'Paycom',
    rpc: async (fn, args) => {
      const { data, error } = await db.rpc(fn, args);
      if (error) {
        console.error(`payme: ${fn} failed`, error.message);
        throw error;
      }
      return data;
    },
  }),
);

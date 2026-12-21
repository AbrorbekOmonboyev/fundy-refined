-- =============================================================================
-- Real payments, part 1: a donation can wait for its payment.
--
--   'awaiting_payment' — the backer started a Payme/Click payment; no money yet.
--                        Never counted in raised_amount or backer_count.
-- A failed or cancelled payment reuses 'cancelled' (added in migration 28).
--
-- Kept in its own file: a new enum value can only be used once this has committed.
-- See docs/PLAN-payments.md.
-- =============================================================================

alter type public.contribution_status add value if not exists 'awaiting_payment';

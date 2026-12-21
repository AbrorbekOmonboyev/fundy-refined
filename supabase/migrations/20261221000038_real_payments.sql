-- =============================================================================
-- Real payments, part 2: Payme and Click (see docs/PLAN-payments.md).
--
--   * private.settings 'real_payments' (default 'false'). While false, nothing changes:
--     contribute() keeps making simulated, instantly confirmed donations.
--     When 'true', start_payment() opens and simulated donations are refused.
--   * start_payment(): the backer's donation is written as 'awaiting_payment'
--     (is_simulated = false). It does not count anywhere yet.
--   * public.payments: one row per Payme/Click transaction. States use Payme's numbers:
--     1 created, 2 paid, -1 cancelled before payment, -2 cancelled after payment (refund).
--   * payment_* functions are called only by the payme / click Edge Functions
--     (service_role). Only private.confirm_paid_contribution() — reached through
--     payment_perform() — moves a donation to 'confirmed', and only then is it added
--     to raised_amount and backer_count. A trigger blocks every other path.
--   * Nobody using the API (anon, authenticated) can read or write payments.
--     A waiting donation is visible only to its backer.
-- =============================================================================

insert into private.settings (key, value) values ('real_payments', 'false')
on conflict (key) do nothing;

create function private.real_payments()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce((select value from private.settings where key = 'real_payments'), 'false') = 'true';
$$;

-- -----------------------------------------------------------------------------
-- Payments
-- -----------------------------------------------------------------------------
create table public.payments (
  id                       bigint generated always as identity primary key,  -- our transaction number
  contribution_id          uuid not null references public.contributions (id) on delete restrict,
  provider                 public.payment_method not null check (provider in ('payme', 'click')),
  provider_transaction_id  text not null check (char_length(provider_transaction_id) between 1 and 64),
  amount_tiyin             bigint not null check (amount_tiyin > 0),          -- 1 so'm = 100 tiyin
  state                    smallint not null default 1 check (state in (1, 2, -1, -2)),
  reason                   smallint,                                          -- why it was cancelled
  provider_time            timestamptz not null,                              -- when the provider created it
  created_at               timestamptz not null default date_trunc('milliseconds', now()),
  performed_at             timestamptz,
  cancelled_at             timestamptz,
  details                  jsonb not null default '{}',                       -- e.g. Click's click_paydoc_id
  unique (provider, provider_transaction_id),
  constraint performed_has_time check (state not in (2, -2) or performed_at is not null),
  constraint cancelled_has_time check (state > 0 or cancelled_at is not null)
);

-- A donation can have only one live payment (waiting or paid): it can't be paid twice.
create unique index payments_one_open_per_contribution
  on public.payments (contribution_id) where state in (1, 2);
create index payments_provider_time_idx on public.payments (provider, provider_time);

alter table public.payments enable row level security;
revoke all on public.payments from anon, authenticated;
-- No policies: the API roles get nothing. Only the functions below touch this table.

create index contributions_awaiting_idx on public.contributions (created_at)
  where status = 'awaiting_payment';

-- -----------------------------------------------------------------------------
-- Who may see a donation
-- -----------------------------------------------------------------------------
-- Unchanged for everything that already existed. A waiting real payment, or one that
-- never went through, is visible only to its backer.
drop policy "read related contributions" on public.contributions;
create policy "read related contributions" on public.contributions for select using (
  backer_id = auth.uid()
  or (
    status::text <> 'awaiting_payment'
    and not (status::text = 'cancelled' and not is_simulated)
    and (
      private.is_admin()
      or exists (select 1 from public.projects p where p.id = project_id and p.owner_id = auth.uid())
    )
  )
);

-- -----------------------------------------------------------------------------
-- Guard: how donations may be written
-- -----------------------------------------------------------------------------
create function private.guard_contribution_payment()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.is_simulated and private.real_payments() then
      raise exception 'simulated_payments_off';
    end if;
    if not new.is_simulated and new.status::text <> 'awaiting_payment' then
      raise exception 'real_payment_must_start_waiting';
    end if;
    return new;
  end if;

  if old.status::text = 'awaiting_payment' and new.status is distinct from old.status then
    if new.status::text = 'confirmed'
       and coalesce(current_setting('fundy.confirming_contribution', true), '') <> new.id::text then
      raise exception 'only_payment_confirms';
    end if;
    if new.status::text not in ('confirmed', 'cancelled') then
      raise exception 'invalid_payment_state';
    end if;
  end if;
  -- Nothing but a waiting donation may become 'awaiting_payment'.
  if new.status::text = 'awaiting_payment' and old.status::text <> 'awaiting_payment' then
    raise exception 'invalid_payment_state';
  end if;
  return new;
end;
$$;

create trigger guard_contribution_payment before insert or update of status on public.contributions
  for each row execute function private.guard_contribution_payment();

-- -----------------------------------------------------------------------------
-- Backer starts a real payment (website)
-- -----------------------------------------------------------------------------
create function public.start_payment(
  p_project_id    uuid,
  p_amount        bigint,
  p_provider      public.payment_method,
  p_is_anonymous  boolean default false,
  p_tip_amount    bigint default 0
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_user    uuid := auth.uid();
  v_project public.projects%rowtype;
  v_tip     bigint := coalesce(p_tip_amount, 0);
  v_id      uuid;
begin
  if v_user is null then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  if not private.real_payments() then
    raise exception 'real_payments_off';
  end if;
  if private.is_blocked(v_user) then
    raise exception 'account_blocked' using errcode = '42501';
  end if;
  if p_provider is null or p_provider not in ('payme', 'click') then
    raise exception 'provider_not_supported';
  end if;

  select * into v_project from public.projects where id = p_project_id;
  if not found then
    raise exception 'project_not_found' using errcode = 'P0002';
  end if;
  if v_project.status <> 'active' or now() >= v_project.ends_at then
    raise exception 'project_not_accepting_contributions';
  end if;
  if v_project.model <> 'donation' then
    raise exception 'real_payments_donations_only';
  end if;
  if v_project.owner_id = v_user then
    raise exception 'cannot_back_own_project';
  end if;
  if p_amount is null or p_amount < v_project.min_contribution then
    raise exception 'amount_below_minimum';
  end if;
  if p_amount > 1000000000 then
    raise exception 'amount_above_maximum';
  end if;
  if v_tip < 0 or v_tip > 10000000 then
    raise exception 'tip_invalid';
  end if;
  -- Stop one account from filling the table with unpaid orders.
  if (select count(*) from public.contributions
      where backer_id = v_user and status::text = 'awaiting_payment'
        and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too_many_pending_payments';
  end if;

  insert into public.contributions
    (project_id, backer_id, amount, payment_method, is_anonymous, status, is_simulated, tip_amount)
  values
    (p_project_id, v_user, p_amount, p_provider, coalesce(p_is_anonymous, false),
     'awaiting_payment'::text::public.contribution_status, false, v_tip)
  returning id into v_id;

  return jsonb_build_object(
    'contribution_id', v_id,
    'provider',        p_provider,
    'amount',          p_amount,
    'tip_amount',      v_tip,
    'total_amount',    p_amount + v_tip,
    'amount_tiyin',    (p_amount + v_tip) * 100
  );
end;
$$;

revoke all on function public.start_payment(uuid, bigint, public.payment_method, boolean, bigint) from public, anon;
grant execute on function public.start_payment(uuid, bigint, public.payment_method, boolean, bigint) to authenticated;

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------
create function private.ms(p_time timestamptz)
returns bigint
language sql immutable set search_path = ''
as $$
  select case when p_time is null then 0 else round(extract(epoch from p_time) * 1000)::bigint end;
$$;

-- What the Edge Functions get back for a payment.
create function private.payment_json(p public.payments)
returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object(
    'id',                      p.id,
    'transaction',             p.id::text,
    'provider_transaction_id', p.provider_transaction_id,
    'contribution_id',         p.contribution_id,
    'amount_tiyin',            p.amount_tiyin,
    'state',                   p.state,
    'reason',                  p.reason,
    'provider_time',           private.ms(p.provider_time),
    'create_time',             private.ms(p.created_at),
    'perform_time',            private.ms(p.performed_at),
    'cancel_time',             private.ms(p.cancelled_at),
    'details',                 p.details
  );
$$;

-- The order (donation) a provider names; null if the text isn't one of ours.
create function private.payment_order(p_order text)
returns uuid
language plpgsql immutable set search_path = ''
as $$
begin
  return p_order::uuid;
exception when invalid_text_representation then
  return null;
end;
$$;

-- Can this donation be paid now with this provider and amount? Returns an error key or null.
-- The caller must hold the donation row lock.
create function private.payment_order_problem(
  p_contribution public.contributions, p_provider public.payment_method, p_amount_tiyin bigint
)
returns text
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_project public.projects%rowtype;
begin
  if p_contribution.id is null or p_contribution.is_simulated or p_contribution.payment_method <> p_provider then
    return 'order_not_found';
  end if;
  if p_contribution.status::text in ('confirmed', 'refunded') then
    return 'order_paid';
  end if;
  if p_contribution.status::text <> 'awaiting_payment' then
    return 'order_cancelled';
  end if;
  if p_amount_tiyin is distinct from (p_contribution.amount + p_contribution.tip_amount) * 100 then
    return 'wrong_amount';
  end if;
  if not private.real_payments() then
    return 'order_unavailable';
  end if;
  select * into v_project from public.projects where id = p_contribution.project_id;
  if v_project.status <> 'active' or now() >= v_project.ends_at then
    return 'order_unavailable';
  end if;
  if exists (select 1 from public.payments where contribution_id = p_contribution.id and state in (1, 2)) then
    return 'order_busy';
  end if;
  return null;
end;
$$;

-- THE ONLY PATH from 'awaiting_payment' to 'confirmed'. Counts the money, like contribute().
create function private.confirm_paid_contribution(p_contribution_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_c          public.contributions%rowtype;
  v_owner      uuid;
  v_first_time boolean;
begin
  select * into v_c from public.contributions where id = p_contribution_id for update;
  if v_c.status::text <> 'awaiting_payment' then
    raise exception 'contribution_not_waiting';
  end if;
  select owner_id into v_owner from public.projects where id = v_c.project_id for update;

  v_first_time := not exists (
    select 1 from public.contributions
    where project_id = v_c.project_id and backer_id = v_c.backer_id and status in ('confirmed', 'pledged')
  );

  perform set_config('fundy.confirming_contribution', v_c.id::text, true);
  update public.contributions set status = 'confirmed' where id = v_c.id;
  perform set_config('fundy.confirming_contribution', '', true);

  update public.projects
  set raised_amount = raised_amount + v_c.amount,
      backer_count  = backer_count + case when v_first_time then 1 else 0 end
  where id = v_c.project_id;

  perform private.notify(v_owner, 'new_contribution',
    jsonb_build_object('project_id', v_c.project_id, 'contribution_id', v_c.id, 'amount', v_c.amount, 'pledged', false));
  perform private.notify(v_c.backer_id, 'contribution_confirmed',
    jsonb_build_object('project_id', v_c.project_id, 'contribution_id', v_c.id, 'amount', v_c.amount, 'pledged', false));
end;
$$;

-- Cancel one payment (locked by the caller) and its donation.
create function private.cancel_payment(p_payment public.payments, p_reason smallint)
returns public.payments
language plpgsql security definer set search_path = ''
as $$
declare
  v_c public.contributions%rowtype;
  v_p public.payments%rowtype;
begin
  select * into v_c from public.contributions where id = p_payment.contribution_id for update;

  if p_payment.state = 1 then
    update public.payments
    set state = -1, reason = p_reason, cancelled_at = date_trunc('milliseconds', now())
    where id = p_payment.id returning * into v_p;
    if v_c.status::text = 'awaiting_payment' then
      update public.contributions set status = 'cancelled' where id = v_c.id;
    end if;
  elsif p_payment.state = 2 then
    update public.payments
    set state = -2, reason = p_reason, cancelled_at = date_trunc('milliseconds', now())
    where id = p_payment.id returning * into v_p;
    -- Take the money back off the project (unless the closing job already marked it refunded).
    if v_c.status = 'confirmed' then
      update public.contributions set status = 'refunded' where id = v_c.id;
      update public.projects p
      set raised_amount = greatest(p.raised_amount - v_c.amount, 0),
          backer_count  = (select count(distinct backer_id) from public.contributions
                           where project_id = p.id and status in ('confirmed', 'pledged'))
      where p.id = v_c.project_id;
    end if;
    perform private.audit('payment.refund', 'contribution', v_c.id::text,
      jsonb_build_object('payment_id', p_payment.id, 'provider', p_payment.provider, 'reason', p_reason));
  else
    v_p := p_payment;
  end if;
  return v_p;
end;
$$;

-- -----------------------------------------------------------------------------
-- Called by the payme / click Edge Functions (service_role only)
--
-- Each returns jsonb: the payment (see private.payment_json), or {"error": key, ...}.
-- Errors are returned, not raised, so a timeout cancellation is saved.
-- Timeouts: p_timeout_ms (Payme: 43 200 000 = 12 h after Payme created it). Null = none.
-- -----------------------------------------------------------------------------

-- Payme CheckPerformTransaction (and a dry run of Click Prepare).
create function public.payment_check(p_provider public.payment_method, p_order text, p_amount_tiyin bigint)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_c       public.contributions%rowtype;
  v_problem text;
begin
  select * into v_c from public.contributions where id = private.payment_order(p_order);
  v_problem := private.payment_order_problem(v_c, p_provider, p_amount_tiyin);
  if v_problem is not null then
    return jsonb_build_object('error', v_problem);
  end if;
  return jsonb_build_object('ok', true, 'contribution_id', v_c.id, 'amount_tiyin', p_amount_tiyin);
end;
$$;

-- Payme CreateTransaction / Click Prepare. A repeat with the same transaction id returns
-- the same payment.
create function public.payment_create(
  p_provider            public.payment_method,
  p_provider_tx_id      text,
  p_order               text,
  p_amount_tiyin        bigint,
  p_provider_time_ms    bigint,
  p_timeout_ms          bigint default null,
  p_details             jsonb default '{}'
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_p       public.payments%rowtype;
  v_c       public.contributions%rowtype;
  v_problem text;
begin
  select * into v_p from public.payments
  where provider = p_provider and provider_transaction_id = p_provider_tx_id for update;

  if found then
    if v_p.contribution_id is distinct from private.payment_order(p_order) then
      return jsonb_build_object('error', 'order_not_found');
    end if;
    if v_p.amount_tiyin <> p_amount_tiyin then
      return jsonb_build_object('error', 'wrong_amount');
    end if;
    if v_p.state = 1 and p_timeout_ms is not null
       and now() - v_p.provider_time > make_interval(secs => p_timeout_ms / 1000.0) then
      v_p := private.cancel_payment(v_p, 4::smallint);
      return jsonb_build_object('error', 'cannot_perform', 'payment', private.payment_json(v_p));
    end if;
    if v_p.state <> 1 then
      return jsonb_build_object('error', 'cannot_perform', 'payment', private.payment_json(v_p));
    end if;
    return private.payment_json(v_p);
  end if;

  select * into v_c from public.contributions where id = private.payment_order(p_order) for update;
  v_problem := private.payment_order_problem(v_c, p_provider, p_amount_tiyin);
  if v_problem is not null then
    return jsonb_build_object('error', v_problem);
  end if;

  insert into public.payments
    (contribution_id, provider, provider_transaction_id, amount_tiyin, provider_time, details)
  values
    (v_c.id, p_provider, p_provider_tx_id, p_amount_tiyin,
     to_timestamp(p_provider_time_ms / 1000.0), coalesce(p_details, '{}'))
  returning * into v_p;

  return private.payment_json(v_p);
end;
$$;

-- Payme PerformTransaction / Click Complete. The money is taken: confirm the donation.
create function public.payment_perform(
  p_provider        public.payment_method,
  p_provider_tx_id  text,
  p_timeout_ms      bigint default null
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_p public.payments%rowtype;
begin
  select * into v_p from public.payments
  where provider = p_provider and provider_transaction_id = p_provider_tx_id for update;
  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;

  if v_p.state = 2 then
    return private.payment_json(v_p);           -- repeat: same answer
  end if;
  if v_p.state <> 1 then
    return jsonb_build_object('error', 'cannot_perform', 'payment', private.payment_json(v_p));
  end if;
  if p_timeout_ms is not null and now() - v_p.provider_time > make_interval(secs => p_timeout_ms / 1000.0) then
    v_p := private.cancel_payment(v_p, 4::smallint);
    return jsonb_build_object('error', 'cannot_perform', 'payment', private.payment_json(v_p));
  end if;

  update public.payments set state = 2, performed_at = date_trunc('milliseconds', now())
  where id = v_p.id returning * into v_p;
  perform private.confirm_paid_contribution(v_p.contribution_id);

  return private.payment_json(v_p);
end;
$$;

-- Payme CancelTransaction / Click Complete with an error. A repeat returns the same answer.
create function public.payment_cancel(
  p_provider        public.payment_method,
  p_provider_tx_id  text,
  p_reason          smallint default null
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_p public.payments%rowtype;
begin
  select * into v_p from public.payments
  where provider = p_provider and provider_transaction_id = p_provider_tx_id for update;
  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;
  return private.payment_json(private.cancel_payment(v_p, p_reason));
end;
$$;

-- Payme CheckTransaction.
create function public.payment_get(p_provider public.payment_method, p_provider_tx_id text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_p public.payments%rowtype;
begin
  select * into v_p from public.payments
  where provider = p_provider and provider_transaction_id = p_provider_tx_id;
  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;
  return private.payment_json(v_p);
end;
$$;

-- Payme GetStatement: payments the provider created between two times (inclusive).
create function public.payment_statement(p_provider public.payment_method, p_from_ms bigint, p_to_ms bigint)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(private.payment_json(p) order by p.provider_time, p.id), '[]'::jsonb)
  from public.payments p
  where p.provider = p_provider
    and p.provider_time between to_timestamp(p_from_ms / 1000.0) and to_timestamp(p_to_ms / 1000.0);
$$;

revoke all on function
  public.payment_check(public.payment_method, text, bigint),
  public.payment_create(public.payment_method, text, text, bigint, bigint, bigint, jsonb),
  public.payment_perform(public.payment_method, text, bigint),
  public.payment_cancel(public.payment_method, text, smallint),
  public.payment_get(public.payment_method, text),
  public.payment_statement(public.payment_method, bigint, bigint)
from public, anon, authenticated;
grant execute on function
  public.payment_check(public.payment_method, text, bigint),
  public.payment_create(public.payment_method, text, text, bigint, bigint, bigint, jsonb),
  public.payment_perform(public.payment_method, text, bigint),
  public.payment_cancel(public.payment_method, text, smallint),
  public.payment_get(public.payment_method, text),
  public.payment_statement(public.payment_method, bigint, bigint)
to service_role;

-- -----------------------------------------------------------------------------
-- Clean-up: waiting donations nobody paid for within a day are cancelled
-- (a payment still waiting after a day is cancelled too, reason 4 = timeout;
-- Payme itself gives up after 12 hours).
-- -----------------------------------------------------------------------------
create function private.expire_unpaid_contributions()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_p     public.payments%rowtype;
  v_count integer;
begin
  for v_p in
    select * from public.payments
    where state = 1 and created_at < now() - interval '1 day'
    for update skip locked
  loop
    perform private.cancel_payment(v_p, 4::smallint);
  end loop;

  update public.contributions c set status = 'cancelled'
  where c.status::text = 'awaiting_payment'
    and c.created_at < now() - interval '1 day'
    and not exists (select 1 from public.payments p where p.contribution_id = c.id and p.state in (1, 2));
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('expire-unpaid-contributions', '7 * * * *', 'select private.expire_unpaid_contributions()');
  else
    raise notice 'pg_cron not available — expire-unpaid-contributions not scheduled';
  end if;
end;
$$;

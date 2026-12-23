-- Security audit, batch 7: investment campaign rules (before Musharakah or real payments).
--
-- Before:
--   * contribute_cart() with an empty cart skipped every investment rule (W9).
--   * One unpaid pledge could close someone else's investment raise at its goal, and
--     nothing reopened it when that pledge went away (W11).
--   * The admin's company check didn't record which registration number was checked;
--     the founder could change it afterwards and investors' cards were still charged (W25).
--   * Cards were charged even when the founder had been blocked or lost their identity (W26).
--   * A person's first-campaign limit only checked the goal of one campaign: the money
--     raised could pass it, and several "first" campaigns could run at once (W30, W31).
--   * A project or its parts could be changed while it was being submitted (W36).
--
-- Now each of these is refused or undone in the database itself.

alter table public.projects
  add column if not exists goal_closed_from timestamptz,              -- planned end when the goal closed it early
  add column if not exists registration_number_confirmed text;        -- the MChJ number the admin checked

-- 1. The cart is for reward projects only (W9) ---------------------------------

create or replace function public.contribute_cart(
  p_project_id      uuid,
  p_items           jsonb,
  p_extra_amount    bigint default 0,
  p_payment_method  public.payment_method default 'click',
  p_is_anonymous    boolean default false
)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_user        uuid := auth.uid();
  v_project     public.projects%rowtype;
  v_line        record;
  v_tier        public.reward_tiers%rowtype;
  v_mine        integer;
  v_items_total bigint := 0;
  v_total       bigint;
  v_has_main    boolean := false;
  v_has_addon   boolean := false;
  v_first_main  uuid;
  v_first_time  boolean;
  v_id          uuid;
begin
  if v_user is null then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  if private.is_blocked(v_user) then
    raise exception 'account_blocked' using errcode = '42501';
  end if;
  if p_extra_amount is null or p_extra_amount < 0 then
    raise exception 'amount_below_minimum';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 30 then
    raise exception 'cart_invalid';
  end if;

  select * into v_project from public.projects where id = p_project_id for update;
  if not found then
    raise exception 'project_not_found' using errcode = 'P0002';
  end if;
  if v_project.status <> 'active' or now() >= v_project.ends_at then
    raise exception 'project_not_accepting_contributions';
  end if;
  if v_project.owner_id = v_user then
    raise exception 'cannot_back_own_project';
  end if;
  -- The cart is for reward projects only; donations and investments go through contribute().
  if v_project.model <> 'reward' then
    raise exception 'rewards_not_available';
  end if;

  -- The cart, one line per reward (same reward twice → quantities added up).
  create temporary table if not exists cart_lines (reward_id uuid primary key, quantity integer) on commit drop;
  truncate cart_lines;
  begin
    insert into cart_lines (reward_id, quantity)
    select (x ->> 'reward_id')::uuid, sum((x ->> 'quantity')::integer)
    from jsonb_array_elements(p_items) x
    group by 1;
  exception when others then
    raise exception 'cart_invalid';
  end;
  if exists (select 1 from cart_lines where quantity is null or quantity < 1 or quantity > 99) then
    raise exception 'cart_invalid';
  end if;

  -- Check every reward, locked in a fixed order (no deadlocks between two carts).
  for v_line in select * from cart_lines order by reward_id loop
    select * into v_tier from public.reward_tiers
      where id = v_line.reward_id and project_id = p_project_id
      for update;
    if not found or v_tier.is_hidden then
      raise exception 'reward_not_found' using errcode = 'P0002';
    end if;
    if (v_tier.available_from is not null and now() < v_tier.available_from)
       or (v_tier.available_until is not null and now() >= v_tier.available_until) then
      raise exception 'reward_not_available_now';
    end if;
    if v_tier.quantity_limit is not null and v_tier.claimed_count + v_line.quantity > v_tier.quantity_limit then
      raise exception 'reward_sold_out';
    end if;
    if v_tier.per_backer_limit is not null then
      select coalesce(sum(i.quantity), 0) into v_mine
      from public.contribution_items i
      join public.contributions c on c.id = i.contribution_id
      where i.reward_tier_id = v_tier.id and c.backer_id = v_user and c.status = 'confirmed';
      if v_mine + v_line.quantity > v_tier.per_backer_limit then
        raise exception 'reward_limit_per_backer';
      end if;
    end if;
    v_items_total := v_items_total + v_tier.amount * v_line.quantity;
    if v_tier.kind = 'reward' then
      v_has_main := true;
      v_first_main := coalesce(v_first_main, v_tier.id);
    else
      v_has_addon := true;
    end if;
  end loop;

  -- Add-ons ride along with a main reward: in this cart, or one backed before.
  if v_has_addon and not v_has_main and not v_project.allow_addons_only
     and not exists (
       select 1 from public.contribution_items i
       join public.contributions c on c.id = i.contribution_id
       where c.project_id = p_project_id and c.backer_id = v_user and c.status = 'confirmed' and i.kind = 'reward'
     ) then
    raise exception 'addon_needs_reward';
  end if;

  v_total := v_items_total + p_extra_amount;
  if v_total < v_project.min_contribution then
    raise exception 'amount_below_minimum';
  end if;
  if v_total > 1000000000 then
    raise exception 'amount_above_maximum';
  end if;

  v_first_time := not exists (
    select 1 from public.contributions
    where project_id = p_project_id and backer_id = v_user and status = 'confirmed'
  );

  insert into public.contributions
    (project_id, backer_id, amount, reward_tier_id, payment_method, is_anonymous, extra_amount)
  values
    (p_project_id, v_user, v_total, v_first_main, p_payment_method, coalesce(p_is_anonymous, false), p_extra_amount)
  returning id into v_id;

  insert into public.contribution_items (contribution_id, reward_tier_id, kind, quantity, unit_amount)
  select v_id, t.id, t.kind, l.quantity, t.amount
  from cart_lines l join public.reward_tiers t on t.id = l.reward_id;

  update public.reward_tiers t set claimed_count = t.claimed_count + l.quantity
  from cart_lines l where t.id = l.reward_id;

  update public.projects
  set raised_amount = raised_amount + v_total,
      backer_count  = backer_count + case when v_first_time then 1 else 0 end
  where id = p_project_id;

  perform private.notify(v_project.owner_id, 'new_contribution',
    jsonb_build_object('project_id', p_project_id, 'contribution_id', v_id, 'amount', v_total));
  perform private.notify(v_user, 'contribution_confirmed',
    jsonb_build_object('project_id', p_project_id, 'contribution_id', v_id, 'amount', v_total));

  return v_id;
end;
$$;

-- 2. Contributions: first-campaign limit (W30), remember the planned end (W11) ----

create or replace function public.contribute(
  p_project_id      uuid,
  p_amount          bigint,
  p_payment_method  public.payment_method,
  p_reward_tier_id  uuid default null,
  p_is_anonymous    boolean default false,
  p_tip_amount      bigint default 0
)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_user         uuid := auth.uid();
  v_project      public.projects%rowtype;
  v_price        bigint;
  v_terms        public.equity_terms%rowtype;
  v_share        numeric(7,4);
  v_first_time   boolean;
  v_pledge       boolean;
  v_tip          bigint := coalesce(p_tip_amount, 0);
  v_id           uuid;
begin
  if p_reward_tier_id is not null then
    if v_tip <> 0 then
      raise exception 'tip_only_for_donations';
    end if;
    select amount into v_price from public.reward_tiers where id = p_reward_tier_id and project_id = p_project_id;
    if v_price is not null and p_amount is not null and p_amount < v_price then
      raise exception 'amount_below_reward_price';
    end if;
    return public.contribute_cart(
      p_project_id,
      jsonb_build_array(jsonb_build_object('reward_id', p_reward_tier_id, 'quantity', 1)),
      greatest(coalesce(p_amount, 0) - coalesce(v_price, 0), 0),
      p_payment_method,
      p_is_anonymous
    );
  end if;

  if v_user is null then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  if private.is_blocked(v_user) then
    raise exception 'account_blocked' using errcode = '42501';
  end if;

  select * into v_project from public.projects where id = p_project_id for update;
  if not found then
    raise exception 'project_not_found' using errcode = 'P0002';
  end if;
  if v_project.status <> 'active' or now() >= v_project.ends_at then
    raise exception 'project_not_accepting_contributions';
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
  if v_tip > 0 and v_project.model <> 'donation' then
    raise exception 'tip_only_for_donations';
  end if;
  -- A person's first campaigns together stop at the first-campaign limit, not only their goals.
  if v_project.organizer_type = 'individual'
     and p_amount + (select coalesce(sum(raised_amount), 0) from public.projects
                     where owner_id = v_project.owner_id and status in ('active', 'funded')) >
         coalesce((select value::bigint from private.settings where key = 'individual_first_cap'), 50000000)
     and not exists (select 1 from public.projects
                     where owner_id = v_project.owner_id and id <> p_project_id and status = 'completed') then
    raise exception 'campaign_limit_reached';
  end if;

  if v_project.model = 'equity' then
    select * into v_terms from public.equity_terms where project_id = p_project_id;
    if not found then
      raise exception 'equity_terms_missing';
    end if;
    -- Never more than what is left of the goal: the profit share is promised against the goal.
    if p_amount > v_project.target_amount - v_project.raised_amount then
      raise exception 'amount_above_remaining';
    end if;
    -- The last piece may be smaller than the minimum.
    if p_amount < v_terms.min_investment and p_amount <> v_project.target_amount - v_project.raised_amount then
      raise exception 'amount_below_minimum';
    end if;
    v_share := round(p_amount::numeric / v_project.target_amount * v_terms.investor_profit_share_pct, 4);
  end if;
  v_pledge := v_project.model = 'equity' and v_project.pay_after_registration;

  v_first_time := not exists (
    select 1 from public.contributions
    where project_id = p_project_id and backer_id = v_user and status in ('confirmed', 'pledged')
  );

  insert into public.contributions
    (project_id, backer_id, amount, payment_method, equity_share_pct, is_anonymous, extra_amount, status,
     charge_authorized_at, tip_amount)
  values
    (p_project_id, v_user, p_amount, p_payment_method, v_share, coalesce(p_is_anonymous, false),
     case when v_project.model = 'reward' then p_amount else 0 end,
     case when v_pledge then 'pledged' else 'confirmed' end::public.contribution_status,
     case when v_pledge then now() end,
     v_tip)
  returning id into v_id;

  update public.projects
  set raised_amount = raised_amount + p_amount,
      backer_count  = backer_count + case when v_first_time then 1 else 0 end
  where id = p_project_id;

  perform private.notify(v_project.owner_id, 'new_contribution',
    jsonb_build_object('project_id', p_project_id, 'contribution_id', v_id, 'amount', p_amount, 'pledged', v_pledge));
  perform private.notify(v_user, 'contribution_confirmed',
    jsonb_build_object('project_id', p_project_id, 'contribution_id', v_id, 'amount', p_amount, 'pledged', v_pledge));

  -- An investment raise closes as soon as it is fully pledged (the 60-day registration clock starts now).
  if v_project.model = 'equity' and v_project.raised_amount + p_amount >= v_project.target_amount then
    -- Remember the planned end: if pledges drop out before the company check, it reopens.
    update public.projects set goal_closed_from = ends_at, ends_at = now() where id = p_project_id;
    perform private.close_ended_projects();
  end if;

  return v_id;
end;
$$;

-- 3. One person's first campaigns share the limit (W31) ------------------------

create or replace function private.block_non_donation_submit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_cap bigint;
begin
  if new.status = 'pending_review' and old.status is distinct from 'pending_review' and private.donation_only() then
    if new.model <> 'donation' then
      raise exception 'donation_only';
    end if;
    if new.organizer_type not in ('ngo', 'individual') then
      raise exception 'organizer_not_open';
    end if;
    if new.organizer_type = 'individual' then
      v_cap := coalesce((select value::bigint from private.settings where key = 'individual_first_cap'), 50000000);
      -- One person's first campaigns together stay under the limit (one submit at a time per person).
      perform 1 from public.profiles where id = new.owner_id for update;
      if not exists (select 1 from public.projects
                     where owner_id = new.owner_id and id <> new.id and status = 'completed')
         and new.target_amount + coalesce((select sum(target_amount) from public.projects
                                           where owner_id = new.owner_id and id <> new.id
                                             and status in ('pending_review', 'active', 'funded')), 0) > v_cap then
        raise exception 'individual_cap_exceeded' using detail = v_cap::text;
      end if;
    end if;
  end if;
  return new;
end;
$$;

-- 4. Reopen an investment raise that drops below its goal before the company check (W11)

create or replace function private.reopen_short_campaign(p_project_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v public.projects%rowtype;
begin
  select * into v from public.projects where id = p_project_id for update;
  if not found or v.status <> 'funded' or not v.pay_after_registration
     or v.registration_confirmed_at is not null or v.raised_amount >= v.target_amount then
    return;
  end if;

  if v.goal_closed_from is not null and v.goal_closed_from > now() then
    -- Closed early by pledges that are gone: it takes investors again until its planned end.
    update public.projects
    set status = 'active', ends_at = v.goal_closed_from, goal_closed_from = null, registration_due_at = null
    where id = p_project_id;
  else
    update public.projects set status = 'unsuccessful', registration_due_at = null where id = p_project_id;
    perform private.notify(v.owner_id, 'project_ended',
      jsonb_build_object('project_id', p_project_id, 'status', 'unsuccessful', 'owner', true));
    perform private.notify_project_audience(p_project_id, 'project_ended',
      jsonb_build_object('project_id', p_project_id, 'status', 'unsuccessful'), v.owner_id);
    insert into public.notifications (user_id, type, data)
    select distinct backer_id, 'project_ended'::public.notification_type,
           jsonb_build_object('project_id', p_project_id, 'status', 'unsuccessful')
    from public.contributions where project_id = p_project_id and status = 'pledged';
    update public.contributions
    set status = case when status = 'pledged' then 'cancelled' else 'refunded' end::public.contribution_status
    where project_id = p_project_id and status in ('confirmed', 'pledged');
  end if;
end;
$$;
revoke all on function private.reopen_short_campaign(uuid) from public, anon, authenticated;

-- 5. Blocking someone undoes their unpaid pledges and stops their pending charges (W11, W26)

create or replace function public.admin_set_user_blocked(p_user_id uuid, p_blocked boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v record;
begin
  perform private.require_admin();
  if p_user_id = auth.uid() then
    raise exception 'cannot_block_self';
  end if;
  update public.profiles set is_blocked = p_blocked where id = p_user_id;
  if not found then
    raise exception 'user_not_found' using errcode = 'P0002';
  end if;

  if p_blocked then
    -- Their unpaid pledges leave every campaign that hasn't charged cards yet.
    for v in
      select c.project_id, sum(c.amount) as amount
      from public.contributions c
      join public.projects p on p.id = c.project_id
      where c.backer_id = p_user_id and c.status = 'pledged'
        and (p.status = 'active' or (p.status = 'funded' and p.pledge_payment_due_at is null))
      group by c.project_id
    loop
      perform 1 from public.projects where id = v.project_id for update;
      update public.contributions set status = 'cancelled'
      where project_id = v.project_id and backer_id = p_user_id and status = 'pledged';
      update public.projects p
      set raised_amount = greatest(p.raised_amount - v.amount, 0),
          backer_count = (select count(distinct backer_id) from public.contributions
                          where project_id = p.id and status in ('confirmed', 'pledged'))
      where p.id = v.project_id;
      perform private.reopen_short_campaign(v.project_id);
    end loop;

    -- Their own investment raises that are waiting to charge investors end here.
    for v in
      update public.projects
      set status = 'unsuccessful'
      where owner_id = p_user_id and status = 'funded' and pay_after_registration
        and pledge_payment_due_at is null
      returning id
    loop
      insert into public.notifications (user_id, type, data)
      select distinct backer_id, 'pledges_cancelled'::public.notification_type,
             jsonb_build_object('project_id', v.id, 'reason', 'founder_blocked')
      from public.contributions where project_id = v.id and status = 'pledged';
      update public.contributions set status = 'cancelled' where project_id = v.id and status = 'pledged';
    end loop;
  end if;

  perform private.audit('user.set_blocked', 'user', p_user_id::text, jsonb_build_object('blocked', p_blocked));
end;
$$;

-- 6. The company check records the number the admin saw; it can't change before charge day (W25)

drop function if exists public.admin_confirm_registration(uuid);
create function public.admin_confirm_registration(p_project_id uuid, p_registration_number text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_project   public.projects%rowtype;
  v_number    text;
  v_charge_at timestamptz;
begin
  perform private.require_admin();
  perform private.require_not_own_project(p_project_id);

  select * into v_project from public.projects where id = p_project_id for update;
  if not found then
    raise exception 'project_not_found' using errcode = 'P0002';
  end if;
  if not v_project.pay_after_registration or v_project.status <> 'funded'
     or v_project.registration_confirmed_at is not null
     or v_project.registration_due_at <= now() then
    raise exception 'registration_not_awaited';
  end if;
  select trim(registration_number) into v_number
  from public.founder_profiles where user_id = v_project.owner_id for update;
  if char_length(coalesce(v_number, '')) = 0 then
    raise exception 'registration_number_missing';
  end if;
  -- Only the number the admin actually checked can be confirmed.
  if v_number is distinct from trim(coalesce(p_registration_number, '')) then
    raise exception 'registration_number_changed';
  end if;

  v_charge_at := v_project.registration_due_at + interval '1 day';
  update public.projects
  set organizer_type = 'mchj', registration_confirmed_at = now(), charge_at = v_charge_at,
      registration_number_confirmed = v_number
  where id = p_project_id;

  insert into public.notifications (user_id, type, data)
  select distinct backer_id, 'pledge_payment_due'::public.notification_type,
         jsonb_build_object('project_id', p_project_id, 'charge_at', v_charge_at)
  from public.contributions
  where project_id = p_project_id and status = 'pledged';
  perform private.notify(v_project.owner_id, 'pledge_payment_due',
    jsonb_build_object('project_id', p_project_id, 'charge_at', v_charge_at, 'owner', true));

  perform private.audit('project.registration_confirmed', 'project', p_project_id::text,
    jsonb_build_object('registration_number', v_number));
end;
$$;
revoke all on function public.admin_confirm_registration(uuid, text) from public, anon;
grant execute on function public.admin_confirm_registration(uuid, text) to authenticated;

create or replace function private.lock_confirmed_registration()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if trim(coalesce(new.registration_number, '')) is distinct from trim(coalesce(old.registration_number, ''))
     and exists (select 1 from public.projects
                 where owner_id = new.user_id and status = 'funded'
                   and registration_confirmed_at is not null and pledge_payment_due_at is null) then
    raise exception 'registration_locked';
  end if;
  return new;
end;
$$;
drop trigger if exists lock_confirmed_registration on public.founder_profiles;
create trigger lock_confirmed_registration
  before update of registration_number on public.founder_profiles
  for each row execute function private.lock_confirmed_registration();

-- Projects confirmed before this change: record the number they have now.
update public.projects p
set registration_number_confirmed = trim(f.registration_number)
from public.founder_profiles f
where f.user_id = p.owner_id and p.registration_confirmed_at is not null
  and p.registration_number_confirmed is null and char_length(trim(coalesce(f.registration_number, ''))) > 0;

-- 7. Charge day skips blocked founders and founders without an identity (W26)

create or replace function private.close_ended_projects()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_project record;
  v_c       record;
  v_count   integer := 0;
  v_unpaid  bigint;
  v_ok      boolean;
begin
  -- 1. Campaigns whose time is up.
  for v_project in
    update public.projects
    set status = case when raised_amount >= target_amount then 'funded' else 'unsuccessful' end::public.project_status,
        registration_due_at = case when pay_after_registration and raised_amount >= target_amount
                                   then now() + interval '60 days' end
    where status = 'active' and ends_at <= now()
    returning id, owner_id, status, registration_due_at
  loop
    v_count := v_count + 1;

    if v_project.status = 'unsuccessful' then
      update public.contributions
      set status = case when status = 'pledged' then 'cancelled' else 'refunded' end::public.contribution_status
      where project_id = v_project.id and status in ('confirmed', 'pledged');
    end if;

    perform private.notify(v_project.owner_id, 'project_ended',
      jsonb_build_object('project_id', v_project.id, 'status', v_project.status,
                         'registration_due_at', v_project.registration_due_at, 'owner', true));
    perform private.notify_project_audience(v_project.id, 'project_ended',
      jsonb_build_object('project_id', v_project.id, 'status', v_project.status,
                         'registration_due_at', v_project.registration_due_at), v_project.owner_id);
  end loop;

  -- 2. Goal reached, but no company by the deadline: decline every pledge.
  for v_project in
    update public.projects
    set status = 'unsuccessful'
    where status = 'funded' and pay_after_registration
      and registration_confirmed_at is null and registration_due_at <= now()
    returning id, owner_id
  loop
    v_count := v_count + 1;
    update public.contributions set status = 'cancelled'
    where project_id = v_project.id and status = 'pledged';
    perform private.notify(v_project.owner_id, 'pledges_cancelled',
      jsonb_build_object('project_id', v_project.id, 'reason', 'not_registered'));
    perform private.notify_project_audience(v_project.id, 'pledges_cancelled',
      jsonb_build_object('project_id', v_project.id, 'reason', 'not_registered'), v_project.owner_id);
  end loop;

  -- 3. Charge day: charge every authorised card. Charges that fail get 7 days to pay by hand.
  for v_project in
    select p.id, p.owner_id from public.projects p
    where p.registration_confirmed_at is not null and p.charge_at <= now()
      and p.pledge_payment_due_at is null
      -- Never charge for a founder who is blocked or whose identity was removed: the charge waits.
      and not private.is_blocked(p.owner_id)
      and exists (select 1 from public.founder_identities i where i.user_id = p.owner_id)
    for update
  loop
    v_count := v_count + 1;
    for v_c in
      select * from public.contributions
      where project_id = v_project.id and status = 'pledged'
      for update
    loop
      -- Real payments: charge the saved Payme / Click card here and set v_ok from the answer.
      v_ok := v_c.charge_authorized_at is not null;   -- demo: an authorised charge always succeeds
      if v_ok then
        update public.contributions set status = 'confirmed' where id = v_c.id;
        perform private.notify(v_c.backer_id, 'contribution_confirmed',
          jsonb_build_object('project_id', v_project.id, 'contribution_id', v_c.id, 'amount', v_c.amount, 'paid', true));
      end if;
    end loop;

    update public.projects set pledge_payment_due_at = now() + interval '7 days' where id = v_project.id;

    insert into public.notifications (user_id, type, data)
    select distinct backer_id, 'pledge_payment_due'::public.notification_type,
           jsonb_build_object('project_id', v_project.id, 'due_at', now() + interval '7 days', 'failed', true)
    from public.contributions
    where project_id = v_project.id and status = 'pledged';
    perform private.notify(v_project.owner_id, 'pledge_payment_due',
      jsonb_build_object('project_id', v_project.id, 'charged', true, 'owner', true));
  end loop;

  -- 4. Payment window closed: unpaid pledges are dropped and leave the total.
  for v_project in
    select p.id, p.owner_id from public.projects p
    where p.pledge_payment_due_at <= now()
      and exists (select 1 from public.contributions c where c.project_id = p.id and c.status = 'pledged')
    for update
  loop
    v_count := v_count + 1;
    with gone as (
      update public.contributions set status = 'cancelled'
      where project_id = v_project.id and status = 'pledged'
      returning amount
    )
    select coalesce(sum(amount), 0) into v_unpaid from gone;

    update public.projects p
    set raised_amount = greatest(p.raised_amount - v_unpaid, 0),
        backer_count = (select count(distinct backer_id) from public.contributions
                        where project_id = p.id and status = 'confirmed')
    where p.id = v_project.id;

    perform private.notify(v_project.owner_id, 'pledges_cancelled',
      jsonb_build_object('project_id', v_project.id, 'reason', 'not_paid', 'amount', v_unpaid));
  end loop;

  return v_count;
end;
$$;

-- 8. Nothing changes while a project is being submitted or reviewed (W36) ----------
-- Owners edit through the API as 'authenticated'. These triggers re-read the project's
-- status with a lock that waits for submit_project, so a write that raced a submit is refused.

create or replace function private.project_status_now(p_project_id uuid)
returns public.project_status
language sql volatile security definer set search_path = ''
as $$
  select status from public.projects where id = p_project_id for share;
$$;
revoke all on function private.project_status_now(uuid) from public, anon;
-- The trigger below runs as the signed-in owner. The private schema isn't exposed by the API.
grant execute on function private.project_status_now(uuid) to authenticated;

create or replace function private.guard_editable_project()
returns trigger
language plpgsql set search_path = ''
as $$
begin
  if current_user <> 'authenticated' then
    return coalesce(new, old);
  end if;
  if tg_table_name = 'projects' then
    if old.status not in ('draft', 'changes_requested') then
      raise exception 'project_not_editable';
    end if;
  elsif coalesce(private.project_status_now(
          case when tg_op = 'DELETE' then old.project_id else new.project_id end), 'draft')
        not in ('draft', 'changes_requested')
     or (tg_op = 'UPDATE' and old.project_id is distinct from new.project_id
         and coalesce(private.project_status_now(old.project_id), 'draft') not in ('draft', 'changes_requested')) then
    raise exception 'project_not_editable';
  end if;
  return coalesce(new, old);
end;
$$;

drop trigger if exists guard_editable_project on public.projects;
create trigger guard_editable_project before update or delete on public.projects
  for each row execute function private.guard_editable_project();
do $$
declare t text;
begin
  foreach t in array array['project_translations', 'budget_items', 'milestones', 'reward_tiers',
                           'equity_terms', 'project_documents'] loop
    execute format('drop trigger if exists guard_editable_project on public.%I', t);
    execute format('create trigger guard_editable_project before insert or update or delete on public.%I
                    for each row execute function private.guard_editable_project()', t);
  end loop;
end;
$$;

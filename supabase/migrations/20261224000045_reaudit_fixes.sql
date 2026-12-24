-- Fundy security audit, batch 9: what the re-audit found (docs: security-audit FIX-PLAN, Batch 9).
--  1. A blocked account can't be deleted (that would erase the comments it was blocked for).
--  2. Project files must sit in the owner's own project folder, so a file can't be swapped
--     from a second account after review.
--  3. The first-campaign limit: one shared check for donations and the cart, and the owner's
--     campaigns are locked while it runs, so two donations at the same moment can't both pass it.
--  4. Rate limits: one request at a time per person and kind, so parallel requests can't all
--     slip under the limit.

-- 1. No deleting a blocked account ------------------------------------------------

create or replace function private.account_delete_blocker(p_user uuid)
returns text
language sql stable security definer set search_path = ''
as $$
  select case
    when private.is_blocked(p_user) then 'account_blocked'
    when exists (select 1 from public.contributions where backer_id = p_user)
      or exists (select 1 from public.projects where owner_id = p_user) then 'account_has_activity'
    when exists (select 1 from public.profiles where id = p_user and role = 'admin') then 'account_is_admin'
  end;
$$;
revoke all on function private.account_delete_blocker(uuid) from public, anon, authenticated;

-- 2. Project files live in the owner's own project folder -------------------------
-- Only new and changed paths are checked; the paths already stored were checked by hand.

-- p_site_images: a picture may also be one of the site's own /images/ files (not for documents).
create or replace function private.is_project_file(p_path text, p_project_id uuid, p_site_images boolean)
returns boolean
language sql stable security definer set search_path = ''
as $$
  -- No ".", ".." or empty folder, "%", backslash or hidden character anywhere: the browser and the
  -- storage server would resolve those into another folder than the one checked here.
  select p_path is null
    or (p_path !~ '(^|/)\.{1,2}(/|$)' and p_path !~ '//' and p_path !~ '[%\\[:cntrl:]]'
        and ((p_site_images and p_path like '/images/%')
             or exists (
               select 1 from public.projects p
               where p.id = p_project_id
                 and (storage.foldername(p_path))[1] = p.owner_id::text
                 and (storage.foldername(p_path))[2] = p.id::text
             )));
$$;
revoke all on function private.is_project_file(text, uuid, boolean) from public, anon, authenticated;

create or replace function private.require_project_files()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_path text;
begin
  if tg_table_name = 'projects' then
    if (tg_op = 'INSERT' or new.cover_image_path is distinct from old.cover_image_path)
       and not private.is_project_file(new.cover_image_path, new.id, true) then
      raise exception 'file_not_in_project_folder';
    end if;
  elsif tg_table_name = 'reward_tiers' then
    if tg_op = 'INSERT' or new.image_paths is distinct from old.image_paths or new.project_id <> old.project_id then
      foreach v_path in array coalesce(new.image_paths, '{}') loop
        if not private.is_project_file(v_path, new.project_id, true) then
          raise exception 'file_not_in_project_folder';
        end if;
      end loop;
    end if;
  elsif tg_table_name = 'project_documents' then
    if (tg_op = 'INSERT' or new.storage_path is distinct from old.storage_path or new.project_id <> old.project_id)
       and not private.is_project_file(new.storage_path, new.project_id, false) then
      raise exception 'file_not_in_project_folder';
    end if;
  end if;
  return new;
end;
$$;
revoke all on function private.require_project_files() from public, anon, authenticated;

drop trigger if exists require_project_files on public.projects;
create trigger require_project_files before insert or update of cover_image_path on public.projects
  for each row execute function private.require_project_files();
drop trigger if exists require_project_files on public.reward_tiers;
create trigger require_project_files before insert or update of image_paths, project_id on public.reward_tiers
  for each row execute function private.require_project_files();
drop trigger if exists require_project_files on public.project_documents;
create trigger require_project_files before insert or update of storage_path, project_id on public.project_documents
  for each row execute function private.require_project_files();

-- 3. First-campaign limit: one check, one owner at a time --------------------------

-- Held until the donation commits: a second donation to any of the same owner's campaigns waits.
create or replace function private.lock_owner_campaigns(p_project_id uuid)
returns void
language sql security definer set search_path = ''
as $$
  select pg_advisory_xact_lock(hashtextextended('fundy.owner_campaigns:' || p.owner_id::text, 0))
  from public.projects p where p.id = p_project_id;
$$;
revoke all on function private.lock_owner_campaigns(uuid) from public, anon, authenticated;

create or replace function private.check_first_campaign_limit(p_project_id uuid, p_amount bigint)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_owner uuid;
  v_type  public.organizer_type;
begin
  select owner_id, organizer_type into v_owner, v_type from public.projects where id = p_project_id;
  if v_type is distinct from 'individual' then
    return;
  end if;
  if exists (select 1 from public.projects
             where owner_id = v_owner and id <> p_project_id and status = 'completed') then
    return;
  end if;
  if p_amount + (select coalesce(sum(raised_amount), 0) from public.projects
                 where owner_id = v_owner and status in ('active', 'funded')) >
     coalesce((select value::bigint from private.settings where key = 'individual_first_cap'), 50000000) then
    raise exception 'campaign_limit_reached';
  end if;
end;
$$;
revoke all on function private.check_first_campaign_limit(uuid, bigint) from public, anon, authenticated;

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

  perform private.lock_owner_campaigns(p_project_id);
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
  perform private.check_first_campaign_limit(p_project_id, v_total);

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

  perform private.lock_owner_campaigns(p_project_id);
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
  perform private.check_first_campaign_limit(p_project_id, p_amount);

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

-- 4. Rate limits count one request at a time ---------------------------------------

create or replace function private.over_limit(p_kind text, p_key uuid, p_max integer, p_window interval)
returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  -- Held until the request commits, so the next one for the same person and kind counts this one.
  perform pg_advisory_xact_lock(hashtextextended('fundy.rate:' || p_kind || ':' || p_key::text, 0));
  delete from private.rate_events
  where kind = p_kind and key = p_key and created_at < now() - interval '1 day';
  if (select count(*) from private.rate_events
      where kind = p_kind and key = p_key and created_at > now() - p_window) >= p_max then
    return true;
  end if;
  insert into private.rate_events (kind, key) values (p_kind, p_key);
  return false;
end;
$$;
revoke all on function private.over_limit(text, uuid, integer, interval) from public, anon, authenticated;

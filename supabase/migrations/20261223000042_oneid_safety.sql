-- Security audit, batch 6: OneID safety (before OneID is switched on).
--
-- Before, the oneid edge function saved whatever identity OneID returned straight into
-- the account named in the signed state. Someone could start the check on their own
-- account and send the OneID link to a victim: the victim's personal number, passport
-- number and birth date then landed in the attacker's account. A confirmed identity
-- could also be replaced at any time, and one person could verify many accounts.
--
-- Now:
-- 1. The edge function only parks the OneID result for 15 minutes under a random token.
--    The website saves it with oneid_confirm(), which works only for the signed-in
--    account that started the check. The link someone else opens can't be saved.
-- 2. One personal number (PINFL) can confirm only one account.
-- 3. A confirmed identity can't be swapped for another person's: a different personal
--    number is refused, and so is replacing a video-call check once a project is past
--    review. An admin can remove a confirmation with a reason; every change is audited.

-- 1. Results waiting for the founder to save them ----------------------------------

create table if not exists private.oneid_pending (
  token            text primary key,
  user_id          uuid not null references public.profiles (id) on delete cascade,
  full_name        text,
  pinfl            text not null check (pinfl ~ '^[0-9]{14}$'),
  passport_number  text,
  birth_date       date,
  company_tin      text,
  company_name     text,
  created_at       timestamptz not null default now()
);
alter table private.oneid_pending enable row level security;
revoke all on private.oneid_pending from public, anon, authenticated;

-- Called by the oneid edge function (service role only) after OneID answers.
create or replace function public.oneid_stage(
  p_user_id uuid, p_full_name text, p_pinfl text, p_passport_number text,
  p_birth_date date, p_company_tin text, p_company_name text)
returns text
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_token text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  delete from private.oneid_pending where user_id = p_user_id or created_at < now() - interval '15 minutes';
  insert into private.oneid_pending
    (token, user_id, full_name, pinfl, passport_number, birth_date, company_tin, company_name)
  values (v_token, p_user_id, left(p_full_name, 200), p_pinfl, left(p_passport_number, 20), p_birth_date,
          case when p_company_tin ~ '^[0-9]{9}$' then p_company_tin end, left(p_company_name, 300));
  return v_token;
end;
$$;
revoke all on function public.oneid_stage(uuid, text, text, text, date, text, text) from public, anon, authenticated;
grant execute on function public.oneid_stage(uuid, text, text, text, date, text, text) to service_role;

-- The signed-in founder saves the result (the website calls this on the way back).
create or replace function public.oneid_confirm(p_token text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_new private.oneid_pending;
  v_old public.founder_identities;
begin
  if v_user is null then raise exception 'not_signed_in' using errcode = '28000'; end if;
  if private.is_blocked(v_user) then raise exception 'account_blocked' using errcode = '42501'; end if;

  delete from private.oneid_pending
  where token = p_token and created_at > now() - interval '15 minutes'
  returning * into v_new;
  if v_new.token is null then raise exception 'oneid_expired'; end if;
  -- Only the account that started the check can save it.
  if v_new.user_id <> v_user then raise exception 'oneid_other_account' using errcode = '42501'; end if;

  if exists (select 1 from public.founder_identities where pinfl = v_new.pinfl and user_id <> v_user) then
    raise exception 'identity_in_use';
  end if;

  select * into v_old from public.founder_identities where user_id = v_user;
  if v_old.user_id is not null then
    if v_old.pinfl is not null and v_old.pinfl <> v_new.pinfl then
      raise exception 'identity_already_confirmed';
    end if;
    -- A video call checked someone's face: once a project is past review, only an
    -- admin can clear it before a different check replaces it.
    if v_old.method = 'video_call' and exists (
      select 1 from public.projects
      where owner_id = v_user and status not in ('draft', 'pending_review', 'changes_requested', 'rejected')
    ) then
      raise exception 'identity_already_confirmed';
    end if;
  end if;

  insert into public.founder_identities
    (user_id, method, full_name, pinfl, passport_number, birth_date, company_tin, company_name,
     note, verified_at, verified_by)
  values (v_user, 'oneid', v_new.full_name, v_new.pinfl, v_new.passport_number, v_new.birth_date,
          v_new.company_tin, v_new.company_name, null, now(), null)
  on conflict (user_id) do update set
    method = 'oneid', full_name = excluded.full_name, pinfl = excluded.pinfl,
    passport_number = excluded.passport_number, birth_date = excluded.birth_date,
    company_tin = excluded.company_tin, company_name = excluded.company_name,
    note = null, verified_at = now(), verified_by = null;

  perform private.audit('identity.confirm', 'user', v_user::text,
    jsonb_build_object('method', 'oneid', 'replaced', v_old.method));
end;
$$;
revoke all on function public.oneid_confirm(text) from public, anon;
grant execute on function public.oneid_confirm(text) to authenticated;

-- 2. One personal number, one account -------------------------------------------

create unique index if not exists founder_identities_pinfl_key
  on public.founder_identities (pinfl) where pinfl is not null;

-- The edge function no longer writes identities directly.
revoke insert, update, delete on public.founder_identities from service_role;

-- 3. An admin removes any confirmation, with a reason ---------------------------

create or replace function public.admin_revoke_identity(p_user_id uuid, p_reason text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_method public.identity_method;
begin
  perform private.require_admin();
  if char_length(trim(coalesce(p_reason, ''))) < 3 then
    raise exception 'review_note_required';
  end if;
  delete from public.founder_identities where user_id = p_user_id returning method into v_method;
  if v_method is not null then
    perform private.audit('identity.revoke', 'user', p_user_id::text,
      jsonb_build_object('method', v_method, 'reason', left(trim(p_reason), 500)));
  end if;
end;
$$;
revoke all on function public.admin_revoke_identity(uuid, text) from public, anon;
grant execute on function public.admin_revoke_identity(uuid, text) to authenticated;

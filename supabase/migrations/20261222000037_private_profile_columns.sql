-- Security audit, batch 1: finish the private-profiles change (migration 36).
--
-- 1. Profiles: migration 36 limited which rows others can read, but not which columns.
--    Anyone could still read the admin role, blocked flag, region, language and
--    onboarding state of every public person. Now the API serves only the columns
--    the site shows about other people: id, name, photo and city (city is shown
--    next to comments). Everything else is read through my_profile() (yourself)
--    or the admin_* functions.
-- 2. Founder details: readable only for founders with a public project. Before,
--    writing a visible comment was enough.

-- 1. Profile columns ----------------------------------------------------------

revoke select on public.profiles from anon, authenticated;
grant select (id, full_name, avatar_path, city) on public.profiles to anon, authenticated;

-- Your own full profile (role, language, onboarding...).
create or replace function public.my_profile()
returns setof public.profiles
language sql stable security definer set search_path = ''
as $$
  select * from public.profiles where id = auth.uid();
$$;

revoke all on function public.my_profile() from public, anon;
grant execute on function public.my_profile() to authenticated;

-- Admins: name, role and blocked flag of the people in a list (reports page).
create or replace function public.admin_people(p_ids uuid[])
returns table (id uuid, full_name text, is_blocked boolean, role public.app_role)
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return query
  select p.id, p.full_name, p.is_blocked, p.role
  from public.profiles p
  where p.id = any (p_ids);
end;
$$;

revoke all on function public.admin_people(uuid[]) from public, anon;
grant execute on function public.admin_people(uuid[]) to authenticated;

-- 2. Founder details ----------------------------------------------------------

create or replace function private.can_view_founder(p_user_id uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_user_id = auth.uid()
    or private.is_admin()
    or exists (select 1 from public.projects p
               where p.owner_id = p_user_id and private.is_public_status(p.status));
$$;

revoke all on function private.can_view_founder(uuid) from public;
grant execute on function private.can_view_founder(uuid) to anon, authenticated;

drop policy if exists "read public or own founder profiles" on public.founder_profiles;
create policy "read public or own founder profiles" on public.founder_profiles
  for select using (private.can_view_founder(user_id));

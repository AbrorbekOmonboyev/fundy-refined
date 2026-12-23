-- Owner's decision 2026-12-21: member profiles are no longer readable by anyone.
-- Before, "anyone reads profiles" let anyone, even logged out, list every member's
-- name, city, region, language, role and blocked flag (founder details too).
-- Now a profile is readable by the person, admins, and otherwise only where the
-- person already appears publicly: owner of a public project, or author of a
-- visible comment or update. recent_backers() keeps working (security definer).
-- Already applied to the live database on 2026-12-21; safe to run again.

create or replace function private.can_view_profile(p_user_id uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_user_id = auth.uid()
    or private.is_admin()
    or exists (select 1 from public.projects p
               where p.owner_id = p_user_id and private.is_public_status(p.status))
    or exists (select 1 from public.comments c
               where c.author_id = p_user_id and not c.is_hidden and private.can_view_project(c.project_id))
    or exists (select 1 from public.project_updates u
               where u.author_id = p_user_id and not u.is_hidden and private.can_view_project(u.project_id));
$$;

revoke all on function private.can_view_profile(uuid) from public;
grant execute on function private.can_view_profile(uuid) to anon, authenticated;

drop policy if exists "anyone reads profiles" on public.profiles;
drop policy if exists "read public or own profiles" on public.profiles;
create policy "read public or own profiles" on public.profiles
  for select using (private.can_view_profile(id));

drop policy if exists "anyone reads founder profiles" on public.founder_profiles;
drop policy if exists "read public or own founder profiles" on public.founder_profiles;
create policy "read public or own founder profiles" on public.founder_profiles
  for select using (private.can_view_profile(user_id));

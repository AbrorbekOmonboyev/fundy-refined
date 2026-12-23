-- Security audit, batch 8: smaller leaks and clean-up.
--
--   W38  Deleting an account left the profile photo public. The website now removes the
--        photo through the Storage API first; my_account_deletion_check() tells it whether
--        the deletion will be allowed, so nothing is removed for an account that stays.
--   W18  The admin audit log lost the actor when an account was deleted. Each entry now
--        keeps the actor's name and email, and a current admin can't delete their account.
--   W39  is_backer() answered for any made-up comment; it now needs a real comment.
--   W12  Stage-report receipts were public as soon as they were uploaded. New receipts go to
--        a private bucket that the founder and admins can read, and everyone only once the
--        stage report is approved.
--   W14  Feedback "page" values can't contain control characters (a hidden tab or newline
--        could turn the admin's "open page" link into a link to another site).
--   W33  Image paths must be Fundy files: a storage path or one of the site's /images/ files,
--        never a link to another server.
--   W22  A report keeps a copy of what was reported, and an edit after the report reopens it.

-- 1. Account deletion and the audit log (W38, W18) --------------------------------

alter table public.audit_log add column if not exists actor_label text;

update public.audit_log a
set actor_label = concat_ws(' · ', nullif(p.full_name, ''), u.email)
from public.profiles p
left join auth.users u on u.id = p.id
where p.id = a.actor_id and a.actor_label is null;

create or replace function private.audit(p_action text, p_target_type text, p_target_id text, p_details jsonb default '{}')
returns void
language sql security definer set search_path = ''
as $$
  insert into public.audit_log (actor_id, actor_label, action, target_type, target_id, details)
  values (
    auth.uid(),
    (select concat_ws(' · ', nullif(p.full_name, ''), u.email)
     from auth.users u left join public.profiles p on p.id = u.id
     where u.id = auth.uid()),
    p_action, p_target_type, p_target_id, p_details
  );
$$;

-- Why an account can't be deleted yet, or null when it can.
create or replace function private.account_delete_blocker(p_user uuid)
returns text
language sql stable security definer set search_path = ''
as $$
  select case
    when exists (select 1 from public.contributions where backer_id = p_user)
      or exists (select 1 from public.projects where owner_id = p_user) then 'account_has_activity'
    when exists (select 1 from public.profiles where id = p_user and role = 'admin') then 'account_is_admin'
  end;
$$;
revoke all on function private.account_delete_blocker(uuid) from public, anon, authenticated;

create or replace function public.my_account_deletion_check()
returns text
language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  return private.account_delete_blocker(auth.uid());
end;
$$;
revoke all on function public.my_account_deletion_check() from public, anon;
grant execute on function public.my_account_deletion_check() to authenticated;

create or replace function public.delete_my_account()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_user    uuid := auth.uid();
  v_blocker text;
begin
  if v_user is null then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  v_blocker := private.account_delete_blocker(v_user);
  if v_blocker is not null then
    raise exception '%', v_blocker;
  end if;

  delete from auth.users where id = v_user;
end;
$$;
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- 2. "Backer" badge only for real comments (W39) ----------------------------------

create or replace function public.is_backer(c public.comments)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.comments k
    join public.contributions x on x.project_id = k.project_id and x.backer_id = k.author_id
    where k.id = c.id and k.project_id = c.project_id and k.author_id = c.author_id
      and x.status = 'confirmed' and not x.is_anonymous
  );
$$;

-- 3. Private receipts (W12) ----------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('milestone-receipts', 'milestone-receipts', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

-- A receipt is public once the stage report that lists it is approved.
create or replace function private.receipt_is_public(p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.milestones m
    join public.projects p on p.id = m.project_id
    where m.status = 'approved' and p_name = any (m.receipt_paths)
      and p.owner_id::text = (storage.foldername(p_name))[1]
      and private.is_public_status(p.status)
  );
$$;
revoke all on function private.receipt_is_public(text) from public;
grant execute on function private.receipt_is_public(text) to anon, authenticated;

drop policy if exists "upload own receipts" on storage.objects;
create policy "upload own receipts" on storage.objects for insert to authenticated with check (
  bucket_id = 'milestone-receipts'
  and (storage.foldername(name))[1] = auth.uid()::text
  and not private.is_blocked(auth.uid())
);
drop policy if exists "read receipts" on storage.objects;
create policy "read receipts" on storage.objects for select using (
  bucket_id = 'milestone-receipts'
  and ((storage.foldername(name))[1] = auth.uid()::text or private.is_admin() or private.receipt_is_public(name))
);
drop policy if exists "delete own receipts" on storage.objects;
create policy "delete own receipts" on storage.objects for delete to authenticated using (
  bucket_id = 'milestone-receipts'
  and (storage.foldername(name))[1] = auth.uid()::text
  and private.can_remove_file(bucket_id, name)
  and not private.is_blocked(auth.uid())
);

-- Receipts listed in a submitted report stay put, like other reviewed files.
create or replace function private.can_remove_file(p_bucket text, p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  -- Only the file owner's own projects count, so nobody can lock someone else's file.
  with owned as (
    select p.* from public.projects p
    where p.owner_id::text = (storage.foldername(p_name))[1]
  )
  select p_bucket not in ('project-images', 'project-documents', 'milestone-receipts')
    or not (
      exists (select 1 from owned p
              where p.status not in ('draft', 'changes_requested')
                and (p.cover_image_path = p_name or p.id::text = (storage.foldername(p_name))[2]))
      or exists (select 1 from public.reward_tiers r join owned p on p.id = r.project_id
                 where p.status not in ('draft', 'changes_requested') and p_name = any (r.image_paths))
      or exists (select 1 from public.project_documents d join owned p on p.id = d.project_id
                 where p.status not in ('draft', 'changes_requested') and d.storage_path = p_name)
      or exists (select 1 from public.milestones m join owned p on p.id = m.project_id
                 where m.status <> 'pending' and p_name = any (m.receipt_paths))
    );
$$;

-- 4. Feedback pages and image paths stay on Fundy (W14, W33) ------------------------
-- NOT VALID: new and changed rows are checked; the rows already there were checked by hand.

create or replace function private.is_fundy_file(p_path text)
returns boolean
language sql immutable set search_path = ''
as $$
  select p_path is null
    or (p_path !~ '[[:cntrl:]]'
        and (p_path like '/images/%' or p_path !~ '^(/|\\|[A-Za-z][A-Za-z0-9+.-]*:)'));
$$;
create or replace function private.are_fundy_files(p_paths text[])
returns boolean
language sql immutable set search_path = ''
as $$
  select coalesce(bool_and(private.is_fundy_file(x)), true) from unnest(coalesce(p_paths, '{}')) x;
$$;
grant execute on function private.is_fundy_file(text), private.are_fundy_files(text[]) to anon, authenticated;

alter table public.profiles drop constraint if exists profiles_avatar_is_fundy_file;
alter table public.profiles add constraint profiles_avatar_is_fundy_file
  check (private.is_fundy_file(avatar_path)) not valid;
alter table public.projects drop constraint if exists projects_cover_is_fundy_file;
alter table public.projects add constraint projects_cover_is_fundy_file
  check (private.is_fundy_file(cover_image_path)) not valid;
alter table public.reward_tiers drop constraint if exists reward_tiers_images_are_fundy_files;
alter table public.reward_tiers add constraint reward_tiers_images_are_fundy_files
  check (private.are_fundy_files(image_paths)) not valid;
alter table public.page_feedback drop constraint if exists page_feedback_page_plain;
alter table public.page_feedback add constraint page_feedback_page_plain
  check (page !~ '[[:cntrl:]]') not valid;

-- 5. Reports keep what was reported, and an edit reopens them (W22) ---------------

alter table public.reports add column if not exists reported_text text;

create or replace function private.snapshot_report()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  -- Only text the reporter can see themselves: the copy is readable in their own report.
  new.reported_text := left(case new.target_type
    when 'comment' then (select body from public.comments
                         where id = new.target_id and not is_hidden and private.can_view_project(project_id))
    when 'update' then (select title || E'\n\n' || body from public.project_updates
                        where id = new.target_id and not is_hidden and private.can_view_project(project_id))
    when 'project' then (select concat_ws(E'\n', t.title, t.tagline)
                         from public.projects p
                         join public.project_translations t on t.project_id = p.id and t.language = p.original_language
                         where p.id = new.target_id and private.can_view_project(p.id))
    when 'user' then (select full_name from public.profiles
                      where id = new.target_id and private.can_view_profile(new.target_id))
  end, 20000);
  return new;
end;
$$;
drop trigger if exists snapshot_report on public.reports;
create trigger snapshot_report before insert on public.reports
  for each row execute function private.snapshot_report();

create or replace function private.reopen_reports_on_edit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_target public.report_target;
  v_changed boolean;
begin
  -- Two branches: a comment has no title column.
  if tg_table_name = 'comments' then
    v_target := 'comment';
    v_changed := new.body is distinct from old.body;
  else
    v_target := 'update';
    v_changed := (to_jsonb(new) ->> 'title') is distinct from (to_jsonb(old) ->> 'title')
                 or new.body is distinct from old.body;
  end if;
  if v_changed then
    -- One open report per person: reopen each reporter's latest closed one, unless they
    -- already have an open report on it.
    update public.reports
    set status = 'open', resolved_by = null, resolved_at = null
    where id in (
      select distinct on (c.reporter_id) c.id
      from public.reports c
      where c.target_type = v_target and c.target_id = new.id and c.status <> 'open'
        and not exists (select 1 from public.reports o
                        where o.reporter_id = c.reporter_id and o.target_type = v_target
                          and o.target_id = new.id and o.status = 'open')
      order by c.reporter_id, c.created_at desc
    );
  end if;
  return new;
end;
$$;
drop trigger if exists reopen_reports_on_edit on public.comments;
create trigger reopen_reports_on_edit after update of body on public.comments
  for each row execute function private.reopen_reports_on_edit();
drop trigger if exists reopen_reports_on_edit on public.project_updates;
create trigger reopen_reports_on_edit after update of title, body on public.project_updates
  for each row execute function private.reopen_reports_on_edit();

-- Security audit, batch 3: a blocked user really is blocked.
--
-- Before, blocking only stopped new projects, comments and donations. A blocked user
-- could still edit or delete their updates and comments, change their name, bio and
-- photo, like, follow, withdraw a submission, and submit stage reports for payout.
-- Admins could approve a blocked founder's project or payout without noticing, and
-- a blocked founder's live campaign kept taking donations.

-- 1. Rules on tables ---------------------------------------------------------

drop policy if exists "edit own profile" on public.profiles;
create policy "edit own profile" on public.profiles for update
  using (id = auth.uid() and not private.is_blocked(auth.uid())) with check (id = auth.uid());

drop policy if exists "edit own founder profile" on public.founder_profiles;
create policy "edit own founder profile" on public.founder_profiles for update
  using (user_id = auth.uid() and not private.is_blocked(auth.uid())) with check (user_id = auth.uid());

drop policy if exists "author edits update" on public.project_updates;
create policy "author edits update" on public.project_updates for update
  using (author_id = auth.uid() and not private.is_blocked(auth.uid())) with check (author_id = auth.uid());

drop policy if exists "author deletes update" on public.project_updates;
create policy "author deletes update" on public.project_updates for delete
  using (author_id = auth.uid() and not private.is_blocked(auth.uid()));

drop policy if exists "delete own comment" on public.comments;
create policy "delete own comment" on public.comments for delete
  using (author_id = auth.uid() and not private.is_blocked(auth.uid()));

drop policy if exists "like as yourself" on public.update_likes;
create policy "like as yourself" on public.update_likes for insert
  with check (user_id = auth.uid() and not private.is_blocked(auth.uid()));

drop policy if exists "follow visible project" on public.follows;
create policy "follow visible project" on public.follows for insert
  with check (user_id = auth.uid() and private.can_view_project(project_id) and not private.is_blocked(auth.uid()));

-- 2. Files -------------------------------------------------------------------

drop policy if exists "upload own images" on storage.objects;
create policy "upload own images" on storage.objects for insert to authenticated with check (
  bucket_id in ('project-images', 'avatars')
  and (storage.foldername(name))[1] = auth.uid()::text
  and not private.is_blocked(auth.uid())
);

drop policy if exists "replace own avatars" on storage.objects;
create policy "replace own avatars" on storage.objects for update to authenticated using (
  bucket_id = 'avatars'
  and (storage.foldername(name))[1] = auth.uid()::text
  and not private.is_blocked(auth.uid())
);

drop policy if exists "delete own images" on storage.objects;
create policy "delete own images" on storage.objects for delete to authenticated using (
  bucket_id in ('project-images', 'avatars')
  and (storage.foldername(name))[1] = auth.uid()::text
  and private.can_remove_file(bucket_id, name)
  and not private.is_blocked(auth.uid())
);

drop policy if exists "upload own documents" on storage.objects;
create policy "upload own documents" on storage.objects for insert to authenticated with check (
  bucket_id = 'project-documents'
  and (storage.foldername(name))[1] = auth.uid()::text
  and not private.is_blocked(auth.uid())
);

drop policy if exists "delete own documents" on storage.objects;
create policy "delete own documents" on storage.objects for delete to authenticated using (
  bucket_id = 'project-documents'
  and (storage.foldername(name))[1] = auth.uid()::text
  and private.can_remove_file(bucket_id, name)
  and not private.is_blocked(auth.uid())
);

-- 3. Projects, payouts and donations ------------------------------------------
-- Checked in triggers, so every path is covered: the website's functions, the
-- scheduled jobs and anything added later.

-- No approving a blocked founder's project, and a blocked founder can't withdraw it.
create or replace function private.block_check_project()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if old.status = 'pending_review' and new.status in ('active', 'draft')
     and private.is_blocked(new.owner_id) then
    if new.status = 'draft' then
      raise exception 'account_blocked' using errcode = '42501';
    end if;
    raise exception 'owner_blocked';
  end if;
  return new;
end;
$$;

drop trigger if exists block_check_project on public.projects;
create trigger block_check_project before update of status on public.projects
  for each row execute function private.block_check_project();

-- No stage reports from a blocked founder, and no payouts to one.
create or replace function private.block_check_milestone()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_owner uuid;
begin
  if new.status is distinct from old.status and new.status in ('submitted', 'approved') then
    select owner_id into v_owner from public.projects where id = new.project_id;
    if private.is_blocked(v_owner) then
      if new.status = 'submitted' then
        raise exception 'account_blocked' using errcode = '42501';
      end if;
      raise exception 'owner_blocked';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists block_check_milestone on public.milestones;
create trigger block_check_milestone before update of status on public.milestones
  for each row execute function private.block_check_milestone();

-- A blocked founder's campaign takes no new donations.
create or replace function private.block_check_contribution()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if private.is_blocked((select owner_id from public.projects where id = new.project_id)) then
    raise exception 'project_not_accepting_contributions';
  end if;
  return new;
end;
$$;

drop trigger if exists block_check_contribution on public.contributions;
create trigger block_check_contribution before insert on public.contributions
  for each row execute function private.block_check_contribution();

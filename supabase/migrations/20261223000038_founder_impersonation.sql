-- Security audit, batch 2: stop people from passing themselves off as a founder.
--
-- 1. Comment replies: only the project's owner may reply. The page labels every reply
--    "(founder)" and the reply notification says "The founder replied", but anyone
--    could reply before.
-- 2. Verified badges: a founder who changes their name, organization or registration
--    number loses the verified badge until an admin checks again. The fund badge on
--    their projects is cleared on the same changes (before: registration number only).
-- 3. Files: approved cover images, reward photos and review documents can't be
--    replaced or deleted once the project has left draft, and receipt photos can't be
--    replaced or deleted once their stage report is submitted. Uploads always use new
--    file names, so nothing in the site needs to overwrite a file.

-- 1. Owner-only replies ------------------------------------------------------

create or replace function private.check_comment_parent()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.parent_id is not null and not exists (
    select 1 from public.comments c
    where c.id = new.parent_id and c.project_id = new.project_id and c.parent_id is null
  ) then
    raise exception 'invalid_reply_parent';
  end if;
  if new.parent_id is not null and not exists (
    select 1 from public.projects p where p.id = new.project_id and p.owner_id = new.author_id
  ) then
    raise exception 'only_owner_can_reply';
  end if;
  return new;
end;
$$;

-- 2. Verified badges ---------------------------------------------------------

create or replace function private.reset_founder_verification()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if not private.is_admin()
     and (new.display_name is distinct from old.display_name
          or new.organization is distinct from old.organization
          or new.registration_number is distinct from old.registration_number) then
    new.is_verified := false;
    new.verified_at := null;
    new.verified_by := null;
  end if;
  return new;
end;
$$;

drop trigger if exists reset_founder_verification on public.founder_profiles;
create trigger reset_founder_verification before update on public.founder_profiles
  for each row execute function private.reset_founder_verification();

create or replace function private.clear_fund_verification()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.registration_number is distinct from old.registration_number
     or new.organization is distinct from old.organization
     or new.display_name is distinct from old.display_name then
    update public.projects set fund_verified_at = null, fund_registration_number = null
    where owner_id = new.user_id and fund_verified_at is not null;
  end if;
  return new;
end;
$$;

drop trigger if exists clear_fund_verification on public.founder_profiles;
create trigger clear_fund_verification
  after update of registration_number, organization, display_name on public.founder_profiles
  for each row execute function private.clear_fund_verification();

-- 3. Files -------------------------------------------------------------------

-- May the owner of this file still remove it? Not when anything submitted points to it:
--   the cover, a reward photo or a review document of a project that has left draft,
--   or a receipt of a stage report that has been submitted;
-- and not when it sits in the folder of a project that has left draft.
-- Profile pictures and unused files: yes.
create or replace function private.can_remove_file(p_bucket text, p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  -- Only the file owner's own projects count, so nobody can lock someone else's file.
  with owned as (
    select p.* from public.projects p
    where p.owner_id::text = (storage.foldername(p_name))[1]
  )
  select p_bucket not in ('project-images', 'project-documents')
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

revoke all on function private.can_remove_file(text, text) from public;
grant execute on function private.can_remove_file(text, text) to authenticated;

-- Nothing in the site overwrites a file; only profile pictures keep the old rule.
drop policy if exists "replace own images" on storage.objects;
create policy "replace own avatars" on storage.objects for update to authenticated using (
  bucket_id = 'avatars'
  and (storage.foldername(name))[1] = auth.uid()::text
);

drop policy if exists "delete own images" on storage.objects;
create policy "delete own images" on storage.objects for delete to authenticated using (
  bucket_id in ('project-images', 'avatars')
  and (storage.foldername(name))[1] = auth.uid()::text
  and private.can_remove_file(bucket_id, name)
);

drop policy if exists "delete own documents" on storage.objects;
create policy "delete own documents" on storage.objects for delete to authenticated using (
  bucket_id = 'project-documents'
  and (storage.foldername(name))[1] = auth.uid()::text
  and private.can_remove_file(bucket_id, name)
);

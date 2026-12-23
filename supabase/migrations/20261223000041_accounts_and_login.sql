-- Security audit, batch 5: accounts and login (database part).
--
-- 1. A Telegram chat that is already linked to one account can't be moved to another
--    account just by pressing Start on someone else's link.
-- 2. Changing the password or email disconnects Telegram, so a chat someone linked
--    with a stolen session stops working once the owner secures the account.
-- 3. When an admin is demoted or blocked, the admin alerts in their inbox (new users'
--    names and emails, feedback, reports, the review queue) are removed.
-- 4. When an account is deleted, the "new user" alerts naming it are removed too.

-- 1. Telegram: don't move a linked chat to another account ------------------------

create or replace function public.telegram_link_chat(p_code text, p_chat_id bigint)
returns boolean
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_user uuid;
begin
  select user_id into v_user from private.telegram_link_codes
  where code = p_code and created_at > now() - interval '1 day';
  if v_user is null then return false; end if;
  -- The chat belongs to another account: it must be disconnected there first.
  if exists (select 1 from private.telegram_chats where chat_id = p_chat_id and user_id <> v_user) then
    return false;
  end if;
  delete from private.telegram_link_codes where code = p_code;
  insert into private.telegram_chats (user_id, chat_id) values (v_user, p_chat_id)
  on conflict (user_id) do update set chat_id = excluded.chat_id, linked_at = now();
  return true;
end;
$$;

-- 2. New password or email: disconnect Telegram -----------------------------------

create or replace function private.unlink_telegram_on_credential_change()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.encrypted_password is distinct from old.encrypted_password
     or new.email is distinct from old.email then
    delete from private.telegram_chats where user_id = new.id;
    delete from private.telegram_link_codes where user_id = new.id;
  end if;
  return null;
end;
$$;

drop trigger if exists unlink_telegram_on_credential_change on auth.users;
create trigger unlink_telegram_on_credential_change
  after update of encrypted_password, email on auth.users
  for each row execute function private.unlink_telegram_on_credential_change();

-- 3. Former admins lose the admin alerts ------------------------------------------

create or replace function private.revoke_admin_notifications()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if (old.role = 'admin' and new.role is distinct from 'admin')
     or (new.is_blocked and not old.is_blocked) then
    delete from public.notifications
    where user_id = new.id
      and type::text in ('user_signed_up', 'page_feedback', 'contact_message',
                         'content_reported', 'project_submitted', 'milestone_submitted');
  end if;
  return null;
end;
$$;

drop trigger if exists revoke_admin_notifications on public.profiles;
create trigger revoke_admin_notifications
  after update of role, is_blocked on public.profiles
  for each row execute function private.revoke_admin_notifications();

-- 4. Deleted accounts: remove the "new user" alerts that name them -----------------

create or replace function private.forget_signup_alerts()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.notifications
  where type = 'user_signed_up' and data ->> 'user_id' = old.id::text;
  return null;
end;
$$;

drop trigger if exists forget_signup_alerts on public.profiles;
create trigger forget_signup_alerts
  after delete on public.profiles
  for each row execute function private.forget_signup_alerts();

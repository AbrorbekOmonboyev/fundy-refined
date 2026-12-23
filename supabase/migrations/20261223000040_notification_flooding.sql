-- Security audit, batch 4: stop notification flooding.
--
-- Before, one account could send thousands of comments, reports, project updates or
-- submit/withdraw loops in one go. Each one notified someone (the owner, every admin,
-- every backer), and the Telegram bot sent them strictly oldest-first, 50 a minute,
-- so one flood delayed everyone else's Telegram messages until they expired.

-- 1. Limits per person -------------------------------------------------------

-- Comments: at most 10 per 10 minutes per person.
create or replace function private.limit_comments()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if (select count(*) from public.comments
      where author_id = new.author_id and created_at > now() - interval '10 minutes') >= 10 then
    raise exception 'too_many_messages';
  end if;
  return new;
end;
$$;

drop trigger if exists limit_comments on public.comments;
create trigger limit_comments before insert on public.comments
  for each row execute function private.limit_comments();

-- Reports: at most 10 per hour per person, and only about something that exists.
create or replace function private.limit_reports()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_exists boolean;
begin
  if (select count(*) from public.reports
      where reporter_id = new.reporter_id and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too_many_messages';
  end if;
  v_exists := case new.target_type
    when 'project' then exists (select 1 from public.projects where id = new.target_id)
    when 'comment' then exists (select 1 from public.comments where id = new.target_id)
    when 'update'  then exists (select 1 from public.project_updates where id = new.target_id)
    when 'user'    then exists (select 1 from public.profiles where id = new.target_id)
    else false
  end;
  if not v_exists then
    raise exception 'report_target_not_found';
  end if;
  return new;
end;
$$;

drop trigger if exists limit_reports on public.reports;
create trigger limit_reports before insert on public.reports
  for each row execute function private.limit_reports();

-- Project updates: at most 5 per project per day.
create or replace function private.limit_project_updates()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if (select count(*) from public.project_updates
      where project_id = new.project_id and created_at > now() - interval '1 day') >= 5 then
    raise exception 'too_many_messages';
  end if;
  return new;
end;
$$;

drop trigger if exists limit_project_updates on public.project_updates;
create trigger limit_project_updates before insert on public.project_updates
  for each row execute function private.limit_project_updates();

-- Contact form: compare the email the way it is stored, limit signed-in senders by
-- account, and cap guest messages at 60 an hour in total (like page feedback).
create or replace function private.before_contact_message()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  new.email := lower(trim(new.email));
  new.name := trim(new.name);
  if (select count(*) from public.contact_messages
      where email = new.email and created_at > now() - interval '1 hour') >= 5 then
    raise exception 'too_many_messages';
  end if;
  if new.user_id is not null then
    if (select count(*) from public.contact_messages
        where user_id = new.user_id and created_at > now() - interval '1 hour') >= 5 then
      raise exception 'too_many_messages';
    end if;
  elsif (select count(*) from public.contact_messages
         where user_id is null and created_at > now() - interval '1 hour') >= 60 then
    raise exception 'too_many_messages';
  end if;
  return new;
end;
$$;

-- 2. A cap on what one person receives -----------------------------------------
-- For the kinds of notification that someone else can cause cheaply, a person gets
-- at most 30 of one kind per hour, and an admin hears about the same submitted
-- project at most once an hour. Extra ones are dropped quietly: the comment, report
-- or message itself is still saved.

create or replace function private.cap_notifications()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.type::text not in ('new_comment', 'comment_reply', 'new_update', 'project_submitted',
                            'content_reported', 'contact_message', 'page_feedback', 'user_signed_up') then
    return new;
  end if;
  if new.type = 'project_submitted' and exists (
    select 1 from public.notifications
    where user_id = new.user_id and type = 'project_submitted'
      and data = new.data
      and created_at > now() - interval '1 hour'
  ) then
    return null;
  end if;
  if (select count(*) from public.notifications
      where user_id = new.user_id and type = new.type and created_at > now() - interval '1 hour') >= 30 then
    return null;
  end if;
  return new;
end;
$$;

drop trigger if exists cap_notifications on public.notifications;
create trigger cap_notifications before insert on public.notifications
  for each row execute function private.cap_notifications();

create index if not exists notifications_user_type_recent_idx
  on public.notifications (user_id, type, created_at desc);

-- 3. Telegram sends fairly ------------------------------------------------------
-- At most 3 messages per chat in each run, oldest first, so one flooded chat can't
-- hold up everyone else.

create or replace function public.telegram_pending(p_limit integer default 50)
returns table (id uuid, chat_id bigint, type public.notification_type, data jsonb, language text, project_slug text, project_title text)
language sql stable security definer set search_path = ''
as $$
  with pending as (
    select n.id, n.user_id, n.type, n.data, n.created_at, c.chat_id,
           row_number() over (partition by c.chat_id order by n.created_at) as rn
    from public.notifications n
    join private.telegram_chats c on c.user_id = n.user_id
    where n.telegram_sent_at is null and n.created_at > now() - interval '1 day'
  )
  select q.id, q.chat_id, q.type, q.data, pr.preferred_language::text,
         p.slug,
         coalesce(
           (select t.title from public.project_translations t where t.project_id = p.id and t.language = pr.preferred_language),
           (select t.title from public.project_translations t where t.project_id = p.id and t.language = p.original_language)
         )
  from pending q
  join public.profiles pr on pr.id = q.user_id
  left join public.projects p on p.id = (q.data ->> 'project_id')::uuid
  where q.rn <= 3
  order by q.created_at
  limit least(greatest(coalesce(p_limit, 50), 1), 200);
$$;

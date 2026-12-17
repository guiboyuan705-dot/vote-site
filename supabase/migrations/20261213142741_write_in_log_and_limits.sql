create table if not exists private.write_in_log (
  id bigint generated always as identity primary key,
  poll_id uuid not null references public.polls (id) on delete cascade,
  option_id uuid not null references public.options (id) on delete cascade,
  voter_token text not null,
  created_at timestamptz not null default now()
);
alter table private.write_in_log enable row level security;
revoke all on table private.write_in_log from public, anon, authenticated;

create or replace function private.add_write_in(
  p_slug text,
  p_voter_token text,
  p_label text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_poll public.polls%rowtype;
  v_label text;
  v_token text;
  v_option uuid;
  v_existing uuid;
  v_ballot uuid;
  v_had_ballot boolean;
  v_mine integer;
  v_written integer;
  v_status text;
begin
  if p_slug is distinct from 'ea4cbfdc8e' then
    raise exception 'write_in_disabled' using errcode = 'P0001';
  end if;

  if p_voter_token is null
     or p_voter_token !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'invalid_voter' using errcode = 'P0001';
  end if;
  v_token := lower(p_voter_token);

  v_label := btrim(regexp_replace(coalesce(p_label, ''), '[[:space:]]+', ' ', 'g'));
  if char_length(v_label) < 1 then
    raise exception 'write_in_empty' using errcode = 'P0001';
  end if;
  if char_length(v_label) > 60 then
    raise exception 'write_in_too_long' using errcode = 'P0001';
  end if;

  select * into v_poll
  from public.polls
  where slug = p_slug
  for update;

  if not found then
    raise exception 'poll_not_found' using errcode = 'P0001';
  end if;

  if v_poll.ends_at is not null and v_poll.ends_at <= now() then
    raise exception 'poll_ended' using errcode = 'P0001';
  end if;

  select id into v_ballot
  from public.ballots
  where poll_id = v_poll.id
    and voter_token = v_token;
  v_had_ballot := found;

  select id into v_existing
  from public.options
  where poll_id = v_poll.id
    and lower(btrim(regexp_replace(label, '[[:space:]]+', ' ', 'g'))) = lower(v_label)
  order by position
  limit 1;

  if v_existing is not null then
    if v_had_ballot then
      raise exception 'write_in_duplicate' using errcode = 'P0001';
    end if;
    -- 和已有选项一样，而且这个浏览器还没投过：不重复添加，算作投给那个已有选项。
    begin
      insert into public.ballots (poll_id, voter_token)
      values (v_poll.id, v_token)
      returning id into v_ballot;
      insert into public.ballot_choices (ballot_id, option_id)
      values (v_ballot, v_existing);
      v_status := 'duplicate_voted';
    exception
      when unique_violation then
        raise exception 'write_in_duplicate' using errcode = 'P0001';
    end;
    return private.poll_payload(v_poll.id, v_token)
      || jsonb_build_object('write_in_status', v_status, 'write_in_option_id', v_existing);
  end if;

  select count(*)::integer into v_written
  from private.write_in_log
  where poll_id = v_poll.id;

  select count(*)::integer into v_mine
  from private.write_in_log
  where poll_id = v_poll.id
    and voter_token = v_token;

  if v_written >= 30 or v_mine >= 3
     or (select count(*) from public.options where poll_id = v_poll.id) >= 40 then
    raise exception 'write_in_limit' using errcode = 'P0001';
  end if;

  insert into public.options (poll_id, position, kind, label, url, description, favicon_url)
  values (
    v_poll.id,
    (select coalesce(max(position), -1) + 1 from public.options where poll_id = v_poll.id),
    'text',
    v_label,
    null,
    '同学自己写的选项',
    null
  )
  returning id into v_option;

  insert into private.write_in_log (poll_id, option_id, voter_token)
  values (v_poll.id, v_option, v_token);

  if v_had_ballot then
    -- 已经投过票：只添加选项，不改动、不增加原有选票。
    v_status := 'added_only';
  else
    begin
      insert into public.ballots (poll_id, voter_token)
      values (v_poll.id, v_token)
      returning id into v_ballot;
      insert into public.ballot_choices (ballot_id, option_id)
      values (v_ballot, v_option);
      v_status := 'added_and_voted';
    exception
      when unique_violation then
        -- 同时刚好提交了普通投票：保留新选项，不动那张选票。
        v_status := 'added_only';
    end;
  end if;

  return private.poll_payload(v_poll.id, v_token)
    || jsonb_build_object('write_in_status', v_status, 'write_in_option_id', v_option);
end;
$$;

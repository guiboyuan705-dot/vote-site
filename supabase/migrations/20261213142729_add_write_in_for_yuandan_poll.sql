-- 只给「元旦晚会想让我表演什么」(ea4cbfdc8e) 用的自定义选项。
-- 只新增函数，不改已有表、函数或选票。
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
  v_count integer;
  v_option_count integer;
  v_written integer;
  v_result jsonb;
begin
  if p_slug is distinct from 'ea4cbfdc8e' then
    raise exception 'write_in_disabled' using errcode = 'P0001';
  end if;

  if p_voter_token is null
     or p_voter_token !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'invalid_voter' using errcode = 'P0001';
  end if;
  v_token := lower(p_voter_token);

  -- 去掉首尾空白，把中间的连续空白（含换行）合成一个空格。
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

  select count(*)::integer,
         count(*) filter (where description = '同学自己写的选项')::integer
    into v_option_count, v_written
  from public.options
  where poll_id = v_poll.id;

  select id into v_existing
  from public.options
  where poll_id = v_poll.id
    and lower(btrim(regexp_replace(label, '[[:space:]]+', ' ', 'g'))) = lower(v_label)
  order by position
  limit 1;

  select id into v_ballot
  from public.ballots
  where poll_id = v_poll.id
    and voter_token = v_token;
  v_had_ballot := found;

  if v_existing is not null then
    -- 已经有一样的选项：不重复添加。还没投过票的话，算作投给这个已有选项。
    if v_had_ballot then
      raise exception 'write_in_duplicate' using errcode = 'P0001';
    end if;
    insert into public.ballots (poll_id, voter_token)
    values (v_poll.id, v_token)
    returning id into v_ballot;
    insert into public.ballot_choices (ballot_id, option_id)
    values (v_ballot, v_existing);
    v_result := private.poll_payload(v_poll.id, v_token);
    return v_result || jsonb_build_object('write_in_status', 'duplicate_voted', 'write_in_option_id', v_existing);
  end if;

  if v_option_count >= 40 or v_written >= 30 then
    raise exception 'write_in_limit' using errcode = 'P0001';
  end if;

  if v_had_ballot then
    select count(*)::integer into v_count
    from public.options o
    where o.poll_id = v_poll.id
      and o.description = '同学自己写的选项'
      and exists (
        select 1 from public.ballot_choices bc
        where bc.ballot_id = v_ballot and bc.option_id = o.id
      );
    -- 已经投过票的浏览器，最多再补充 3 个自己写的选项，防止刷屏。
    if v_count >= 3 then
      raise exception 'write_in_limit' using errcode = 'P0001';
    end if;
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

  if not v_had_ballot then
    insert into public.ballots (poll_id, voter_token)
    values (v_poll.id, v_token)
    returning id into v_ballot;
    insert into public.ballot_choices (ballot_id, option_id)
    values (v_ballot, v_option);
  end if;
  -- 已经投过票的浏览器：只添加选项，不改动、不增加原有选票。

  v_result := private.poll_payload(v_poll.id, v_token);
  return v_result || jsonb_build_object(
    'write_in_status', case when v_had_ballot then 'added_only' else 'added_and_voted' end,
    'write_in_option_id', v_option
  );
end;
$$;

create or replace function public.add_write_in(
  slug text,
  voter_token text,
  label text
)
returns jsonb
language sql
volatile
security invoker
set search_path = ''
as $$
  select private.add_write_in(slug, voter_token, label);
$$;

revoke all on function private.add_write_in(text, text, text) from public;
revoke all on function public.add_write_in(text, text, text) from public;
grant execute on function private.add_write_in(text, text, text) to anon, authenticated, service_role;
grant execute on function public.add_write_in(text, text, text) to anon, authenticated, service_role;

comment on function public.add_write_in(text, text, text) is
  '仅投票 ea4cbfdc8e：同学自己写一个选项。浏览器还没投过票时，同时算作投给这个选项的一票；已投过票时只添加选项，不改原有选票。';

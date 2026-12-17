-- 让所有投票都支持「允许投票者添加选项」。
-- 只新增一列（默认 true），并更新相关函数；不删除、不修改任何已有投票、选项或选票。
-- 可重复执行。

alter table public.polls
  add column if not exists allow_write_in boolean not null default true;

comment on column public.polls.allow_write_in is '是否允许投票者自己添加选项。';

-- 投票详情里带上 allow_write_in。
create or replace function private.poll_payload(p_poll_id uuid, p_voter_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_poll public.polls%rowtype;
  v_options jsonb;
  v_total integer;
  v_voted jsonb;
begin
  select * into v_poll
  from public.polls
  where id = p_poll_id;

  if not found then
    return null;
  end if;

  select count(*)::integer into v_total
  from public.ballots
  where poll_id = p_poll_id;

  select coalesce(jsonb_agg(bc.option_id order by o.position), '[]'::jsonb)
    into v_voted
  from public.ballot_choices bc
  join public.ballots b on b.id = bc.ballot_id
  join public.options o on o.id = bc.option_id
  where b.poll_id = p_poll_id
    and p_voter_token is not null
    and b.voter_token = p_voter_token;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', o.id,
        'kind', o.kind,
        'label', o.label,
        'url', o.url,
        'description', o.description,
        'favicon_url', o.favicon_url,
        'votes', coalesce(c.votes, 0)
      )
      order by o.position
    ),
    '[]'::jsonb
  )
  into v_options
  from public.options o
  left join (
    select bc.option_id, count(*)::integer as votes
    from public.ballot_choices bc
    join public.ballots b on b.id = bc.ballot_id
    where b.poll_id = p_poll_id
    group by bc.option_id
  ) c on c.option_id = o.id
  where o.poll_id = p_poll_id;

  return jsonb_build_object(
    'slug', v_poll.slug,
    'question', v_poll.question,
    'allow_multiple', v_poll.allow_multiple,
    'allow_write_in', v_poll.allow_write_in,
    'ends_at', v_poll.ends_at,
    'created_at', v_poll.created_at,
    'ended', v_poll.ends_at is not null and v_poll.ends_at <= now(),
    'total_voters', v_total,
    'voted_option_ids', coalesce(v_voted, '[]'::jsonb),
    'options', v_options
  );
end;
$$;

-- 投票列表里带上 allow_write_in。
create or replace function private.list_polls()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    jsonb_agg(to_jsonb(t) order by t.created_at desc),
    '[]'::jsonb
  )
  from (
    select
      p.slug,
      p.question,
      p.allow_multiple,
      p.allow_write_in,
      p.ends_at,
      p.created_at,
      (p.ends_at is not null and p.ends_at <= now()) as ended,
      (select count(*)::integer from public.options o where o.poll_id = p.id) as option_count,
      (select count(*)::integer from public.ballots b where b.poll_id = p.id) as total_voters
    from public.polls p
    order by p.created_at desc
    limit 100
  ) t;
$$;

-- 新建投票时可以指定 allow_write_in（默认 true）。
-- 旧的 5 参数版本删掉，避免调用时出现函数歧义；新版本的最后一个参数有默认值，旧的调用方式照常可用。
drop function if exists public.create_poll(text, boolean, timestamptz, jsonb, text);
drop function if exists private.create_poll(text, boolean, timestamptz, jsonb, text);

create or replace function private.create_poll(
  p_question text,
  p_allow_multiple boolean,
  p_ends_at timestamptz,
  p_options jsonb,
  p_password text default null,
  p_allow_write_in boolean default true
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_hash text;
  v_slug text;
  v_poll_id uuid;
  v_item jsonb;
  v_index integer;
  v_kind text;
  v_label text;
  v_url text;
  v_description text;
  v_favicon text;
  v_attempt integer;
begin
  if p_question is null
     or char_length(btrim(p_question)) < 1
     or char_length(btrim(p_question)) > 200 then
    raise exception 'invalid_input' using errcode = 'P0001';
  end if;

  if p_allow_multiple is null then
    raise exception 'invalid_input' using errcode = 'P0001';
  end if;

  if p_ends_at is not null and p_ends_at <= now() then
    raise exception 'ends_at_past' using errcode = 'P0001';
  end if;

  if p_options is null or jsonb_typeof(p_options) <> 'array' then
    raise exception 'invalid_input' using errcode = 'P0001';
  end if;

  if jsonb_array_length(p_options) < 1 or jsonb_array_length(p_options) > 20 then
    raise exception 'invalid_input' using errcode = 'P0001';
  end if;

  select owner_password_hash into v_hash
  from private.app_settings
  where id = 1;

  if v_hash is not null then
    if p_password is null
       or extensions.crypt(p_password, v_hash) is distinct from v_hash then
      raise exception 'invalid_password' using errcode = 'P0001';
    end if;
  end if;

  v_poll_id := null;
  for v_attempt in 1..5 loop
    v_slug := substr(md5(gen_random_uuid()::text), 1, 10);
    begin
      insert into public.polls (slug, question, allow_multiple, ends_at, allow_write_in)
      values (v_slug, btrim(p_question), p_allow_multiple, p_ends_at, coalesce(p_allow_write_in, true))
      returning id into v_poll_id;
      exit;
    exception
      when unique_violation then
        v_poll_id := null;
    end;
  end loop;

  if v_poll_id is null then
    raise exception 'invalid_input' using errcode = 'P0001';
  end if;

  for v_index in 0..jsonb_array_length(p_options) - 1 loop
    v_item := p_options -> v_index;
    v_kind := v_item ->> 'kind';
    v_label := btrim(coalesce(v_item ->> 'label', ''));
    v_url := nullif(btrim(coalesce(v_item ->> 'url', '')), '');
    v_description := nullif(btrim(coalesce(v_item ->> 'description', '')), '');
    v_favicon := nullif(btrim(coalesce(v_item ->> 'favicon_url', '')), '');

    if v_kind is null or v_kind not in ('link', 'text') then
      raise exception 'invalid_input' using errcode = 'P0001';
    end if;

    if char_length(v_label) < 1 or char_length(v_label) > 300 then
      raise exception 'invalid_input' using errcode = 'P0001';
    end if;

    if v_description is not null and char_length(v_description) > 500 then
      raise exception 'invalid_input' using errcode = 'P0001';
    end if;

    if v_kind = 'text' then
      v_url := null;
    elsif v_url is null or v_url !~* '^https?://' or char_length(v_url) > 2000 then
      raise exception 'invalid_input' using errcode = 'P0001';
    end if;

    if v_favicon is not null and (v_favicon !~* '^https?://' or char_length(v_favicon) > 2000) then
      v_favicon := null;
    end if;

    insert into public.options (poll_id, position, kind, label, url, description, favicon_url)
    values (v_poll_id, v_index, v_kind, v_label, v_url, v_description, v_favicon);
  end loop;

  return jsonb_build_object('slug', v_slug);
end;
$$;

create or replace function public.create_poll(
  question text,
  allow_multiple boolean,
  ends_at timestamptz,
  options jsonb,
  password text default null,
  allow_write_in boolean default true
)
returns jsonb
language sql
volatile
security invoker
set search_path = ''
as $$
  select private.create_poll(question, allow_multiple, ends_at, options, password, allow_write_in);
$$;

revoke all on function private.create_poll(text, boolean, timestamptz, jsonb, text, boolean) from public;
revoke all on function public.create_poll(text, boolean, timestamptz, jsonb, text, boolean) from public;
grant execute on function private.create_poll(text, boolean, timestamptz, jsonb, text, boolean) to anon, authenticated, service_role;
grant execute on function public.create_poll(text, boolean, timestamptz, jsonb, text, boolean) to anon, authenticated, service_role;

comment on function public.create_poll(text, boolean, timestamptz, jsonb, text, boolean) is
  '新建投票。allow_write_in 默认 true：允许投票者自己添加选项。';

-- 自定义选项：不再限定某一个投票，而是看该投票的 allow_write_in。其余检查保持不变。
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

  if not coalesce(v_poll.allow_write_in, true) then
    raise exception 'write_in_not_allowed' using errcode = 'P0001';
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

comment on function public.add_write_in(text, text, text) is
  '投票者自己写一个选项（仅当该投票 allow_write_in 为 true 且未截止）。浏览器还没投过票时，同时算作投给这个选项的一票；已投过票时只添加选项，不改原有选票。';

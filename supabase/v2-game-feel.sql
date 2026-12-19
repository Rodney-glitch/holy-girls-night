-- v2: avatars, who-voted-what, live emoji reactions, "get ready" intro before each question.
-- Run after schema.sql.

alter table hgn_players add column if not exists avatar text not null default '🌸';
alter table hgn_rooms add column if not exists show_voters boolean not null default true;

create table if not exists hgn_reactions(
  id bigserial primary key,
  room_code text not null references hgn_rooms(code) on delete cascade,
  name text not null,
  avatar text not null,
  emoji text not null,
  at timestamptz not null default now()
);
create index if not exists hgn_reactions_room on hgn_reactions(room_code, id);
alter table hgn_reactions enable row level security;
revoke all on hgn_reactions from anon, authenticated;
revoke all on sequence hgn_reactions_id_seq from anon, authenticated;

create or replace function hgn_leaderboard(p_code text) returns jsonb
language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', name, 'avatar', avatar, 'score', score, 'streak', streak, 'last', last_points)
    order by score desc, joined), '[]')
  from hgn_players where room_code = p_code
$$;

create or replace function hgn_advance(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare r hgn_rooms;
begin
  select * into r from hgn_rooms where code = p_code;
  if r.idx + 1 >= jsonb_array_length(r.queue) then
    update hgn_rooms set idx = r.idx + 1, phase = 'finished' where code = p_code;
    return;
  end if;
  update hgn_players set vote = null, elapsed = 0, last_points = 0 where room_code = p_code;
  update hgn_rooms set
    idx = r.idx + 1,
    phase = 'question',
    deadline = now() + make_interval(secs => r.seconds + 4),   -- 4 s "get ready" intro, then the answer clock
    award_options = coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = p_code), '[]')
  where code = p_code;
end $$;

drop function if exists hgn_join(text, text);
create or replace function hgn_join(p_code text, p_name text, p_avatar text default '🌸') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r hgn_rooms; nm text := left(trim(coalesce(p_name, '')), 24); t text;
  av text := coalesce(nullif(trim(coalesce(p_avatar, '')), ''), '🌸');
begin
  if length(av) > 8 then av := '🌸'; end if;
  select * into r from hgn_rooms where code = trim(coalesce(p_code, ''));
  if not found then raise exception 'Room not found. Check the code and try again.'; end if;
  if nm = '' then raise exception 'Enter a nickname.'; end if;
  if r.phase = 'finished' then raise exception 'This game has ended.'; end if;
  if (select count(*) from hgn_players where room_code = r.code) >= 100 then raise exception 'Room is full.'; end if;
  if exists (select 1 from hgn_players where room_code = r.code and lower(name) = lower(nm)) then
    raise exception 'That nickname is taken. Try another one.';
  end if;
  t := encode(gen_random_bytes(24), 'hex');
  insert into hgn_players(token, room_code, name, avatar) values (t, r.code, nm, av);
  return jsonb_build_object('code', r.code, 'token', t);
end $$;

drop function if exists hgn_state(text, text);
create or replace function hgn_state(p_code text, p_token text, p_since bigint default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r hgn_rooms; p hgn_players; is_host boolean; q jsonb; opts jsonb; out jsonb;
  n_players int; n_answered int; total_ms int;
begin
  select * into r from hgn_rooms where code = p_code;
  if not found then raise exception 'Room not found. It may have expired.'; end if;
  is_host := r.host_token = coalesce(p_token, '');
  select * into p from hgn_players where token = coalesce(p_token, '') and room_code = r.code;
  if not is_host and p.token is null then raise exception 'Session expired. Join the room again.'; end if;

  select count(*), count(vote) into n_players, n_answered from hgn_players where room_code = r.code;
  if r.phase = 'question' and (now() >= r.deadline or (n_players > 0 and n_answered >= n_players)) then
    update hgn_rooms set phase = 'closed' where code = r.code and phase = 'question' and idx = r.idx;
    r.phase := 'closed';
  end if;
  total_ms := case when r.phase = 'question' then greatest(0, (extract(epoch from (r.deadline - now())) * 1000)::int) else 0 end;

  out := jsonb_build_object(
    'code', r.code, 'host', is_host, 'phase', r.phase,
    'players', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'avatar', avatar, 'done', vote is not null) order by joined)
                         from hgn_players where room_code = r.code), '[]'),
    'count', n_players, 'answered', n_answered,
    'index', r.idx + 1, 'total', jsonb_array_length(r.queue), 'seconds', r.seconds,
    'remaining_ms', least(total_ms, r.seconds * 1000),
    'intro_ms', greatest(0, total_ms - r.seconds * 1000),
    'me', p.name, 'avatar', p.avatar, 'selected', p.vote, 'score', coalesce(p.score, 0),
    'last_points', coalesce(p.last_points, 0), 'streak', coalesce(p.streak, 0),
    'reactions', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'e', emoji, 'a', avatar, 'n', name) order by id)
       from (select * from hgn_reactions where room_code = r.code and id > coalesce(p_since, 0) and at > now() - interval '6 seconds'
             order by id desc limit 40) x), '[]'));

  if r.phase in ('question', 'closed', 'results') and r.idx between 0 and jsonb_array_length(r.queue) - 1 then
    q := r.queue -> r.idx;
    opts := case when q->>'kind' = 'award' then r.award_options else coalesce(q->'options', '[]') end;
    out := out || jsonb_build_object('question', jsonb_build_object(
      'text', q->'text', 'kind', q->'kind', 'game', q->'game', 'options', opts));
    if is_host and coalesce((q->>'clue')::boolean, false) and r.phase <> 'results' then
      out := out || jsonb_build_object('private_clue', coalesce(q->>'note', ''));
    end if;
    if r.phase = 'results' then
      out := out || jsonb_build_object(
        'counts', (select coalesce(jsonb_agg((select count(*) from hgn_players where room_code = r.code and vote = to_jsonb(i)) order by i), '[]')
                   from generate_series(0, jsonb_array_length(opts) - 1) i),
        'voters', case when r.show_voters and q->>'kind' <> 'text' then
                   (select coalesce(jsonb_agg((select coalesce(jsonb_agg(jsonb_build_object('n', name, 'a', avatar) order by elapsed), '[]')
                      from hgn_players where room_code = r.code and vote = to_jsonb(i)) order by i), '[]')
                    from generate_series(0, jsonb_array_length(opts) - 1) i) end,
        'fastest', case when q->>'kind' = 'quiz' then
                   (select jsonb_build_object('n', name, 'a', avatar, 's', round(elapsed::numeric, 1)) from hgn_players
                    where room_code = r.code and vote = q->'correct' order by elapsed limit 1) end,
        'correct', q->'correct', 'note', coalesce(q->>'note', ''),
        'responses', coalesce((select jsonb_agg(vote order by random()) from hgn_players where room_code = r.code and jsonb_typeof(vote) = 'string'), '[]'),
        'leaderboard', hgn_leaderboard(r.code),
        'rank', case when p.token is null then null else (select count(*) + 1 from hgn_players where room_code = r.code and score > p.score) end);
    end if;
  end if;

  if r.phase = 'finished' then
    out := out || jsonb_build_object('leaderboard', hgn_leaderboard(r.code), 'winners', r.winners,
      'rank', case when p.token is null then null else (select count(*) + 1 from hgn_players where room_code = r.code and score > p.score) end);
  end if;
  return out;
end $$;

create or replace function hgn_vote(p_code text, p_token text, p_index int, p_vote jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r hgn_rooms; q jsonb; v jsonb := p_vote; n_opts int;
begin
  select * into r from hgn_rooms where code = p_code;
  if not found then raise exception 'Room not found.'; end if;
  if not exists (select 1 from hgn_players where token = p_token and room_code = r.code) then raise exception 'Session expired. Join the room again.'; end if;
  if r.phase <> 'question' or now() >= r.deadline then raise exception 'Time is up! Voting is closed.'; end if;
  if p_index <> r.idx + 1 then raise exception 'That question has ended.'; end if;
  if now() < r.deadline - make_interval(secs => r.seconds) then raise exception 'Get ready… answers open in a second!'; end if;
  q := r.queue -> r.idx;
  if q->>'kind' = 'text' then
    if jsonb_typeof(v) <> 'string' or length(trim(v #>> '{}')) not between 1 and 220 then raise exception 'Enter an answer of 1-220 characters.'; end if;
    v := to_jsonb(trim(v #>> '{}'));
  else
    n_opts := jsonb_array_length(case when q->>'kind' = 'award' then r.award_options else q->'options' end);
    if jsonb_typeof(v) <> 'number' or (v #>> '{}')::numeric <> floor((v #>> '{}')::numeric) or (v #>> '{}')::int not between 0 and n_opts - 1 then
      raise exception 'Choose a valid answer.';
    end if;
  end if;
  update hgn_players set vote = v,
    elapsed = greatest(0, r.seconds - extract(epoch from (r.deadline - now())))
  where token = p_token and vote is null;
  if not found then raise exception 'You already answered.'; end if;
  return hgn_state(p_code, p_token);
end $$;

create or replace function hgn_react(p_code text, p_token text, p_emoji text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p hgn_players;
begin
  select * into p from hgn_players where token = coalesce(p_token, '') and room_code = p_code;
  if p.token is null then raise exception 'Session expired. Join the room again.'; end if;
  if p_emoji not in ('😂', '🔥', '🙏', '😱', '💅', '❤️', '🚩', '👀', '🙌', '🤡') then raise exception 'Unknown reaction.'; end if;
  if exists (select 1 from hgn_reactions where room_code = p_code and name = p.name and at > now() - interval '400 milliseconds') then
    return jsonb_build_object('ok', false);
  end if;
  delete from hgn_reactions where room_code = p_code and at < now() - interval '1 minute';
  insert into hgn_reactions(room_code, name, avatar, emoji) values (p_code, p.name, p.avatar, p_emoji);
  return jsonb_build_object('ok', true);
end $$;

-- host 'start' now also takes show_voters
create or replace function hgn_host(p_code text, p_token text, p_action text, p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r hgn_rooms; q jsonb; opts jsonb; counts int[]; mx int; secs int; per int; shuffle boolean; ids text[];
begin
  select * into r from hgn_rooms where code = p_code for update;
  if not found then raise exception 'Room not found.'; end if;
  if r.host_token <> coalesce(p_token, '') then raise exception 'Only the host can do that.'; end if;
  p_data := coalesce(p_data, '{}');

  if p_action = 'start' then
    if r.phase <> 'lobby' then raise exception 'The game already started.'; end if;
    secs := coalesce((p_data->>'seconds')::int, 20);
    if secs not in (10, 15, 20, 30, 45, 60, 90, 120) then raise exception 'Invalid timer.'; end if;
    per := greatest(0, coalesce((p_data->>'per_game')::int, 0));
    shuffle := coalesce((p_data->>'shuffle')::boolean, false);
    select array_agg(x) into ids from jsonb_array_elements_text(coalesce(p_data->'games', '[]')) x;
    if ids is null then raise exception 'Choose at least one game.'; end if;
    update hgn_rooms set seconds = secs, idx = -1, winners = '[]',
      show_voters = coalesce((p_data->>'show_voters')::boolean, true),
      queue = coalesce((
      select jsonb_agg(item order by gsort, gname, qord)
      from (
        select g.sort gsort, g.name gname,
          case when shuffle then random() else e.ord end qord,
          e.q || jsonb_build_object('game', g.name, 'game_id', g.id, 'clue', g.host_clue, 'recap', g.recap) item,
          row_number() over (partition by g.id order by case when shuffle then random() else e.ord end) rn
        from hgn_games g, jsonb_array_elements(g.questions) with ordinality e(q, ord)
        where g.id = any(ids)
      ) s where per = 0 or rn <= per), '[]')
    where code = p_code;
    if (select jsonb_array_length(queue) from hgn_rooms where code = p_code) = 0 then raise exception 'Those games have no questions yet.'; end if;
    perform hgn_advance(p_code);

  elsif p_action = 'reveal' then
    if r.phase not in ('question', 'closed') then raise exception 'No active question.'; end if;
    q := r.queue -> r.idx;
    if q->>'kind' = 'quiz' then
      update hgn_players set
        last_points = case when vote = q->'correct' then 500 + round(500 * greatest(0, 1 - elapsed / r.seconds))::int else 0 end,
        streak = case when vote = q->'correct' then streak + 1 else 0 end
      where room_code = p_code;
      update hgn_players set score = score + last_points where room_code = p_code;
    elsif q->>'kind' in ('poll', 'award') then
      opts := case when q->>'kind' = 'award' then r.award_options else q->'options' end;
      select array_agg((select count(*) from hgn_players where room_code = p_code and vote = to_jsonb(i))::int order by i)
        into counts from generate_series(0, jsonb_array_length(opts) - 1) i;
      select max(c) into mx from unnest(counts) c;
      if mx > 0 then
        update hgn_rooms set winners = winners || jsonb_build_array(jsonb_build_object(
          'game', q->'game', 'recap', coalesce((q->>'recap')::boolean, false), 'kind', q->'kind', 'question', q->'text',
          'choices', (select jsonb_agg(opts -> (i - 1)::int) from unnest(counts) with ordinality u(c, i) where c = mx)))
        where code = p_code;
      end if;
    end if;
    update hgn_rooms set phase = 'results' where code = p_code;

  elsif p_action = 'next' then
    if r.phase not in ('results', 'question', 'closed') then raise exception 'Nothing to move on from.'; end if;
    perform hgn_advance(p_code);

  elsif p_action = 'end' then
    update hgn_rooms set phase = 'finished' where code = p_code;

  elsif p_action = 'again' then
    update hgn_rooms set phase = 'lobby', queue = '[]', idx = -1, winners = '[]' where code = p_code;
    update hgn_players set score = 0, streak = 0, last_points = 0, vote = null, elapsed = 0 where room_code = p_code;

  elsif p_action = 'kick' then
    delete from hgn_players where room_code = p_code and name = p_data->>'name';

  else
    raise exception 'Unknown action.';
  end if;
  return hgn_state(p_code, p_token);
end $$;

revoke execute on function hgn_join(text, text, text), hgn_state(text, text, bigint), hgn_react(text, text, text) from public, authenticated;
grant execute on function hgn_join(text, text, text), hgn_state(text, text, bigint), hgn_react(text, text, text) to anon;

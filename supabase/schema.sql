-- Holy Girls' Night: live party game backend (Supabase / Postgres)
-- Every object is prefixed hgn_ so it can live beside other apps in one project.
-- Browsers never touch the tables directly (RLS on, no policies); they call the
-- hgn_* functions below through the REST API with the public (anon) key.

create table if not exists hgn_settings(
  id int primary key default 1 check (id = 1),
  pin_hash text,
  fails int not null default 0,
  fail_window timestamptz
);
insert into hgn_settings(id) values (1) on conflict do nothing;

create table if not exists hgn_games(
  id text primary key,
  name text not null,
  description text not null default '',
  sort int not null default 0,
  host_clue boolean not null default false,
  recap boolean not null default false,
  questions jsonb not null default '[]',
  updated timestamptz not null default now()
);

create table if not exists hgn_rooms(
  code text primary key,
  host_token text not null,
  phase text not null default 'lobby',
  queue jsonb not null default '[]',
  idx int not null default -1,
  seconds int not null default 20,
  deadline timestamptz,
  winners jsonb not null default '[]',
  award_options jsonb not null default '[]',
  created timestamptz not null default now()
);

create table if not exists hgn_players(
  token text primary key,
  room_code text not null references hgn_rooms(code) on delete cascade,
  name text not null,
  score int not null default 0,
  streak int not null default 0,
  last_points int not null default 0,
  vote jsonb,
  elapsed double precision not null default 0,
  joined timestamptz not null default now()
);
create unique index if not exists hgn_players_room_name on hgn_players(room_code, lower(name));
create index if not exists hgn_players_room on hgn_players(room_code);

alter table hgn_settings enable row level security;
alter table hgn_games enable row level security;
alter table hgn_rooms enable row level security;
alter table hgn_players enable row level security;
revoke all on hgn_settings, hgn_games, hgn_rooms, hgn_players from anon, authenticated;

-- ---------- internal helpers (not callable from the browser) ----------

create or replace function hgn_pin_ok(p text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare s hgn_settings;
begin
  select * into s from hgn_settings where id = 1 for update;
  if s.pin_hash is null then return false; end if;
  if s.fails >= 8 and s.fail_window > now() - interval '10 minutes' then return false; end if;
  if crypt(coalesce(p, ''), s.pin_hash) = s.pin_hash then
    update hgn_settings set fails = 0 where id = 1;
    return true;
  end if;
  update hgn_settings set
    fails = case when fail_window > now() - interval '10 minutes' then fails + 1 else 1 end,
    fail_window = case when fail_window > now() - interval '10 minutes' then fail_window else now() end
  where id = 1;
  return false;
end $$;

create or replace function hgn_pin_error() returns jsonb
language sql security definer set search_path = public as $$
  select case
    when (select pin_hash from hgn_settings where id = 1) is null then jsonb_build_object('error', 'Set up the admin PIN first (Edit questions).')
    when (select fails >= 8 and fail_window > now() - interval '10 minutes' from hgn_settings where id = 1) then jsonb_build_object('error', 'Too many wrong PINs. Wait 10 minutes and try again.')
    else jsonb_build_object('error', 'Wrong PIN.') end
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
    deadline = now() + make_interval(secs => r.seconds),
    award_options = coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = p_code), '[]')
  where code = p_code;
end $$;

create or replace function hgn_leaderboard(p_code text) returns jsonb
language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', name, 'score', score, 'streak', streak) order by score desc, joined), '[]')
  from hgn_players where room_code = p_code
$$;

create or replace function hgn_check_game(g jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare q jsonb; o jsonb; n int;
begin
  if coalesce(length(trim(g->>'name')), 0) not between 1 and 80 then raise exception 'Game name must be 1-80 characters.'; end if;
  if length(coalesce(g->>'description', '')) > 200 then raise exception 'Description must be under 200 characters.'; end if;
  if jsonb_typeof(g->'questions') <> 'array' then raise exception 'Questions are missing.'; end if;
  if jsonb_array_length(g->'questions') > 200 then raise exception 'A game can have at most 200 questions.'; end if;
  n := 0;
  for q in select * from jsonb_array_elements(g->'questions') loop
    n := n + 1;
    if coalesce(length(trim(q->>'text')), 0) not between 1 and 300 then raise exception 'Question % needs text (up to 300 characters).', n; end if;
    if coalesce(q->>'kind', '') not in ('poll', 'quiz', 'text', 'award') then raise exception 'Question % has an unknown type.', n; end if;
    if length(coalesce(q->>'note', '')) > 300 then raise exception 'Question % note is too long (300 max).', n; end if;
    if q->>'kind' in ('poll', 'quiz') then
      if jsonb_typeof(q->'options') <> 'array' or jsonb_array_length(q->'options') not between 2 and 6 then
        raise exception 'Question % needs 2-6 answer options.', n;
      end if;
      for o in select * from jsonb_array_elements(q->'options') loop
        if jsonb_typeof(o) <> 'string' or length(trim(o #>> '{}')) not between 1 and 120 then
          raise exception 'Question % has an empty or too-long option.', n;
        end if;
      end loop;
    end if;
    if q->>'kind' = 'quiz' then
      if jsonb_typeof(q->'correct') <> 'number' or (q->>'correct')::int not between 0 and jsonb_array_length(q->'options') - 1 then
        raise exception 'Question % (trivia) needs a correct answer marked.', n;
      end if;
    end if;
  end loop;
end $$;

-- ---------- public: games list ----------

create or replace function hgn_games_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description,
    'count', jsonb_array_length(questions)) order by sort, name), '[]')
  from hgn_games where jsonb_array_length(questions) > 0
$$;

-- ---------- rooms & play ----------

create or replace function hgn_create_room(p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare c text; t text;
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  delete from hgn_rooms where created < now() - interval '3 days';
  loop
    c := (100000 + floor(random() * 900000))::int::text;
    exit when not exists (select 1 from hgn_rooms where code = c);
  end loop;
  t := encode(gen_random_bytes(24), 'hex');
  insert into hgn_rooms(code, host_token) values (c, t);
  return jsonb_build_object('code', c, 'token', t);
end $$;

create or replace function hgn_join(p_code text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r hgn_rooms; nm text := left(trim(coalesce(p_name, '')), 24); t text;
begin
  select * into r from hgn_rooms where code = trim(coalesce(p_code, ''));
  if not found then raise exception 'Room not found. Check the code and try again.'; end if;
  if nm = '' then raise exception 'Enter a nickname.'; end if;
  if r.phase = 'finished' then raise exception 'This game has ended.'; end if;
  if (select count(*) from hgn_players where room_code = r.code) >= 100 then raise exception 'Room is full.'; end if;
  if exists (select 1 from hgn_players where room_code = r.code and lower(name) = lower(nm)) then
    raise exception 'That nickname is taken. Try another one.';
  end if;
  t := encode(gen_random_bytes(24), 'hex');
  insert into hgn_players(token, room_code, name) values (t, r.code, nm);
  return jsonb_build_object('code', r.code, 'token', t);
end $$;

create or replace function hgn_state(p_code text, p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r hgn_rooms; p hgn_players; is_host boolean; q jsonb; opts jsonb; out jsonb;
  n_players int; n_answered int;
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

  out := jsonb_build_object(
    'code', r.code, 'host', is_host, 'phase', r.phase,
    'players', coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = r.code), '[]'),
    'count', n_players, 'answered', n_answered,
    'index', r.idx + 1, 'total', jsonb_array_length(r.queue), 'seconds', r.seconds,
    'remaining_ms', case when r.phase = 'question' then greatest(0, (extract(epoch from (r.deadline - now())) * 1000)::int) else 0 end,
    'me', p.name, 'selected', p.vote, 'score', coalesce(p.score, 0),
    'last_points', coalesce(p.last_points, 0), 'streak', coalesce(p.streak, 0));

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
        'correct', q->'correct', 'note', coalesce(q->>'note', ''),
        'responses', coalesce((select jsonb_agg(vote order by random()) from hgn_players where room_code = r.code and jsonb_typeof(vote) = 'string'), '[]'),
        'leaderboard', hgn_leaderboard(r.code),
        'rank', case when p.token is null then null else (select count(*) + 1 from hgn_players where room_code = r.code and score > p.score) end);
    end if;
  end if;

  if r.phase = 'finished' then
    out := out || jsonb_build_object('leaderboard', hgn_leaderboard(r.code), 'winners', r.winners);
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
    update hgn_rooms set seconds = secs, idx = -1, winners = '[]', queue = coalesce((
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

-- ---------- admin (question editor) ----------

create or replace function hgn_admin_status() returns jsonb
language sql security definer set search_path = public as $$
  select jsonb_build_object('pin_set', pin_hash is not null) from hgn_settings where id = 1
$$;

create or replace function hgn_admin_setup(p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if length(coalesce(p_pin, '')) < 6 then raise exception 'Use at least 6 characters for the PIN.'; end if;
  update hgn_settings set pin_hash = crypt(p_pin, gen_salt('bf')), fails = 0 where id = 1 and pin_hash is null;
  if not found then raise exception 'A PIN is already set. Log in with it instead.'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function hgn_admin_login(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function hgn_admin_change_pin(p_pin text, p_new text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'Use at least 6 characters for the new PIN.'; end if;
  update hgn_settings set pin_hash = crypt(p_new, gen_salt('bf')) where id = 1;
  return jsonb_build_object('ok', true);
end $$;

create or replace function hgn_admin_games(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description,
    'host_clue', host_clue, 'recap', recap, 'questions', questions, 'sort', sort) order by sort, name), '[]') from hgn_games);
end $$;

create or replace function hgn_admin_save_game(p_pin text, p_game jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare gid text := nullif(trim(coalesce(p_game->>'id', '')), '');
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  perform hgn_check_game(p_game);
  if gid is null then
    gid := left(regexp_replace(lower(p_game->>'name'), '[^a-z0-9]+', '-', 'g'), 30) || '-' || encode(gen_random_bytes(3), 'hex');
  end if;
  insert into hgn_games(id, name, description, host_clue, recap, questions, sort)
  values (gid, trim(p_game->>'name'), coalesce(p_game->>'description', ''),
    coalesce((p_game->>'host_clue')::boolean, false), coalesce((p_game->>'recap')::boolean, false),
    p_game->'questions', coalesce((p_game->>'sort')::int, (select coalesce(max(sort), 0) + 1 from hgn_games)))
  on conflict (id) do update set name = excluded.name, description = excluded.description,
    host_clue = excluded.host_clue, recap = excluded.recap, questions = excluded.questions, updated = now();
  return jsonb_build_object('ok', true, 'id', gid);
end $$;

create or replace function hgn_admin_delete_game(p_pin text, p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  delete from hgn_games where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function hgn_admin_reorder(p_pin text, p_ids jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  update hgn_games g set sort = e.ord from jsonb_array_elements_text(p_ids) with ordinality e(id, ord) where g.id = e.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function hgn_admin_rooms(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('code', code, 'phase', phase, 'created', created,
    'players', (select count(*) from hgn_players where room_code = code)) order by created desc), '[]')
    from hgn_rooms where created > now() - interval '3 days');
end $$;

create or replace function hgn_admin_host_token(p_pin text, p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  select host_token into t from hgn_rooms where code = p_code;
  if t is null then raise exception 'Room not found.'; end if;
  return jsonb_build_object('code', p_code, 'token', t);
end $$;

-- ---------- grants ----------
revoke execute on function hgn_pin_ok(text), hgn_pin_error(), hgn_advance(text), hgn_leaderboard(text), hgn_check_game(jsonb)
  from public, anon, authenticated;
revoke execute on function hgn_games_list(), hgn_create_room(text), hgn_join(text, text), hgn_state(text, text),
  hgn_vote(text, text, int, jsonb), hgn_host(text, text, text, jsonb), hgn_admin_status(), hgn_admin_setup(text),
  hgn_admin_login(text), hgn_admin_change_pin(text, text), hgn_admin_games(text), hgn_admin_save_game(text, jsonb),
  hgn_admin_delete_game(text, text), hgn_admin_reorder(text, jsonb), hgn_admin_rooms(text), hgn_admin_host_token(text, text)
  from public, authenticated;
grant execute on function hgn_games_list(), hgn_create_room(text), hgn_join(text, text), hgn_state(text, text),
  hgn_vote(text, text, int, jsonb), hgn_host(text, text, text, jsonb), hgn_admin_status(), hgn_admin_setup(text),
  hgn_admin_login(text), hgn_admin_change_pin(text, text), hgn_admin_games(text), hgn_admin_save_game(text, jsonb),
  hgn_admin_delete_game(text, text), hgn_admin_reorder(text, jsonb), hgn_admin_rooms(text), hgn_admin_host_token(text, text)
  to anon;

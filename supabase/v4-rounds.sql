-- v4: host instructions per game, a round intro screen before each game, and the game waits for
-- everyone who is still in the room (weak connections included). Only Leave or the host's remove
-- button takes someone out; the host can always move on with Show results / Skip.

alter table hgn_games add column if not exists how text not null default '';

create or replace function hgn_games_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description, 'how', how,
    'count', jsonb_array_length(questions)) order by sort, name), '[]')
  from hgn_games where jsonb_array_length(questions) > 0
$$;

create or replace function hgn_admin_games(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description, 'how', how,
    'host_clue', host_clue, 'recap', recap, 'questions', questions, 'sort', sort) order by sort, name), '[]') from hgn_games);
end $$;

create or replace function hgn_admin_save_game(p_pin text, p_game jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare gid text := nullif(trim(coalesce(p_game->>'id', '')), '');
begin
  if not hgn_pin_ok(p_pin) then return hgn_pin_error(); end if;
  perform hgn_check_game(p_game);
  if length(coalesce(p_game->>'how', '')) > 1000 then raise exception 'How to play must be under 1,000 characters.'; end if;
  if gid is null then
    gid := left(regexp_replace(lower(p_game->>'name'), '[^a-z0-9]+', '-', 'g'), 30) || '-' || encode(gen_random_bytes(3), 'hex');
  end if;
  insert into hgn_games(id, name, description, how, host_clue, recap, questions, sort)
  values (gid, trim(p_game->>'name'), coalesce(p_game->>'description', ''), coalesce(p_game->>'how', ''),
    coalesce((p_game->>'host_clue')::boolean, false), coalesce((p_game->>'recap')::boolean, false),
    p_game->'questions', coalesce((p_game->>'sort')::int, (select coalesce(max(sort), 0) + 1 from hgn_games)))
  on conflict (id) do update set name = excluded.name, description = excluded.description, how = excluded.how,
    host_clue = excluded.host_clue, recap = excluded.recap, questions = excluded.questions, updated = now();
  return jsonb_build_object('ok', true, 'id', gid);
end $$;

create or replace function hgn_advance(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare r hgn_rooms; nxt int; new_round boolean;
begin
  select * into r from hgn_rooms where code = p_code;
  nxt := r.idx + 1;
  if nxt >= jsonb_array_length(r.queue) then
    update hgn_rooms set idx = nxt, phase = 'finished' where code = p_code;
    return;
  end if;
  new_round := nxt = 0 or (r.queue -> nxt ->> 'game_id') is distinct from (r.queue -> r.idx ->> 'game_id');
  update hgn_players set vote = null, elapsed = 0, last_points = 0 where room_code = p_code;
  update hgn_rooms set
    idx = nxt,
    phase = case when new_round then 'round' else 'question' end,
    deadline = case when new_round then null else now() + make_interval(secs => r.seconds + 4) end,
    award_options = coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = p_code), '[]')
  where code = p_code;
end $$;

drop function if exists hgn_state(text, text, bigint);
create or replace function hgn_state(p_code text, p_token text, p_since bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r hgn_rooms; p hgn_players; is_host boolean; q jsonb; opts jsonb; out jsonb;
  n_all int; n_answered int; n_here int; total_ms int;
  cutoff timestamptz := now() - interval '15 seconds';
begin
  select * into r from hgn_rooms where code = p_code;
  if not found then raise exception 'Room not found. It may have expired.'; end if;
  is_host := r.host_token = coalesce(p_token, '');
  select * into p from hgn_players where token = coalesce(p_token, '') and room_code = r.code;
  if not is_host and p.token is null then raise exception 'You are no longer in this room. Join again.'; end if;
  if p.token is not null and p.last_seen < now() - interval '2 seconds' then
    update hgn_players set last_seen = now() where token = p.token;
  end if;

  select count(*), count(vote), count(*) filter (where last_seen > cutoff)
    into n_all, n_answered, n_here
  from hgn_players where room_code = r.code;

  -- close early only when everyone in the room has answered; otherwise the timer or the host decides
  if r.phase = 'question' and (now() >= r.deadline or (n_all > 0 and n_answered >= n_all)) then
    update hgn_rooms set phase = 'closed' where code = r.code and phase = 'question' and idx = r.idx;
    r.phase := 'closed';
  end if;
  total_ms := case when r.phase = 'question' then greatest(0, (extract(epoch from (r.deadline - now())) * 1000)::int) else 0 end;

  out := jsonb_build_object(
    'code', r.code, 'host', is_host, 'phase', r.phase,
    'players', case when p_since is null
      then coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = r.code), '[]')
      else coalesce((select jsonb_agg(jsonb_build_object('name', name, 'avatar', avatar, 'done', vote is not null, 'away', last_seen <= cutoff) order by joined)
                     from hgn_players where room_code = r.code), '[]') end,
    'count', n_all, 'here', n_here, 'total', jsonb_array_length(r.queue), 'answered', n_answered, 'expected', n_all,
    'index', r.idx + 1, 'seconds', r.seconds,
    'remaining_ms', case when p_since is null then total_ms else least(total_ms, r.seconds * 1000) end,
    'intro_ms', greatest(0, total_ms - r.seconds * 1000),
    'me', p.name, 'avatar', p.avatar, 'selected', p.vote, 'score', coalesce(p.score, 0),
    'last_points', coalesce(p.last_points, 0), 'streak', coalesce(p.streak, 0),
    'reactions', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'e', emoji, 'a', avatar, 'n', name) order by id)
       from (select * from hgn_reactions where room_code = r.code and id > coalesce(p_since, 0) and at > now() - interval '6 seconds'
             order by id desc limit 40) x), '[]'));

  if r.phase = 'round' and r.idx between 0 and jsonb_array_length(r.queue) - 1 then
    q := r.queue -> r.idx;
    out := out || jsonb_build_object('round', jsonb_build_object(
      'game', q->'game', 'how', coalesce(q->>'how', ''), 'desc', coalesce(q->>'desc', ''), 'kind', q->'kind',
      'count', (select count(*) from jsonb_array_elements(r.queue) e where e->>'game_id' = q->>'game_id'),
      'number', (select count(*) from jsonb_array_elements(r.queue) with ordinality e(x, o)
                 where o - 1 <= r.idx and (o = 1 or x->>'game_id' is distinct from (r.queue -> (o - 2)::int)->>'game_id')),
      'rounds', (select count(*) from jsonb_array_elements(r.queue) with ordinality e(x, o)
                 where o = 1 or x->>'game_id' is distinct from (r.queue -> (o - 2)::int)->>'game_id')));
  end if;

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

create or replace function hgn_host(p_code text, p_token text, p_action text, p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r hgn_rooms; q jsonb; opts jsonb; counts int[]; mx int; secs int; per int; shuffle boolean; ids text[]; nxt int;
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
          e.q || jsonb_build_object('game', g.name, 'game_id', g.id, 'clue', g.host_clue, 'recap', g.recap, 'how', g.how, 'desc', g.description) item,
          row_number() over (partition by g.id order by case when shuffle then random() else e.ord end) rn
        from hgn_games g, jsonb_array_elements(g.questions) with ordinality e(q, ord)
        where g.id = any(ids)
      ) s where per = 0 or rn <= per), '[]')
    where code = p_code;
    if (select jsonb_array_length(queue) from hgn_rooms where code = p_code) = 0 then raise exception 'Those games have no questions yet.'; end if;
    perform hgn_advance(p_code);

  elsif p_action = 'go' then
    if r.phase <> 'round' then raise exception 'The round has already started.'; end if;
    update hgn_rooms set phase = 'question', deadline = now() + make_interval(secs => r.seconds + 4),
      award_options = coalesce((select jsonb_agg(name order by joined) from hgn_players where room_code = p_code), '[]')
    where code = p_code;

  elsif p_action = 'skipround' then
    if r.phase not in ('round', 'question', 'closed', 'results') then raise exception 'Nothing to skip.'; end if;
    select min(o - 1) into nxt from jsonb_array_elements(r.queue) with ordinality e(x, o)
      where o - 1 > r.idx and x->>'game_id' is distinct from (r.queue -> r.idx ->> 'game_id');
    if nxt is null then
      update hgn_rooms set phase = 'finished' where code = p_code;
    else
      update hgn_rooms set idx = nxt - 1 where code = p_code;
      perform hgn_advance(p_code);
    end if;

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
  return hgn_state(p_code, p_token, 0);
end $$;

revoke execute on function hgn_state(text, text, bigint) from public, authenticated;
grant execute on function hgn_state(text, text, bigint) to anon;

-- Quizzilla — beebibeti live-viktoriin (TV + telefonid). Tabelid, RLS ja RPC-d.
-- Idempotentne: võib ohutult mitu korda käivitada.
-- Kõik tabelid on kv_-eesliitega ja täiesti eraldi teistest mängudest.
-- RLS on sees, anon-rollil pole tabelitele ligipääsu; kõik käib läbi
-- SECURITY DEFINER RPC-de. Juhi PIN on bcrypt-räsina, mängija "võti"
-- (telefoni localStorage'is olev juhuslik token) sha256-räsina.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.kv_games (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  title text not null,
  mode text not null default 'oma' check (mode in ('oma','film')),
  host_pin_hash text not null,
  host_failed int not null default 0,
  host_locked_until timestamptz,
  state text not null default 'lobby' check (state in ('lobby','question','reveal','board','ended')),
  cur_idx int not null default -1,
  q_started_at timestamptz,
  q_options text[],
  leader_id uuid,
  leader_changed boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.kv_questions (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references public.kv_games(id) on delete cascade,
  idx int not null,
  qtype text not null default 'valik' check (qtype in ('valik','oigevale','number','kes')),
  text text not null,
  image_url text,
  answers text[],
  correct int,
  num_answer numeric,
  num_min numeric,
  num_max numeric,
  time_limit int not null default 20 check (time_limit between 5 and 120),
  unique (game_id, idx)
);

create table if not exists public.kv_players (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references public.kv_games(id) on delete cascade,
  name text not null,
  token_hash text not null,
  score int not null default 0,
  streak int not null default 0,
  best_streak int not null default 0,
  joker_used boolean not null default false,
  correct_count int not null default 0,
  correct_ms_sum bigint not null default 0,
  ranks int[] not null default '{}',
  last_points int,
  last_correct boolean,
  last_joker boolean,
  last_react_at timestamptz,
  created_at timestamptz not null default clock_timestamp()
);
alter table public.kv_games add column if not exists paused_at timestamptz;

create unique index if not exists kv_players_game_name on public.kv_players (game_id, lower(name));

create table if not exists public.kv_answers (
  player_id uuid not null references public.kv_players(id) on delete cascade,
  question_id uuid not null references public.kv_questions(id) on delete cascade,
  game_id uuid not null references public.kv_games(id) on delete cascade,
  choice int,
  num_value numeric,
  ms int not null,
  joker boolean not null default false,
  points int,
  correct boolean,
  created_at timestamptz not null default clock_timestamp(),
  primary key (player_id, question_id)
);
create index if not exists kv_answers_q on public.kv_answers (question_id);

create table if not exists public.kv_reactions (
  id bigserial primary key,
  game_id uuid not null references public.kv_games(id) on delete cascade,
  emoji text not null,
  name text,
  created_at timestamptz not null default now()
);
create index if not exists kv_reactions_game on public.kv_reactions (game_id, id);

alter table public.kv_games enable row level security;
alter table public.kv_questions enable row level security;
alter table public.kv_players enable row level security;
alter table public.kv_answers enable row level security;
alter table public.kv_reactions enable row level security;
revoke all on table public.kv_games, public.kv_questions, public.kv_players, public.kv_answers, public.kv_reactions from anon, authenticated;
revoke all on sequence public.kv_reactions_id_seq from anon, authenticated;

-- ---------------------------------------------------------------
-- Sisemised abifunktsioonid
-- ---------------------------------------------------------------
create or replace function public.kv__host_auth(p_code text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare g public.kv_games;
begin
  select * into g from public.kv_games where code = p_code for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  if g.host_locked_until is not null and g.host_locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju valesid katseid — proovi 15 minuti pärast uuesti');
  end if;
  if g.host_pin_hash = crypt(coalesce(p_pin, ''), g.host_pin_hash) then
    if g.host_failed <> 0 then update public.kv_games set host_failed = 0, host_locked_until = null where id = g.id; end if;
    return jsonb_build_object('ok', true, 'game_id', g.id);
  end if;
  if g.host_failed + 1 >= 5 then
    update public.kv_games set host_failed = 0, host_locked_until = now() + interval '15 minutes' where id = g.id;
  else
    update public.kv_games set host_failed = g.host_failed + 1 where id = g.id;
  end if;
  return jsonb_build_object('ok', false, 'error', 'Vale juhi PIN');
end $$;

create or replace function public.kv__player(p_code text, p_player uuid, p_token text)
returns public.kv_players language sql stable security definer set search_path = public, extensions as $$
  select p.* from public.kv_players p join public.kv_games g on g.id = p.game_id
   where g.code = p_code and p.id = p_player
     and p.token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex');
$$;

-- Küsimuse hindamine (kutsutakse, kui aeg läbi / kõik vastanud / juht vajutab).
create or replace function public.kv__score(p_game uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare g public.kv_games; q public.kv_questions; a record; t_ms numeric; base int; pts int; ok boolean;
        best numeric; rng numeric; d numeric; maxv int; new_leader uuid; pl public.kv_players;
begin
  select * into g from public.kv_games where id = p_game for update;
  if g.state <> 'question' then return; end if;
  select * into q from public.kv_questions where game_id = p_game and idx = g.cur_idx;
  t_ms := q.time_limit * 1000;

  if q.qtype = 'number' then
    select min(abs(num_value - q.num_answer)) into best from public.kv_answers where question_id = q.id and num_value is not null;
    rng := greatest(coalesce(q.num_max - q.num_min, 0), abs(coalesce(q.num_answer, 0)), 1);
  elsif q.qtype = 'kes' then
    select max(c) into maxv from (select count(*) c from public.kv_answers where question_id = q.id and choice is not null group by choice) s;
  end if;

  for a in select * from public.kv_answers where question_id = q.id loop
    select * into pl from public.kv_players where id = a.player_id;
    if q.qtype in ('valik','oigevale') then
      ok := a.choice is not null and a.choice = q.correct;
      base := case when ok then round(1000 * (1 - 0.5 * least(a.ms, t_ms) / t_ms)) else 0 end;
    elsif q.qtype = 'kes' then
      ok := a.choice is not null and maxv is not null and
            (select count(*) from public.kv_answers where question_id = q.id and choice = a.choice) = maxv;
      base := case when ok then round(800 * (1 - 0.5 * least(a.ms, t_ms) / t_ms)) else 0 end;
    else
      d := abs(a.num_value - q.num_answer);
      ok := a.num_value is not null and (d = best or d <= rng * 0.05);
      base := case when a.num_value is null then 0
                   when d = best then 1000
                   else round(700 * greatest(0, 1 - d / rng)) end;
    end if;
    pts := case when ok then round(base * (1 + 0.1 * least(pl.streak, 5))) else base end;
    if a.joker then pts := case when ok then pts * 2 else -300 end; end if;
    update public.kv_answers set points = pts, correct = ok where player_id = a.player_id and question_id = q.id;
    update public.kv_players set
      score = greatest(0, score + pts),
      streak = case when ok then streak + 1 else 0 end,
      best_streak = greatest(best_streak, case when ok then streak + 1 else 0 end),
      correct_count = correct_count + case when ok then 1 else 0 end,
      correct_ms_sum = correct_ms_sum + case when ok then a.ms else 0 end,
      last_points = pts, last_correct = ok, last_joker = a.joker
    where id = a.player_id;
  end loop;

  -- vastamata jätjad
  update public.kv_players set streak = 0, last_points = 0, last_correct = false, last_joker = false
   where game_id = p_game and id not in (select player_id from public.kv_answers where question_id = q.id);

  -- kohad ajalukku (suurima tõusu auhinna jaoks)
  update public.kv_players p set ranks = p.ranks || r.rk
    from (select id, rank() over (order by score desc) rk from public.kv_players where game_id = p_game) r
   where p.id = r.id;

  select id into new_leader from public.kv_players where game_id = p_game order by score desc, created_at limit 1;
  update public.kv_games set state = 'reveal', paused_at = null,
    leader_changed = (g.leader_id is not null and new_leader is distinct from g.leader_id),
    leader_id = new_leader
   where id = p_game;
end $$;

-- Automaatne hindamine, kui aeg on läbi või kõik on vastanud.
create or replace function public.kv__maybe_score(p_game uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare g public.kv_games; q public.kv_questions; n_players int; n_ans int;
begin
  select * into g from public.kv_games where id = p_game;
  if g.state <> 'question' or g.paused_at is not null then return; end if;
  select * into q from public.kv_questions where game_id = p_game and idx = g.cur_idx;
  select count(*) into n_players from public.kv_players where game_id = p_game;
  select count(*) into n_ans from public.kv_answers where question_id = q.id;
  if clock_timestamp() > g.q_started_at + make_interval(secs => q.time_limit + 1)
     or (n_players > 0 and n_ans >= n_players) then
    perform public.kv__score(p_game);
  end if;
end $$;

create or replace function public.kv__board(p_game uuid, p_limit int)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(x order by (x->>'rank')::int, x->>'name'), '[]'::jsonb) from (
    select jsonb_build_object('id', id, 'name', name, 'score', score, 'streak', streak,
      'last_points', last_points, 'last_joker', last_joker,
      'rank', rank() over (order by score desc),
      'prev_rank', case when array_length(ranks,1) >= 2 then ranks[array_length(ranks,1)-1] end) x
    from public.kv_players where game_id = p_game
    order by score desc, created_at limit p_limit
  ) s;
$$;

create or replace function public.kv__awards(p_game uuid)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'fastest', (select jsonb_build_object('name', name, 'value', round(correct_ms_sum::numeric / correct_count / 1000, 2))
                  from public.kv_players where game_id = p_game and correct_count > 0
                  order by correct_ms_sum::numeric / correct_count limit 1),
    'streak', (select jsonb_build_object('name', name, 'value', best_streak)
                  from public.kv_players where game_id = p_game and best_streak >= 2
                  order by best_streak desc, score desc limit 1),
    'comeback', (select jsonb_build_object('name', name, 'value', w - f) from (
                  select name, score, (select max(x) from unnest(ranks) x) w, ranks[array_length(ranks,1)] f
                    from public.kv_players where game_id = p_game and array_length(ranks,1) >= 2) s
                  where w - f > 0 order by w - f desc, score desc limit 1),
    'joker', (select jsonb_build_object('name', p.name, 'value', a.points)
                  from public.kv_answers a join public.kv_players p on p.id = a.player_id
                  where a.game_id = p_game and a.joker and a.points > 0 order by a.points desc limit 1),
    'sharp', (select jsonb_build_object('name', name, 'value', correct_count)
                  from public.kv_players where game_id = p_game and correct_count > 0
                  order by correct_count desc, score desc limit 1)
  );
$$;

create or replace function public.kv__questions_json(p_game uuid)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('qtype', qtype, 'text', text, 'image_url', image_url,
    'answers', answers, 'correct', correct, 'num_answer', num_answer, 'num_min', num_min, 'num_max', num_max,
    'time_limit', time_limit) order by idx), '[]'::jsonb)
  from public.kv_questions where game_id = p_game;
$$;

-- ---------------------------------------------------------------
-- Avalikud RPC-d
-- ---------------------------------------------------------------
create or replace function public.kv_create(p_title text, p_pin text, p_mode text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_code text;
begin
  if coalesce(btrim(p_title), '') = '' or length(p_title) > 80 then return jsonb_build_object('ok', false, 'error', 'Sisesta mängu nimi (kuni 80 märki)'); end if;
  if p_pin !~ '^\d{4}$' then return jsonb_build_object('ok', false, 'error', 'Juhi PIN peab olema 4 numbrit'); end if;
  if p_mode not in ('oma','film') then p_mode := 'oma'; end if;
  loop
    v_code := (100000 + floor(random() * 900000))::int::text;
    exit when not exists (select 1 from public.kv_games where code = v_code);
  end loop;
  insert into public.kv_games (code, title, mode, host_pin_hash) values (v_code, btrim(p_title), p_mode, crypt(p_pin, gen_salt('bf')));
  return jsonb_build_object('ok', true, 'code', v_code);
end $$;

-- Juhi sisselogimine / küsimuste lugemine redaktorisse.
create or replace function public.kv_host_get(p_code text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a jsonb; g public.kv_games;
begin
  a := public.kv__host_auth(p_code, p_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into g from public.kv_games where id = (a->>'game_id')::uuid;
  return jsonb_build_object('ok', true, 'code', g.code, 'title', g.title, 'mode', g.mode, 'state', g.state,
    'questions', public.kv__questions_json(g.id));
end $$;

-- Küsimuste salvestamine (asendab kogu nimekirja). Ainult lobby/lõpu olekus.
create or replace function public.kv_host_save(p_code text, p_pin text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a jsonb; g public.kv_games; q jsonb; i int := 0; v_type text; v_ans text[]; v_cor int; v_tl int; n int;
begin
  a := public.kv__host_auth(p_code, p_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into g from public.kv_games where id = (a->>'game_id')::uuid for update;
  if g.state not in ('lobby','ended') then return jsonb_build_object('ok', false, 'error', 'Mäng käib — küsimusi saab muuta enne algust või pärast lõppu'); end if;
  if jsonb_typeof(p_questions) <> 'array' or jsonb_array_length(p_questions) > 60 then
    return jsonb_build_object('ok', false, 'error', 'Kuni 60 küsimust');
  end if;
  -- valideerimine
  for q in select * from jsonb_array_elements(p_questions) loop
    i := i + 1;
    v_type := coalesce(q->>'qtype', 'valik');
    if v_type not in ('valik','oigevale','number','kes') then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: tundmatu tüüp', i)); end if;
    if coalesce(btrim(q->>'text'), '') = '' or length(q->>'text') > 300 then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: tekst puudu või liiga pikk', i)); end if;
    if v_type = 'valik' then
      select array_agg(btrim(x)) into v_ans from jsonb_array_elements_text(coalesce(q->'answers','[]'::jsonb)) x where btrim(x) <> '';
      n := coalesce(array_length(v_ans,1),0);
      v_cor := (q->>'correct')::int;
      if n < 2 or n > 4 then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: vaja 2–4 vastust', i)); end if;
      if v_cor is null or v_cor < 0 or v_cor >= n then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: märgi õige vastus', i)); end if;
    elsif v_type = 'oigevale' then
      if (q->>'correct') is null or (q->>'correct')::int not in (0,1) then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: märgi, kas õige või vale', i)); end if;
    elsif v_type = 'number' then
      if (q->>'num_answer') is null then return jsonb_build_object('ok', false, 'error', format('Küsimus %s: sisesta õige number', i)); end if;
    end if;
  end loop;
  delete from public.kv_questions where game_id = g.id;
  i := 0;
  for q in select * from jsonb_array_elements(p_questions) loop
    v_type := coalesce(q->>'qtype', 'valik');
    v_tl := least(120, greatest(5, coalesce((q->>'time_limit')::int, 20)));
    if v_type = 'valik' then
      select array_agg(left(btrim(x), 120)) into v_ans from jsonb_array_elements_text(q->'answers') x where btrim(x) <> '';
    else v_ans := null; end if;
    insert into public.kv_questions (game_id, idx, qtype, text, image_url, answers, correct, num_answer, num_min, num_max, time_limit)
    values (g.id, i, v_type, btrim(q->>'text'), nullif(left(btrim(coalesce(q->>'image_url','')), 500), ''), v_ans,
      case when v_type in ('valik','oigevale') then (q->>'correct')::int end,
      case when v_type = 'number' then (q->>'num_answer')::numeric end,
      case when v_type = 'number' then nullif(q->>'num_min','')::numeric end,
      case when v_type = 'number' then nullif(q->>'num_max','')::numeric end,
      v_tl);
    i := i + 1;
  end loop;
  if coalesce(btrim(p_title), '') <> '' then update public.kv_games set title = left(btrim(p_title), 80) where id = g.id; end if;
  return jsonb_build_object('ok', true, 'count', i);
end $$;

-- Küsimuste kopeerimine teisest (oma) mängust — korduvkasutuseks.
create or replace function public.kv_host_copy(p_code text, p_pin text, p_src_code text, p_src_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a jsonb; b jsonb;
begin
  a := public.kv__host_auth(p_code, p_pin);
  if not (a->>'ok')::boolean then return a; end if;
  b := public.kv__host_auth(p_src_code, p_src_pin);
  if not (b->>'ok')::boolean then return jsonb_build_object('ok', false, 'error', 'Lähtemäng: ' || (b->>'error')); end if;
  return jsonb_build_object('ok', true, 'questions', public.kv__questions_json((b->>'game_id')::uuid));
end $$;

-- Juhi toimingud: next | pause | resume | reveal | board | end | restart | kick
create or replace function public.kv_host_action(p_code text, p_pin text, p_action text, p_arg text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a jsonb; g public.kv_games; q public.kv_questions; n int; v_opts text[];
begin
  a := public.kv__host_auth(p_code, p_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into g from public.kv_games where id = (a->>'game_id')::uuid for update;
  select count(*) into n from public.kv_questions where game_id = g.id;

  if p_action = 'next' then
    if g.state = 'question' then return jsonb_build_object('ok', false, 'error', 'Küsimus on veel pooleli'); end if;
    if g.state = 'ended' then return jsonb_build_object('ok', false, 'error', 'Mäng on läbi — alusta uuesti'); end if;
    if n = 0 then return jsonb_build_object('ok', false, 'error', 'Lisa enne küsimusi'); end if;
    if g.cur_idx + 1 >= n then
      update public.kv_games set state = 'ended' where id = g.id;
      return jsonb_build_object('ok', true, 'state', 'ended');
    end if;
    select * into q from public.kv_questions where game_id = g.id and idx = g.cur_idx + 1;
    v_opts := case q.qtype
      when 'valik' then q.answers
      when 'oigevale' then array['Õige','Vale']
      when 'kes' then (select array_agg(name order by lower(name)) from public.kv_players where game_id = g.id)
      else null end;
    if q.qtype = 'kes' and coalesce(array_length(v_opts,1),0) < 2 then
      return jsonb_build_object('ok', false, 'error', '„Kes meist“ küsimuseks on vaja vähemalt 2 mängijat');
    end if;
    update public.kv_games set state = 'question', cur_idx = g.cur_idx + 1, q_started_at = clock_timestamp(),
      q_options = v_opts, leader_changed = false, paused_at = null where id = g.id;
  elsif p_action = 'pause' then
    if g.state = 'question' and g.paused_at is null then update public.kv_games set paused_at = clock_timestamp() where id = g.id; end if;
  elsif p_action = 'resume' then
    if g.paused_at is not null then
      update public.kv_games set q_started_at = q_started_at + (clock_timestamp() - paused_at), paused_at = null where id = g.id;
    end if;
  elsif p_action = 'reveal' then
    perform public.kv__score(g.id);
  elsif p_action = 'board' then
    if g.state = 'reveal' then update public.kv_games set state = 'board' where id = g.id; end if;
  elsif p_action = 'end' then
    if g.state = 'question' then perform public.kv__score(g.id); end if;
    update public.kv_games set state = 'ended', paused_at = null where id = g.id;
  elsif p_action = 'restart' then
    delete from public.kv_answers where game_id = g.id;
    delete from public.kv_reactions where game_id = g.id;
    update public.kv_players set score = 0, streak = 0, best_streak = 0, joker_used = false, correct_count = 0,
      correct_ms_sum = 0, ranks = '{}', last_points = null, last_correct = null, last_joker = null where game_id = g.id;
    update public.kv_games set state = 'lobby', cur_idx = -1, q_started_at = null, q_options = null, paused_at = null,
      leader_id = null, leader_changed = false where id = g.id;
  elsif p_action = 'kick' then
    delete from public.kv_players where game_id = g.id and id = p_arg::uuid;
  else
    return jsonb_build_object('ok', false, 'error', 'Tundmatu toiming');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Mängija liitumine / tagasitulek sama nime ja võtmega (telefoni värskendus).
create or replace function public.kv_join(p_code text, p_name text, p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare g public.kv_games; p public.kv_players; v_name text; v_hash text; cnt int;
begin
  select * into g from public.kv_games where code = p_code;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  v_name := regexp_replace(btrim(coalesce(p_name,'')), '\s+', ' ', 'g');
  if v_name = '' or length(v_name) > 20 then return jsonb_build_object('ok', false, 'error', 'Nimi peab olema 1–20 märki'); end if;
  if coalesce(length(p_token),0) < 16 then return jsonb_build_object('ok', false, 'error', 'Vigane võti'); end if;
  v_hash := encode(digest(p_token, 'sha256'), 'hex');
  select * into p from public.kv_players where game_id = g.id and lower(name) = lower(v_name);
  if found then
    if p.token_hash = v_hash then return jsonb_build_object('ok', true, 'player_id', p.id, 'name', p.name, 'rejoined', true); end if;
    return jsonb_build_object('ok', false, 'error', 'See nimi on juba võetud — vali teine');
  end if;
  if g.state = 'ended' then return jsonb_build_object('ok', false, 'error', 'Mäng on juba läbi'); end if;
  select count(*) into cnt from public.kv_players where game_id = g.id;
  if cnt >= 60 then return jsonb_build_object('ok', false, 'error', 'Mäng on täis'); end if;
  insert into public.kv_players (game_id, name, token_hash, ranks)
    values (g.id, v_name, v_hash, case when g.cur_idx >= 0 then array[cnt + 1] else '{}' end)
    returning * into p;
  return jsonb_build_object('ok', true, 'player_id', p.id, 'name', p.name, 'rejoined', false);
end $$;

create or replace function public.kv_answer(p_code text, p_player uuid, p_token text, p_choice int, p_num numeric, p_joker boolean)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p public.kv_players; g public.kv_games; q public.kv_questions; v_ms int; v_joker boolean;
begin
  p := public.kv__player(p_code, p_player, p_token);
  if p.id is null then return jsonb_build_object('ok', false, 'error', 'Liitu mänguga uuesti'); end if;
  select * into g from public.kv_games where id = p.game_id;
  if g.state <> 'question' then return jsonb_build_object('ok', false, 'error', 'Vastamise aeg on läbi'); end if;
  if g.paused_at is not null then return jsonb_build_object('ok', false, 'error', 'Mäng on pausil ⏸'); end if;
  select * into q from public.kv_questions where game_id = g.id and idx = g.cur_idx;
  v_ms := (extract(epoch from (clock_timestamp() - g.q_started_at)) * 1000)::int;
  if v_ms > q.time_limit * 1000 + 1500 then
    perform public.kv__maybe_score(g.id);
    return jsonb_build_object('ok', false, 'error', 'Liiga hilja!');
  end if;
  if q.qtype = 'number' then
    if p_num is null then return jsonb_build_object('ok', false, 'error', 'Sisesta number'); end if;
  elsif p_choice is null or p_choice < 0 or p_choice >= coalesce(array_length(g.q_options,1),0) then
    return jsonb_build_object('ok', false, 'error', 'Vali vastus');
  end if;
  v_joker := coalesce(p_joker, false) and not p.joker_used;
  begin
    insert into public.kv_answers (player_id, question_id, game_id, choice, num_value, ms, joker)
      values (p.id, q.id, g.id, case when q.qtype = 'number' then null else p_choice end,
              case when q.qtype = 'number' then p_num end, least(v_ms, q.time_limit * 1000), v_joker);
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'Oled juba vastanud');
  end;
  if v_joker then update public.kv_players set joker_used = true where id = p.id; end if;
  perform public.kv__maybe_score(g.id);
  return jsonb_build_object('ok', true, 'joker', v_joker);
end $$;

create or replace function public.kv_react(p_code text, p_player uuid, p_token text, p_emoji text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p public.kv_players;
begin
  if p_emoji not in ('😂','🔥','😱','👏','🤯','😭','💩','❤️') then return jsonb_build_object('ok', false, 'error', 'Tundmatu emoji'); end if;
  p := public.kv__player(p_code, p_player, p_token);
  if p.id is null then return jsonb_build_object('ok', false, 'error', 'Liitu mänguga uuesti'); end if;
  if p.last_react_at is not null and p.last_react_at > clock_timestamp() - interval '700 milliseconds' then
    return jsonb_build_object('ok', false, 'error', 'Rahu!');
  end if;
  update public.kv_players set last_react_at = clock_timestamp() where id = p.id;
  insert into public.kv_reactions (game_id, emoji, name) values (p.game_id, p_emoji, p.name);
  delete from public.kv_reactions where game_id = p.game_id and created_at < now() - interval '2 minutes';
  return jsonb_build_object('ok', true);
end $$;

-- Mängu olek (kõik ekraanid pollivad seda ~1 s tagant).
-- Õige vastus tuleb välja alles pärast küsimuse lõppu.
create or replace function public.kv_state(p_code text, p_player uuid default null, p_token text default null, p_since bigint default 0)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare g public.kv_games; q public.kv_questions; p public.kv_players; res jsonb; n int; v_rem int;
        my_ans public.kv_answers; dist jsonb; v_rank int; nplayers int;
begin
  select * into g from public.kv_games where code = p_code;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  if g.state = 'question' then
    perform public.kv__maybe_score(g.id);
    select * into g from public.kv_games where id = g.id;
  end if;
  select count(*) into n from public.kv_questions where game_id = g.id;
  select count(*) into nplayers from public.kv_players where game_id = g.id;
  res := jsonb_build_object('ok', true, 'title', g.title, 'mode', g.mode, 'state', g.state, 'idx', g.cur_idx,
    'total', n, 'player_count', nplayers, 'leader_changed', g.leader_changed, 'paused', g.paused_at is not null);

  if g.state = 'lobby' then
    res := res || jsonb_build_object('players', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by created_at), '[]') from public.kv_players where game_id = g.id));
  end if;

  if g.state in ('question','reveal','board') and g.cur_idx >= 0 then
    select * into q from public.kv_questions where game_id = g.id and idx = g.cur_idx;
    v_rem := greatest(0, (q.time_limit * 1000 - extract(epoch from (coalesce(g.paused_at, clock_timestamp()) - g.q_started_at)) * 1000)::int);
    res := res || jsonb_build_object(
      'question', jsonb_build_object('qtype', q.qtype, 'text', q.text, 'image_url', q.image_url, 'options', to_jsonb(g.q_options),
                    'time_limit', q.time_limit, 'num_min', q.num_min, 'num_max', q.num_max),
      'remaining_ms', case when g.state = 'question' then v_rem else 0 end,
      'answered', (select count(*) from public.kv_answers where question_id = q.id));
    if g.state in ('reveal','board') then
      if q.qtype = 'number' then
        dist := jsonb_build_object('closest', (select coalesce(jsonb_agg(jsonb_build_object('name', pl.name, 'value', a.num_value, 'points', a.points) order by abs(a.num_value - q.num_answer), a.ms), '[]')
                  from (select * from public.kv_answers where question_id = q.id order by abs(num_value - q.num_answer), ms limit 5) a join public.kv_players pl on pl.id = a.player_id),
                'avg', (select round(avg(num_value), 1) from public.kv_answers where question_id = q.id));
      else
        dist := jsonb_build_object('counts', (select coalesce(jsonb_agg(c order by i), '[]') from (
                  select i, (select count(*) from public.kv_answers where question_id = q.id and choice = i) c
                    from generate_series(0, coalesce(array_length(g.q_options,1),0) - 1) i) s));
      end if;
      res := res || jsonb_build_object('reveal', dist || jsonb_build_object(
        'correct', case when q.qtype in ('valik','oigevale') then q.correct end,
        'num_answer', q.num_answer,
        'winners', case when q.qtype = 'kes' then (select coalesce(jsonb_agg(distinct choice), '[]') from public.kv_answers a
                     where question_id = q.id and a.correct) end,
        'fastest', (select jsonb_build_object('name', pl.name, 'ms', a.ms) from public.kv_answers a join public.kv_players pl on pl.id = a.player_id
                     where a.question_id = q.id and a.correct order by a.ms limit 1)));
    end if;
  end if;

  if g.state in ('reveal','board','ended') then
    res := res || jsonb_build_object('board', public.kv__board(g.id, case when g.state = 'reveal' then 5 else 10 end));
  end if;
  if g.state = 'ended' then
    res := res || jsonb_build_object('awards', public.kv__awards(g.id));
  end if;

  if p_player is not null then
    p := public.kv__player(p_code, p_player, p_token);
    if p.id is null then
      res := res || jsonb_build_object('me', null, 'kicked', true);
    else
      select count(*) + 1 into v_rank from public.kv_players where game_id = g.id and score > p.score;
      if q.id is not null then select * into my_ans from public.kv_answers where player_id = p.id and question_id = q.id; end if;
      res := res || jsonb_build_object('me', jsonb_build_object('name', p.name, 'score', p.score, 'rank', v_rank,
        'streak', p.streak, 'joker_used', p.joker_used, 'answered', my_ans.player_id is not null,
        'my_choice', my_ans.choice, 'my_num', my_ans.num_value, 'my_joker', my_ans.joker,
        'last_points', p.last_points, 'last_correct', p.last_correct, 'last_joker', p.last_joker));
    end if;
  else
    res := res || jsonb_build_object('reactions', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'emoji', emoji, 'name', name) order by id), '[]')
      from public.kv_reactions where game_id = g.id and id > coalesce(p_since, 0) and created_at > now() - interval '8 seconds'));
  end if;
  return res;
end $$;

-- ---------------------------------------------------------------
-- Õigused
-- ---------------------------------------------------------------
revoke all on function public.kv__host_auth(text, text) from public, anon, authenticated;
revoke all on function public.kv__player(text, uuid, text) from public, anon, authenticated;
revoke all on function public.kv__score(uuid) from public, anon, authenticated;
revoke all on function public.kv__maybe_score(uuid) from public, anon, authenticated;
revoke all on function public.kv__board(uuid, int) from public, anon, authenticated;
revoke all on function public.kv__awards(uuid) from public, anon, authenticated;
revoke all on function public.kv__questions_json(uuid) from public, anon, authenticated;

grant execute on function public.kv_create(text, text, text) to anon, authenticated;
grant execute on function public.kv_host_get(text, text) to anon, authenticated;
grant execute on function public.kv_host_save(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.kv_host_copy(text, text, text, text) to anon, authenticated;
grant execute on function public.kv_host_action(text, text, text, text) to anon, authenticated;
grant execute on function public.kv_join(text, text, text) to anon, authenticated;
grant execute on function public.kv_answer(text, uuid, text, int, numeric, boolean) to anon, authenticated;
grant execute on function public.kv_react(text, uuid, text, text) to anon, authenticated;
grant execute on function public.kv_state(text, uuid, text, bigint) to anon, authenticated;

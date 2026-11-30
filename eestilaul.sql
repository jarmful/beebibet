-- NB: punktisüsteem on uuendatud failis eestilaul_ranking.sql (kõik kohad, karistuspunktid).
-- Eesti Laul ennustusmäng — tabelid, RLS ja RPC funktsioonid
-- Käivita samas Supabase projektis, mida kasutavad teised beebibet mängud.
-- Skript on idempotentne — seda võib ohutult mitu korda käivitada.
--
-- Eesti Laul 2027 (allikad, nov 2026):
--   ERR: https://news.err.ee/1610209894/all-12-eesti-laul-2027-competing-songs-and-music-videos-released
--   ERR reeglid: https://eeter.err.ee/1610119966
--   Finaal: laupäev, 30. jaanuar 2027, Unibet Arena, Tallinn.
--   Poolfinaale ei ole — üks finaalkonserd 12 looga.
--   1. voor: žürii 50% + televote 50% → 3 lugu superfinaali.
--   Superfinaal: võitja 100% televote'iga.
--
-- Turvalisus nagu Jõuluvana loosil: RLS sees, anon/authenticated
-- tabelitele ligipääsu pole. Kõik käib läbi SECURITY DEFINER RPC-de.
-- PIN-id on bcrypt-räsina (pgcrypto). 5 valet katset = 15 min lukk.
-- Enne lukku ei tagasta ükski avalik RPC teiste ennustusi.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------
-- Tabelid
-- ---------------------------------------------------------------
create table if not exists public.el_events (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  title text not null,
  admin_pin_hash text not null,
  admin_failed int not null default 0,
  admin_locked_until timestamptz,
  lock_at timestamptz not null,
  locked_at timestamptz,
  has_superfinal boolean not null default true,
  winner_id uuid,
  place2_id uuid,
  place3_id uuid,
  superfinal_ids uuid[],
  results_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.el_entries (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.el_events(id) on delete cascade,
  artist text not null,
  song text not null,
  sort_order int not null default 0,
  created_at timestamptz not null default clock_timestamp()
);

create unique index if not exists el_entries_event_artist_song
  on public.el_entries (event_id, lower(artist), lower(song));
create index if not exists el_entries_event_id on public.el_entries (event_id);

do $$ begin
  alter table public.el_events
    add constraint el_events_winner_fk foreign key (winner_id) references public.el_entries(id) on delete set null;
exception when duplicate_object then null;
end $$;
do $$ begin
  alter table public.el_events
    add constraint el_events_place2_fk foreign key (place2_id) references public.el_entries(id) on delete set null;
exception when duplicate_object then null;
end $$;
do $$ begin
  alter table public.el_events
    add constraint el_events_place3_fk foreign key (place3_id) references public.el_entries(id) on delete set null;
exception when duplicate_object then null;
end $$;

create table if not exists public.el_players (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.el_events(id) on delete cascade,
  name text not null,
  pin_hash text,
  failed int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default clock_timestamp()
);

create unique index if not exists el_players_event_name
  on public.el_players (event_id, lower(name));
create index if not exists el_players_event_id on public.el_players (event_id);

create table if not exists public.el_bonus_questions (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.el_events(id) on delete cascade,
  prompt text not null,
  kind text not null check (kind in ('entry', 'yesno', 'number', 'choice')),
  options jsonb,
  official_answer jsonb,
  sort_order int not null default 0,
  created_at timestamptz not null default clock_timestamp()
);

create index if not exists el_bonus_questions_event_id on public.el_bonus_questions (event_id);

create table if not exists public.el_picks (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.el_events(id) on delete cascade,
  player_id uuid not null unique references public.el_players(id) on delete cascade,
  winner_id uuid references public.el_entries(id) on delete set null,
  place2_id uuid references public.el_entries(id) on delete set null,
  place3_id uuid references public.el_entries(id) on delete set null,
  superfinal_ids uuid[],
  bonus_answers jsonb not null default '{}'::jsonb,
  points int,
  breakdown jsonb,
  submitted_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists el_picks_event_id on public.el_picks (event_id);

create table if not exists public.el_ratings (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.el_events(id) on delete cascade,
  player_id uuid not null references public.el_players(id) on delete cascade,
  entry_id uuid not null references public.el_entries(id) on delete cascade,
  score int not null check (score between 1 and 10),
  updated_at timestamptz not null default now(),
  unique (player_id, entry_id)
);

create index if not exists el_ratings_event_entry on public.el_ratings (event_id, entry_id);

alter table public.el_events enable row level security;
alter table public.el_entries enable row level security;
alter table public.el_players enable row level security;
alter table public.el_bonus_questions enable row level security;
alter table public.el_picks enable row level security;
alter table public.el_ratings enable row level security;

revoke all on table public.el_events from anon, authenticated;
revoke all on table public.el_entries from anon, authenticated;
revoke all on table public.el_players from anon, authenticated;
revoke all on table public.el_bonus_questions from anon, authenticated;
revoke all on table public.el_picks from anon, authenticated;
revoke all on table public.el_ratings from anon, authenticated;

-- ---------------------------------------------------------------
-- Sisemised abifunktsioonid (EI ole avalikud)
-- ---------------------------------------------------------------

create or replace function public.el__check_player_pin(p_id uuid, p_pin text)
returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare r public.el_players;
begin
  select * into r from public.el_players where id = p_id for update;
  if not found then return 'Osalejat ei leitud'; end if;
  if r.locked_until is not null and r.locked_until > now() then
    return 'Liiga palju valesid katseid — proovi 15 minuti pärast uuesti';
  end if;
  if r.pin_hash is null then
    return 'Sul pole veel PIN-i';
  end if;
  if r.pin_hash = crypt(p_pin, r.pin_hash) then
    update public.el_players set failed = 0, locked_until = null where id = p_id;
    return null;
  end if;
  if r.failed + 1 >= 5 then
    update public.el_players set failed = 0, locked_until = now() + interval '15 minutes' where id = p_id;
  else
    update public.el_players set failed = r.failed + 1 where id = p_id;
  end if;
  return 'Vale PIN';
end $$;

create or replace function public.el__admin_auth(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.el_events;
begin
  select * into ev from public.el_events where code = p_code for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  if ev.admin_locked_until is not null and ev.admin_locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju valesid katseid — proovi 15 minuti pärast uuesti');
  end if;
  if ev.admin_pin_hash = crypt(coalesce(p_admin_pin, ''), ev.admin_pin_hash) then
    update public.el_events set admin_failed = 0, admin_locked_until = null where id = ev.id;
    return jsonb_build_object('ok', true, 'event_id', ev.id);
  end if;
  if ev.admin_failed + 1 >= 5 then
    update public.el_events set admin_failed = 0, admin_locked_until = now() + interval '15 minutes' where id = ev.id;
  else
    update public.el_events set admin_failed = ev.admin_failed + 1 where id = ev.id;
  end if;
  return jsonb_build_object('ok', false, 'error', 'Vale admin PIN');
end $$;

create or replace function public.el__is_locked(p_event uuid)
returns boolean
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce((select locked_at is not null or now() >= lock_at
                     from public.el_events where id = p_event), true);
$$;

create or replace function public.el__same_set(a uuid[], b uuid[])
returns boolean
language sql immutable
set search_path = public
as $$
  select coalesce(a, '{}') @> coalesce(b, '{}') and coalesce(b, '{}') @> coalesce(a, '{}')
     and coalesce(array_length(a, 1), 0) = coalesce(array_length(b, 1), 0);
$$;

create or replace function public.el__entries_json(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id, 'artist', artist, 'song', song, 'sort_order', sort_order)
           order by sort_order, created_at, artist), '[]'::jsonb)
    from public.el_entries where event_id = p_event;
$$;

create or replace function public.el__bonuses_json(p_event uuid, p_include_official boolean)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id,
           'prompt', prompt,
           'kind', kind,
           'options', options,
           'official_answer', case when p_include_official then official_answer else null end,
           'has_official', official_answer is not null,
           'sort_order', sort_order)
           order by sort_order, created_at), '[]'::jsonb)
    from public.el_bonus_questions where event_id = p_event;
$$;

create or replace function public.el__roster(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', p.name,
           'submitted', k.player_id is not null)
           order by p.created_at, p.name), '[]'::jsonb)
    from public.el_players p
    left join public.el_picks k on k.player_id = p.id
   where p.event_id = p_event;
$$;

create or replace function public.el__picks_public(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', p.name,
           'winner_id', k.winner_id,
           'place2_id', k.place2_id,
           'place3_id', k.place3_id,
           'superfinal_ids', to_jsonb(k.superfinal_ids),
           'bonus_answers', k.bonus_answers,
           'points', k.points,
           'breakdown', k.breakdown,
           'submitted_at', k.submitted_at)
           order by k.points desc nulls last, k.submitted_at, p.created_at), '[]'::jsonb)
    from public.el_picks k
    join public.el_players p on p.id = k.player_id
   where k.event_id = p_event;
$$;

create or replace function public.el__ratings_summary(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'entry_id', entry_id,
           'avg', avg,
           'count', cnt)
           order by avg desc, cnt desc), '[]'::jsonb)
    from (
      select entry_id, round(avg(score)::numeric, 2) as avg, count(*)::int as cnt
        from public.el_ratings
       where event_id = p_event
       group by entry_id
    ) s;
$$;

create or replace function public.el__winner_votes(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'entry_id', winner_id, 'count', n)
           order by n desc), '[]'::jsonb)
    from (
      select winner_id, count(*)::int as n
        from public.el_picks
       where event_id = p_event and winner_id is not null
       group by winner_id
    ) s;
$$;

create or replace function public.el__seed_2027(p_event uuid)
returns void
language plpgsql security definer set search_path = public, extensions
as $$
declare rec record; i int := 0;
begin
  for rec in
    select * from (values
      (1,  'Daniel Levi',                       'Dust'),
      (2,  'Jaagup Tuisk ja Wanda',             'Kesk öö musta merd'),
      (3,  'Johanna Elise',                     'Getaway Car'),
      (4,  'Kerli Kivilaan',                    'When the World Is Over'),
      (5,  'Laura',                             'Metsapiiga'),
      (6,  'M Els x J-Run',                     'Hush Hush'),
      (7,  'Ollie',                             'Sad Every Day'),
      (8,  'Pale Alison x Minimal Wind',        'Superhuman'),
      (9,  'Panørama, Vemka ja Hans Markus',    'Reflection'),
      (10, 'Rita Ray',                          'Don''t You Agree'),
      (11, 'Zetod feat. Hellika',               'Kipõ-kipõ'),
      (12, 'Traffic',                           'Laava')
    ) as t(ord, artist, song)
  loop
    i := rec.ord;
    insert into public.el_entries (event_id, artist, song, sort_order)
      values (p_event, rec.artist, rec.song, rec.ord)
      on conflict (event_id, lower(artist), lower(song)) do nothing;
  end loop;

  if not exists (select 1 from public.el_bonus_questions where event_id = p_event) then
    insert into public.el_bonus_questions (event_id, prompt, kind, sort_order) values
      (p_event, 'Kes jääb viimaseks?', 'entry', 1),
      (p_event, 'Kas võidulaul on eesti keeles?', 'yesno', 2),
      (p_event, 'Mitmendana õhtul esineb võitja? (esinemisjärjekord 1–12)', 'number', 3);
  end if;
end $$;

create or replace function public.el__score_event(p_event uuid)
returns void
language plpgsql security definer set search_path = public, extensions
as $$
declare
  ev public.el_events;
  pk public.el_picks;
  bq public.el_bonus_questions;
  pts int;
  bd jsonb;
  top3 uuid[];
  sid uuid;
  ans jsonb;
  official jsonb;
  d numeric;
  addp int;
begin
  select * into ev from public.el_events where id = p_event;
  if not found then return; end if;
  top3 := array_remove(array[ev.winner_id, ev.place2_id, ev.place3_id], null);

  for pk in select * from public.el_picks where event_id = p_event loop
    pts := 0;
    bd := '[]'::jsonb;

    if ev.superfinal_ids is not null and coalesce(array_length(ev.superfinal_ids, 1), 0) > 0 then
      if pk.superfinal_ids is not null then
        foreach sid in array pk.superfinal_ids loop
          if sid = any(ev.superfinal_ids) then
            pts := pts + 6;
            bd := bd || jsonb_build_array(jsonb_build_object('key','superfinal','label','Õige superfinalist','points',6,'entry_id',sid));
          end if;
        end loop;
      end if;
    end if;

    if ev.winner_id is not null and pk.winner_id = ev.winner_id then
      pts := pts + 20;
      bd := bd || jsonb_build_array(jsonb_build_object('key','winner','label','Õige võitja','points',20,'entry_id',pk.winner_id));
    end if;

    if ev.place2_id is not null then
      if pk.place2_id = ev.place2_id then
        pts := pts + 8;
        bd := bd || jsonb_build_array(jsonb_build_object('key','place2','label','Õige 2. koht','points',8,'entry_id',pk.place2_id));
      elsif pk.place2_id is not null and pk.place2_id = any(top3) then
        pts := pts + 3;
        bd := bd || jsonb_build_array(jsonb_build_object('key','place2_close','label','2. koht oli kolmikus, vale koht','points',3,'entry_id',pk.place2_id));
      end if;
    end if;

    if ev.place3_id is not null then
      if pk.place3_id = ev.place3_id then
        pts := pts + 8;
        bd := bd || jsonb_build_array(jsonb_build_object('key','place3','label','Õige 3. koht','points',8,'entry_id',pk.place3_id));
      elsif pk.place3_id is not null and pk.place3_id = any(top3) then
        pts := pts + 3;
        bd := bd || jsonb_build_array(jsonb_build_object('key','place3_close','label','3. koht oli kolmikus, vale koht','points',3,'entry_id',pk.place3_id));
      end if;
    end if;

    for bq in select * from public.el_bonus_questions where event_id = p_event and official_answer is not null
              order by sort_order, created_at loop
      official := bq.official_answer;
      ans := pk.bonus_answers -> bq.id::text;
      if ans is null or ans = 'null'::jsonb then continue; end if;
      addp := 0;
      if bq.kind = 'number' then
        if jsonb_typeof(ans) in ('number', 'string') and jsonb_typeof(official) in ('number', 'string') then
          d := abs((ans #>> '{}')::numeric - (official #>> '{}')::numeric);
          if d = 0 then addp := 8;
          elsif d <= 2 then addp := 5;
          elsif d <= 5 then addp := 3;
          elsif d <= 10 then addp := 1;
          end if;
        end if;
      elsif bq.kind = 'yesno' then
        if (ans = official) or ((ans #>> '{}') = (official #>> '{}')) then addp := 5; end if;
      elsif bq.kind = 'entry' then
        if (ans #>> '{}') = (official #>> '{}') then addp := 5; end if;
      elsif bq.kind = 'choice' then
        if (ans #>> '{}') = (official #>> '{}') then addp := 5; end if;
      end if;
      if addp > 0 then
        pts := pts + addp;
        bd := bd || jsonb_build_array(jsonb_build_object('key','bonus','label',bq.prompt,'points',addp,'question_id',bq.id));
      end if;
    end loop;

    update public.el_picks
       set points = pts, breakdown = bd
     where id = pk.id;
  end loop;
end $$;

create or replace function public.el__event_core(p_event uuid)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare ev public.el_events; locked boolean; has_results boolean;
begin
  select * into ev from public.el_events where id = p_event;
  if not found then return jsonb_build_object('ok', false, 'error', 'Mängu ei leitud'); end if;
  locked := ev.locked_at is not null or now() >= ev.lock_at;
  has_results := ev.winner_id is not null or ev.superfinal_ids is not null
                 or exists (select 1 from public.el_bonus_questions where event_id = ev.id and official_answer is not null);
  return jsonb_build_object(
    'ok', true,
    'title', ev.title,
    'code', ev.code,
    'lock_at', ev.lock_at,
    'locked_at', ev.locked_at,
    'locked', locked,
    'has_superfinal', ev.has_superfinal,
    'server_now', now(),
    'entries', public.el__entries_json(ev.id),
    'bonuses', public.el__bonuses_json(ev.id, locked),
    'roster', public.el__roster(ev.id),
    'results', case when locked and (ev.winner_id is not null or ev.place2_id is not null or ev.place3_id is not null or ev.superfinal_ids is not null)
      then jsonb_build_object(
        'winner_id', ev.winner_id,
        'place2_id', ev.place2_id,
        'place3_id', ev.place3_id,
        'superfinal_ids', to_jsonb(ev.superfinal_ids),
        'results_at', ev.results_at)
      else null end,
    'picks', case when locked then public.el__picks_public(ev.id) else null end,
    'ratings', case when locked then public.el__ratings_summary(ev.id) else null end,
    'winner_votes', case when locked then public.el__winner_votes(ev.id) else null end,
    'has_results', has_results and locked
  );
end $$;

-- ---------------------------------------------------------------
-- Avalikud RPC-d
-- ---------------------------------------------------------------

create or replace function public.el_create_event(p_title text, p_admin_pin text, p_lock_at timestamptz, p_seed_2027 boolean default true)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare v_code text; v_id uuid; v_lock timestamptz;
begin
  if btrim(coalesce(p_title, '')) = '' or length(btrim(p_title)) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta mängu nimi (kuni 80 märki)');
  end if;
  if coalesce(p_admin_pin, '') !~ '^\d{4}$' then
    return jsonb_build_object('ok', false, 'error', 'Admin PIN peab olema 4 numbrit');
  end if;
  v_lock := coalesce(p_lock_at, timestamptz '2027-01-30 18:30:00+02');
  loop
    v_code := (100000 + floor(random() * 900000))::int::text;
    exit when not exists (select 1 from public.el_events where code = v_code);
  end loop;
  insert into public.el_events (code, title, admin_pin_hash, lock_at)
    values (v_code, btrim(p_title), crypt(p_admin_pin, gen_salt('bf')), v_lock)
    returning id into v_id;
  if coalesce(p_seed_2027, true) then
    perform public.el__seed_2027(v_id);
  end if;
  return jsonb_build_object('ok', true, 'code', v_code, 'lock_at', v_lock);
end $$;

create or replace function public.el_event_info(p_code text)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare ev public.el_events;
begin
  select * into ev from public.el_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  return public.el__event_core(ev.id);
end $$;

create or replace function public.el_join(p_code text, p_name text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.el_events; p public.el_players; err text; v_name text; locked boolean;
begin
  v_name := btrim(coalesce(p_name, ''));
  if v_name = '' or length(v_name) > 40 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta nimi (kuni 40 märki)');
  end if;
  if coalesce(p_pin, '') !~ '^\d{4}$' then
    return jsonb_build_object('ok', false, 'error', 'PIN peab olema 4 numbrit');
  end if;
  select * into ev from public.el_events where code = btrim(coalesce(p_code, '')) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  locked := ev.locked_at is not null or now() >= ev.lock_at;

  select * into p from public.el_players where event_id = ev.id and lower(name) = lower(v_name);
  if found then
    if p.pin_hash is null then
      update public.el_players set pin_hash = crypt(p_pin, gen_salt('bf')), name = v_name where id = p.id;
    else
      err := public.el__check_player_pin(p.id, p_pin);
      if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;
    end if;
    return jsonb_build_object('ok', true, 'name', p.name, 'new', false);
  end if;

  if locked then
    return jsonb_build_object('ok', false, 'error', 'Ennustused on lukus — uusi osalejaid enam lisada ei saa');
  end if;
  if (select count(*) from public.el_players where event_id = ev.id) >= 80 then
    return jsonb_build_object('ok', false, 'error', 'Selles mängus on juba liiga palju osalejaid');
  end if;
  insert into public.el_players (event_id, name, pin_hash)
    values (ev.id, v_name, crypt(p_pin, gen_salt('bf')));
  return jsonb_build_object('ok', true, 'name', v_name, 'new', true);
end $$;

create or replace function public.el_me(p_code text, p_name text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.el_events; p public.el_players; err text; core jsonb; mypick public.el_picks;
  myratings jsonb;
begin
  select * into ev from public.el_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  select * into p from public.el_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sa ei ole selles mängus. Liitu esmalt oma nime ja PIN-iga.'); end if;
  err := public.el__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  core := public.el__event_core(ev.id);
  select * into mypick from public.el_picks where player_id = p.id;
  select coalesce(jsonb_object_agg(entry_id::text, score), '{}'::jsonb) into myratings
    from public.el_ratings where player_id = p.id;

  return core || jsonb_build_object(
    'me', jsonb_build_object(
      'name', p.name,
      'pick', case when mypick.id is not null then jsonb_build_object(
        'winner_id', mypick.winner_id,
        'place2_id', mypick.place2_id,
        'place3_id', mypick.place3_id,
        'superfinal_ids', to_jsonb(mypick.superfinal_ids),
        'bonus_answers', mypick.bonus_answers,
        'points', mypick.points,
        'breakdown', mypick.breakdown,
        'submitted_at', mypick.submitted_at
      ) else null end,
      'ratings', myratings
    )
  );
end $$;

create or replace function public.el_submit_picks(
  p_code text, p_name text, p_pin text,
  p_winner_id uuid, p_place2_id uuid, p_place3_id uuid,
  p_superfinal_ids uuid[], p_bonus_answers jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  ev public.el_events; p public.el_players; err text;
  ids uuid[]; sf uuid[]; n int; q public.el_bonus_questions; ans jsonb; v text;
begin
  select * into ev from public.el_events where code = btrim(coalesce(p_code, '')) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Ennustused on lukus — rohkem muuta ei saa');
  end if;
  select * into p from public.el_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Liitu esmalt mänguga'); end if;
  err := public.el__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  if p_winner_id is null or p_place2_id is null or p_place3_id is null then
    return jsonb_build_object('ok', false, 'error', 'Vali võitja ning 2. ja 3. koht');
  end if;
  if p_winner_id = p_place2_id or p_winner_id = p_place3_id or p_place2_id = p_place3_id then
    return jsonb_build_object('ok', false, 'error', 'Võitja, 2. ja 3. koht peavad olema kolm erinevat lugu');
  end if;

  perform 1 from public.el_entries where event_id = ev.id and id in (p_winner_id, p_place2_id, p_place3_id);
  if (select count(*) from public.el_entries where event_id = ev.id and id in (p_winner_id, p_place2_id, p_place3_id)) <> 3 then
    return jsonb_build_object('ok', false, 'error', 'Valitud lood ei kuulu sellesse mängu');
  end if;

  if ev.has_superfinal then
    select array_agg(distinct x) into sf from unnest(coalesce(p_superfinal_ids, '{}')) as x;
    n := coalesce(array_length(sf, 1), 0);
    if n <> 3 then
      return jsonb_build_object('ok', false, 'error', 'Vali täpselt 3 superfinalisti');
    end if;
    if (select count(*) from public.el_entries where event_id = ev.id and id = any(sf)) <> 3 then
      return jsonb_build_object('ok', false, 'error', 'Superfinalistid peavad olema selle mängu lood');
    end if;
    ids := array[p_winner_id, p_place2_id, p_place3_id];
    if not public.el__same_set(ids, sf) then
      return jsonb_build_object('ok', false, 'error', 'Võitja, 2. ja 3. koht peavad olema sinu kolm superfinalisti');
    end if;
  else
    sf := null;
  end if;

  -- boonusvastused: ainult olemasolevad küsimused, puhastatud
  declare cleaned jsonb := '{}'::jsonb; rec record;
  begin
    if p_bonus_answers is not null and jsonb_typeof(p_bonus_answers) = 'object' then
      for q in select * from public.el_bonus_questions where event_id = ev.id loop
        ans := p_bonus_answers -> q.id::text;
        if ans is null or ans = 'null'::jsonb then continue; end if;
        if q.kind = 'number' then
          v := ans #>> '{}';
          if v is null or v !~ '^-?[0-9]+(\.[0-9]+)?$' then
            return jsonb_build_object('ok', false, 'error', 'Boonusküsimus vajab numbrit: '||q.prompt);
          end if;
          cleaned := cleaned || jsonb_build_object(q.id::text, (v::numeric));
        elsif q.kind = 'yesno' then
          if jsonb_typeof(ans) = 'boolean' then
            cleaned := cleaned || jsonb_build_object(q.id::text, ans);
          elsif (ans #>> '{}') in ('true','false','jah','ei') then
            cleaned := cleaned || jsonb_build_object(q.id::text, ((ans #>> '{}') in ('true','jah')));
          else
            return jsonb_build_object('ok', false, 'error', 'Vasta jah või ei: '||q.prompt);
          end if;
        elsif q.kind = 'entry' then
          v := ans #>> '{}';
          if v is null or not exists (select 1 from public.el_entries where event_id = ev.id and id::text = v) then
            return jsonb_build_object('ok', false, 'error', 'Vali lugu boonusküsimusele: '||q.prompt);
          end if;
          cleaned := cleaned || jsonb_build_object(q.id::text, v);
        else
          v := btrim(ans #>> '{}');
          if v is null or v = '' or length(v) > 80 then
            return jsonb_build_object('ok', false, 'error', 'Vali vastus: '||q.prompt);
          end if;
          if q.options is not null and jsonb_typeof(q.options) = 'array'
             and not exists (select 1 from jsonb_array_elements_text(q.options) o where o = v) then
            return jsonb_build_object('ok', false, 'error', 'Vali üks antud vastusevariantidest: '||q.prompt);
          end if;
          cleaned := cleaned || jsonb_build_object(q.id::text, v);
        end if;
      end loop;
    end if;

    insert into public.el_picks (event_id, player_id, winner_id, place2_id, place3_id, superfinal_ids, bonus_answers, submitted_at, updated_at)
      values (ev.id, p.id, p_winner_id, p_place2_id, p_place3_id, sf, cleaned, now(), now())
      on conflict (player_id) do update set
        winner_id = excluded.winner_id,
        place2_id = excluded.place2_id,
        place3_id = excluded.place3_id,
        superfinal_ids = excluded.superfinal_ids,
        bonus_answers = excluded.bonus_answers,
        updated_at = now();
  end;

  return jsonb_build_object('ok', true);
end $$;

create or replace function public.el_rate(p_code text, p_name text, p_pin text, p_entry_id uuid, p_score int)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.el_events; p public.el_players; err text;
begin
  if p_score is null or p_score < 1 or p_score > 10 then
    return jsonb_build_object('ok', false, 'error', 'Hinne peab olema 1–10');
  end if;
  select * into ev from public.el_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  select * into p from public.el_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Liitu esmalt mänguga'); end if;
  err := public.el__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;
  if not exists (select 1 from public.el_entries where event_id = ev.id and id = p_entry_id) then
    return jsonb_build_object('ok', false, 'error', 'Sellist lugu selles mängus pole');
  end if;
  insert into public.el_ratings (event_id, player_id, entry_id, score, updated_at)
    values (ev.id, p.id, p_entry_id, p_score, now())
    on conflict (player_id, entry_id) do update set score = excluded.score, updated_at = now();
  return jsonb_build_object('ok', true, 'ratings', case when public.el__is_locked(ev.id)
    then public.el__ratings_summary(ev.id) else null end);
end $$;

create or replace function public.el_admin_status(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; core jsonb;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  core := public.el__event_core(ev.id);
  -- admin näeb alati ennustusi, ka enne lukku, ning boonuste ametlikke vastuseid
  return core || jsonb_build_object(
    'admin', true,
    'picks', public.el__picks_public(ev.id),
    'bonuses', public.el__bonuses_json(ev.id, true),
    'ratings', public.el__ratings_summary(ev.id)
  );
end $$;

create or replace function public.el_admin_set_lock(p_code text, p_admin_pin text, p_lock_at timestamptz)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.results_at is not null then
    return jsonb_build_object('ok', false, 'error', 'Tulemused on juba sisestatud — lukku enam muuta ei saa');
  end if;
  if p_lock_at is null then
    return jsonb_build_object('ok', false, 'error', 'Sisesta luku tähtaeg');
  end if;
  -- Kui automaatne tähtaeg on möödas, ei saa uut tulevikuaega panna ilma avamiseta.
  if ev.locked_at is not null then
    return jsonb_build_object('ok', false, 'error', 'Mäng on käsitsi lukustatud. Kasuta „Ava uuesti“, kui tahad tähtaega muuta.');
  end if;
  if now() >= ev.lock_at and p_lock_at > now() then
    return jsonb_build_object('ok', false, 'error', 'Tähtaeg on juba möödas. Kasuta „Ava uuesti“, kui tahad ennustused uuesti avada.');
  end if;
  update public.el_events set lock_at = p_lock_at where id = ev.id;
  return jsonb_build_object('ok', true, 'lock_at', p_lock_at, 'locked', ev.locked_at is not null or now() >= p_lock_at);
end $$;

create or replace function public.el_admin_lock_now(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  update public.el_events set locked_at = coalesce(locked_at, now()) where id = (a->>'event_id')::uuid
    returning * into ev;
  return jsonb_build_object('ok', true, 'locked', true, 'locked_at', ev.locked_at);
end $$;

create or replace function public.el_admin_reopen(p_code text, p_admin_pin text, p_lock_at timestamptz)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.results_at is not null or ev.winner_id is not null or ev.superfinal_ids is not null then
    return jsonb_build_object('ok', false, 'error', 'Tulemused on juba sisestatud — mängu ei saa uuesti avada. Tühista enne tulemused.');
  end if;
  if exists (select 1 from public.el_bonus_questions where event_id = ev.id and official_answer is not null) then
    return jsonb_build_object('ok', false, 'error', 'Tulemused on juba sisestatud — mängu ei saa uuesti avada.');
  end if;
  if p_lock_at is null or p_lock_at <= now() then
    return jsonb_build_object('ok', false, 'error', 'Uus luku tähtaeg peab olema tulevikus');
  end if;
  update public.el_events set locked_at = null, lock_at = p_lock_at where id = ev.id;
  return jsonb_build_object('ok', true, 'lock_at', p_lock_at, 'locked', false);
end $$;

create or replace function public.el_admin_add_entry(p_code text, p_admin_pin text, p_artist text, p_song text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; v_artist text; v_song text; v_ord int; v_id uuid;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Pärast lukku ei saa uusi lugusid lisada');
  end if;
  v_artist := btrim(coalesce(p_artist, ''));
  v_song := btrim(coalesce(p_song, ''));
  if v_artist = '' or v_song = '' or length(v_artist) > 80 or length(v_song) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta esitaja ja loo nimi (kuni 80 märki)');
  end if;
  if (select count(*) from public.el_entries where event_id = ev.id) >= 30 then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju lugusid (maks. 30)');
  end if;
  select coalesce(max(sort_order), 0) + 1 into v_ord from public.el_entries where event_id = ev.id;
  insert into public.el_entries (event_id, artist, song, sort_order)
    values (ev.id, v_artist, v_song, v_ord)
    returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'entries', public.el__entries_json(ev.id));
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'See esitaja ja lugu on juba nimekirjas');
end $$;

create or replace function public.el_admin_update_entry(p_code text, p_admin_pin text, p_entry_id uuid, p_artist text, p_song text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; v_artist text; v_song text;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  v_artist := btrim(coalesce(p_artist, ''));
  v_song := btrim(coalesce(p_song, ''));
  if v_artist = '' or v_song = '' or length(v_artist) > 80 or length(v_song) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta esitaja ja loo nimi (kuni 80 märki)');
  end if;
  update public.el_entries set artist = v_artist, song = v_song
   where id = p_entry_id and event_id = ev.id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Lugu ei leitud'); end if;
  return jsonb_build_object('ok', true, 'entries', public.el__entries_json(ev.id));
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'See esitaja ja lugu on juba nimekirjas');
end $$;

create or replace function public.el_admin_remove_entry(p_code text, p_admin_pin text, p_entry_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Pärast lukku ei saa lugusid eemaldada');
  end if;
  if ev.winner_id = p_entry_id or ev.place2_id = p_entry_id or ev.place3_id = p_entry_id
     or (ev.superfinal_ids is not null and p_entry_id = any(ev.superfinal_ids)) then
    return jsonb_build_object('ok', false, 'error', 'Seda lugu on tulemustes kasutatud');
  end if;
  if exists (select 1 from public.el_picks
              where event_id = ev.id
                and (winner_id = p_entry_id or place2_id = p_entry_id or place3_id = p_entry_id
                     or (superfinal_ids is not null and p_entry_id = any(superfinal_ids)))) then
    return jsonb_build_object('ok', false, 'error', 'Seda lugu on juba ennustustes kasutatud');
  end if;
  delete from public.el_entries where id = p_entry_id and event_id = ev.id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Lugu ei leitud'); end if;
  return jsonb_build_object('ok', true, 'entries', public.el__entries_json(ev.id));
end $$;

create or replace function public.el_admin_add_bonus(p_code text, p_admin_pin text, p_prompt text, p_kind text, p_options jsonb default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; v_prompt text; v_kind text; v_ord int; v_id uuid;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Pärast lukku ei saa boonusküsimusi lisada');
  end if;
  v_prompt := btrim(coalesce(p_prompt, ''));
  v_kind := btrim(coalesce(p_kind, ''));
  if v_prompt = '' or length(v_prompt) > 200 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta küsimus (kuni 200 märki)');
  end if;
  if v_kind not in ('entry','yesno','number','choice') then
    return jsonb_build_object('ok', false, 'error', 'Tundmatu küsimuse tüüp');
  end if;
  if v_kind = 'choice' and (p_options is null or jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) < 2) then
    return jsonb_build_object('ok', false, 'error', 'Valikvastusega küsimusel peab olema vähemalt 2 varianti');
  end if;
  if (select count(*) from public.el_bonus_questions where event_id = ev.id) >= 20 then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju boonusküsimusi (maks. 20)');
  end if;
  select coalesce(max(sort_order), 0) + 1 into v_ord from public.el_bonus_questions where event_id = ev.id;
  insert into public.el_bonus_questions (event_id, prompt, kind, options, sort_order)
    values (ev.id, v_prompt, v_kind, case when v_kind = 'choice' then p_options else null end, v_ord)
    returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'bonuses', public.el__bonuses_json(ev.id, true));
end $$;

create or replace function public.el_admin_update_bonus(p_code text, p_admin_pin text, p_bonus_id uuid, p_prompt text, p_kind text, p_options jsonb default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; v_prompt text; v_kind text;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Pärast lukku ei saa boonusküsimusi muuta');
  end if;
  v_prompt := btrim(coalesce(p_prompt, ''));
  v_kind := btrim(coalesce(p_kind, ''));
  if v_prompt = '' or length(v_prompt) > 200 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta küsimus (kuni 200 märki)');
  end if;
  if v_kind not in ('entry','yesno','number','choice') then
    return jsonb_build_object('ok', false, 'error', 'Tundmatu küsimuse tüüp');
  end if;
  if v_kind = 'choice' and (p_options is null or jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) < 2) then
    return jsonb_build_object('ok', false, 'error', 'Valikvastusega küsimusel peab olema vähemalt 2 varianti');
  end if;
  update public.el_bonus_questions
     set prompt = v_prompt, kind = v_kind, options = case when v_kind = 'choice' then p_options else null end
   where id = p_bonus_id and event_id = ev.id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Küsimust ei leitud'); end if;
  return jsonb_build_object('ok', true, 'bonuses', public.el__bonuses_json(ev.id, true));
end $$;

create or replace function public.el_admin_remove_bonus(p_code text, p_admin_pin text, p_bonus_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid;
  if ev.locked_at is not null or now() >= ev.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Pärast lukku ei saa boonusküsimusi eemaldada');
  end if;
  delete from public.el_bonus_questions where id = p_bonus_id and event_id = ev.id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Küsimust ei leitud'); end if;
  return jsonb_build_object('ok', true, 'bonuses', public.el__bonuses_json(ev.id, true));
end $$;

create or replace function public.el_admin_clear_results(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  update public.el_events
     set winner_id = null, place2_id = null, place3_id = null,
         superfinal_ids = null, results_at = null
   where id = ev_id;
  update public.el_bonus_questions set official_answer = null where event_id = ev_id;
  update public.el_picks set points = null, breakdown = null where event_id = ev_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.el_admin_set_results(
  p_code text, p_admin_pin text,
  p_winner_id uuid default null,
  p_place2_id uuid default null,
  p_place3_id uuid default null,
  p_superfinal_ids uuid[] default null,
  p_bonus_answers jsonb default null
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  a jsonb; ev public.el_events;
  sf uuid[]; n int; q public.el_bonus_questions; ans jsonb; v text;
  places int;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid for update;

  sf := ev.superfinal_ids;
  if p_superfinal_ids is not null then
    select array_agg(distinct x) into sf from unnest(p_superfinal_ids) as x;
    n := coalesce(array_length(sf, 1), 0);
    if n <> 3 then
      return jsonb_build_object('ok', false, 'error', 'Superfinaalis on täpselt 3 lugu');
    end if;
    if (select count(*) from public.el_entries where event_id = ev.id and id = any(sf)) <> 3 then
      return jsonb_build_object('ok', false, 'error', 'Superfinalistid peavad olema selle mängu lood');
    end if;
  end if;

  places := (p_winner_id is not null)::int + (p_place2_id is not null)::int + (p_place3_id is not null)::int;
  if places not in (0, 3) then
    return jsonb_build_object('ok', false, 'error', 'Sisesta võitja, 2. ja 3. koht koos, või jäta kõik tühjaks (ainult superfinaal)');
  end if;
  if places = 3 then
    if p_winner_id = p_place2_id or p_winner_id = p_place3_id or p_place2_id = p_place3_id then
      return jsonb_build_object('ok', false, 'error', 'Võitja, 2. ja 3. koht peavad olema kolm erinevat lugu');
    end if;
    if (select count(*) from public.el_entries where event_id = ev.id and id in (p_winner_id, p_place2_id, p_place3_id)) <> 3 then
      return jsonb_build_object('ok', false, 'error', 'Valitud lood ei kuulu sellesse mängu');
    end if;
    if ev.has_superfinal then
      if sf is null then
        sf := array[p_winner_id, p_place2_id, p_place3_id];
      elsif not public.el__same_set(sf, array[p_winner_id, p_place2_id, p_place3_id]) then
        return jsonb_build_object('ok', false, 'error', 'Võitja, 2. ja 3. koht peavad olema need kolm superfinalisti');
      end if;
    end if;
  end if;

  if p_bonus_answers is not null and jsonb_typeof(p_bonus_answers) = 'object' then
    for q in select * from public.el_bonus_questions where event_id = ev.id loop
      if not (p_bonus_answers ? q.id::text) then continue; end if;
      ans := p_bonus_answers -> q.id::text;
      if ans is null or ans = 'null'::jsonb then
        update public.el_bonus_questions set official_answer = null where id = q.id;
        continue;
      end if;
      if q.kind = 'number' then
        v := ans #>> '{}';
        if v is null or v !~ '^-?[0-9]+(\.[0-9]+)?$' then
          return jsonb_build_object('ok', false, 'error', 'Boonusküsimus vajab numbrit: '||q.prompt);
        end if;
        update public.el_bonus_questions set official_answer = to_jsonb(v::numeric) where id = q.id;
      elsif q.kind = 'yesno' then
        if jsonb_typeof(ans) = 'boolean' then
          update public.el_bonus_questions set official_answer = ans where id = q.id;
        elsif (ans #>> '{}') in ('true','false','jah','ei') then
          update public.el_bonus_questions set official_answer = to_jsonb((ans #>> '{}') in ('true','jah')) where id = q.id;
        else
          return jsonb_build_object('ok', false, 'error', 'Vasta jah või ei: '||q.prompt);
        end if;
      elsif q.kind = 'entry' then
        v := ans #>> '{}';
        if v is null or not exists (select 1 from public.el_entries where event_id = ev.id and id::text = v) then
          return jsonb_build_object('ok', false, 'error', 'Vali lugu: '||q.prompt);
        end if;
        update public.el_bonus_questions set official_answer = to_jsonb(v) where id = q.id;
      else
        v := btrim(ans #>> '{}');
        if v is null or v = '' then
          return jsonb_build_object('ok', false, 'error', 'Vali vastus: '||q.prompt);
        end if;
        update public.el_bonus_questions set official_answer = to_jsonb(v) where id = q.id;
      end if;
    end loop;
  end if;

  update public.el_events set
    winner_id = case when places = 3 then p_winner_id else ev.winner_id end,
    place2_id = case when places = 3 then p_place2_id else ev.place2_id end,
    place3_id = case when places = 3 then p_place3_id else ev.place3_id end,
    superfinal_ids = coalesce(sf, ev.superfinal_ids),
    results_at = case when places = 3 or sf is not null then now() else ev.results_at end,
    -- auto-lock when results go in, so picks stay frozen
    locked_at = coalesce(ev.locked_at, case when places = 3 or sf is not null then now() else ev.locked_at end)
  where id = ev.id;

  perform public.el__score_event(ev.id);
  return public.el__event_core(ev.id) || jsonb_build_object('admin', true, 'picks', public.el__picks_public(ev.id), 'bonuses', public.el__bonuses_json(ev.id, true));
end $$;

-- ---------------------------------------------------------------
-- Õigused
-- ---------------------------------------------------------------
revoke all on function public.el__check_player_pin(uuid, text) from public, anon, authenticated;
revoke all on function public.el__admin_auth(text, text) from public, anon, authenticated;
revoke all on function public.el__is_locked(uuid) from public, anon, authenticated;
revoke all on function public.el__same_set(uuid[], uuid[]) from public, anon, authenticated;
revoke all on function public.el__entries_json(uuid) from public, anon, authenticated;
revoke all on function public.el__bonuses_json(uuid, boolean) from public, anon, authenticated;
revoke all on function public.el__roster(uuid) from public, anon, authenticated;
revoke all on function public.el__picks_public(uuid) from public, anon, authenticated;
revoke all on function public.el__ratings_summary(uuid) from public, anon, authenticated;
revoke all on function public.el__winner_votes(uuid) from public, anon, authenticated;
revoke all on function public.el__seed_2027(uuid) from public, anon, authenticated;
revoke all on function public.el__score_event(uuid) from public, anon, authenticated;
revoke all on function public.el__event_core(uuid) from public, anon, authenticated;

grant execute on function public.el_create_event(text, text, timestamptz, boolean) to anon, authenticated;
grant execute on function public.el_event_info(text) to anon, authenticated;
grant execute on function public.el_join(text, text, text) to anon, authenticated;
grant execute on function public.el_me(text, text, text) to anon, authenticated;
grant execute on function public.el_submit_picks(text, text, text, uuid, uuid, uuid, uuid[], jsonb) to anon, authenticated;
grant execute on function public.el_rate(text, text, text, uuid, int) to anon, authenticated;
grant execute on function public.el_admin_status(text, text) to anon, authenticated;
grant execute on function public.el_admin_set_lock(text, text, timestamptz) to anon, authenticated;
grant execute on function public.el_admin_lock_now(text, text) to anon, authenticated;
grant execute on function public.el_admin_reopen(text, text, timestamptz) to anon, authenticated;
grant execute on function public.el_admin_add_entry(text, text, text, text) to anon, authenticated;
grant execute on function public.el_admin_update_entry(text, text, uuid, text, text) to anon, authenticated;
grant execute on function public.el_admin_remove_entry(text, text, uuid) to anon, authenticated;
grant execute on function public.el_admin_add_bonus(text, text, text, text, jsonb) to anon, authenticated;
grant execute on function public.el_admin_update_bonus(text, text, uuid, text, text, jsonb) to anon, authenticated;
grant execute on function public.el_admin_remove_bonus(text, text, uuid) to anon, authenticated;
grant execute on function public.el_admin_clear_results(text, text) to anon, authenticated;
grant execute on function public.el_admin_set_results(text, text, uuid, uuid, uuid, uuid[], jsonb) to anon, authenticated;

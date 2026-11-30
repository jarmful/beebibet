-- Eurovisiooni ennustusmäng 2027 — tabelid, RLS ja RPC-d
-- Additive: EI puuduta el_ tabeleid ega funktsioone.
-- Taaskasutab public.rank_penalty_score(predicted, official) finaali järjestuse jaoks.
--
-- Eurovision Song Contest 2027 (allikad, 28. okt 2026):
--   EBU: https://www.eurovision.com/newsroom/release/36-broadcasters-compete-at-71st-eurovision-burgas/
--   EBU: https://www.eurovision.com/stories/songs-from-36-countries-to-compete-at-burgas-2027/
--   Wikipedia: https://en.wikipedia.org/wiki/Eurovision_Song_Contest_2027
--   Arena Burgas, Burgas, Bulgaaria. Korraldaja BNT.
--   1. poolfinaal teisipäev 11. mai, 2. poolfinaal neljapäev 13. mai, finaal laupäev 15. mai 2027.
--   36 kinnitatud riiki. Otse finaalis: peremees Bulgaaria + Suur viisik
--   (Prantsusmaa, Saksamaa, Itaalia, Suurbritannia) → tavaliselt 25 finalisti (20+5).
--   Hispaania ja Sloveenia otsus oli detsembrini 2026 avatud; admin saab riike lisada.
--   Kanada debüteerib, Põhja-Makedoonia naaseb. Loos ja lood pole veel teada.
--   Vaikimisi lukk 22:00 Eesti aja järgi (tavaline ESC algus 21:00 Kesk-Euroopa suveajas).
--
-- Punktid:
--   Poolfinaal: vali 10 edasipääsejat (järjekord ei loe). Karistus = mitu valesti.
--     (Saate õhtul kuulutatakse välja ainult 10 nime, mitte täielik 1.–viimane järjestus.)
--   Finaal: järjesta kõik finalistid; karistus = summa |ennustus − tegelik| (rank_penalty_score).
--   Hooaja summa = voorude karistused. Väikseim võidab.
--   Viik: rohkem täpseid (PF-is õigeid edasipääsejaid + finaali täpseid kohti), siis õige finaalivõitja.
--
-- Turvalisus: RLS sees, anon/authenticated tabelitele ligipääsu pole.
-- Kõik käib läbi SECURITY DEFINER RPC-de. PIN bcrypt, 5 valet = 15 min lukk.
-- Enne vastava vooru lukku ei näita avalik RPC teiste selle vooru ennustusi.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.ev_events (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  title text not null,
  admin_pin_hash text not null,
  admin_failed int not null default 0,
  admin_locked_until timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.ev_rounds (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.ev_events(id) on delete cascade,
  kind text not null check (kind in ('sf1', 'sf2', 'final')),
  lock_at timestamptz not null,
  locked_at timestamptz,
  qualifier_count int not null default 0,
  official_qualifiers uuid[],
  official_ranking uuid[],
  results_at timestamptz,
  unique (event_id, kind)
);

create index if not exists ev_rounds_event_id on public.ev_rounds (event_id);

create table if not exists public.ev_entries (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.ev_events(id) on delete cascade,
  country text not null,
  iso text not null default '',
  artist text not null default '',
  song text not null default '',
  auto_qualify boolean not null default false,
  sort_order int not null default 0,
  created_at timestamptz not null default clock_timestamp()
);

create unique index if not exists ev_entries_event_country
  on public.ev_entries (event_id, lower(country));
create index if not exists ev_entries_event_id on public.ev_entries (event_id);

create table if not exists public.ev_round_entries (
  round_id uuid not null references public.ev_rounds(id) on delete cascade,
  entry_id uuid not null references public.ev_entries(id) on delete cascade,
  sort_order int not null default 0,
  primary key (round_id, entry_id)
);

create index if not exists ev_round_entries_entry on public.ev_round_entries (entry_id);

create table if not exists public.ev_players (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.ev_events(id) on delete cascade,
  name text not null,
  pin_hash text,
  failed int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default clock_timestamp()
);

create unique index if not exists ev_players_event_name
  on public.ev_players (event_id, lower(name));
create index if not exists ev_players_event_id on public.ev_players (event_id);

create table if not exists public.ev_picks (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.ev_events(id) on delete cascade,
  round_id uuid not null references public.ev_rounds(id) on delete cascade,
  player_id uuid not null references public.ev_players(id) on delete cascade,
  ranking uuid[],
  qualifier_ids uuid[],
  points int,
  exact_hits int,
  winner_hit boolean,
  breakdown jsonb,
  submitted_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (player_id, round_id)
);

create index if not exists ev_picks_round on public.ev_picks (round_id);
create index if not exists ev_picks_event on public.ev_picks (event_id);

create table if not exists public.ev_ratings (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.ev_events(id) on delete cascade,
  player_id uuid not null references public.ev_players(id) on delete cascade,
  entry_id uuid not null references public.ev_entries(id) on delete cascade,
  score int not null check (score between 1 and 10),
  updated_at timestamptz not null default now(),
  unique (player_id, entry_id)
);

create index if not exists ev_ratings_event_entry on public.ev_ratings (event_id, entry_id);

alter table public.ev_events enable row level security;
alter table public.ev_rounds enable row level security;
alter table public.ev_entries enable row level security;
alter table public.ev_round_entries enable row level security;
alter table public.ev_players enable row level security;
alter table public.ev_picks enable row level security;
alter table public.ev_ratings enable row level security;

revoke all on table public.ev_events from anon, authenticated;
revoke all on table public.ev_rounds from anon, authenticated;
revoke all on table public.ev_entries from anon, authenticated;
revoke all on table public.ev_round_entries from anon, authenticated;
revoke all on table public.ev_players from anon, authenticated;
revoke all on table public.ev_picks from anon, authenticated;
revoke all on table public.ev_ratings from anon, authenticated;

-- ---------------------------------------------------------------
-- Sisemised abifunktsioonid
-- ---------------------------------------------------------------

create or replace function public.ev__check_player_pin(p_id uuid, p_pin text)
returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare r public.ev_players;
begin
  select * into r from public.ev_players where id = p_id for update;
  if not found then return 'Osalejat ei leitud'; end if;
  if r.locked_until is not null and r.locked_until > now() then
    return 'Liiga palju valesid katseid — proovi 15 minuti pärast uuesti';
  end if;
  if r.pin_hash is null then return 'Sul pole veel PIN-i'; end if;
  if r.pin_hash = crypt(p_pin, r.pin_hash) then
    update public.ev_players set failed = 0, locked_until = null where id = p_id;
    return null;
  end if;
  if r.failed + 1 >= 5 then
    update public.ev_players set failed = 0, locked_until = now() + interval '15 minutes' where id = p_id;
  else
    update public.ev_players set failed = r.failed + 1 where id = p_id;
  end if;
  return 'Vale PIN';
end $$;

create or replace function public.ev__admin_auth(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.ev_events;
begin
  select * into ev from public.ev_events where code = p_code for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  if ev.admin_locked_until is not null and ev.admin_locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju valesid katseid — proovi 15 minuti pärast uuesti');
  end if;
  if ev.admin_pin_hash = crypt(coalesce(p_admin_pin, ''), ev.admin_pin_hash) then
    update public.ev_events set admin_failed = 0, admin_locked_until = null where id = ev.id;
    return jsonb_build_object('ok', true, 'event_id', ev.id);
  end if;
  if ev.admin_failed + 1 >= 5 then
    update public.ev_events set admin_failed = 0, admin_locked_until = now() + interval '15 minutes' where id = ev.id;
  else
    update public.ev_events set admin_failed = ev.admin_failed + 1 where id = ev.id;
  end if;
  return jsonb_build_object('ok', false, 'error', 'Vale admin PIN');
end $$;

create or replace function public.ev__round(p_event uuid, p_kind text)
returns public.ev_rounds
language plpgsql stable security definer set search_path = public, extensions
as $$
declare r public.ev_rounds;
begin
  select * into r from public.ev_rounds where event_id = p_event and kind = p_kind;
  return r;
end $$;

create or replace function public.ev__is_locked(p_round uuid)
returns boolean
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce((
    select locked_at is not null or now() >= lock_at
      from public.ev_rounds where id = p_round
  ), true);
$$;

create or replace function public.ev__entries_json(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id, 'country', country, 'iso', iso, 'artist', artist, 'song', song,
           'auto_qualify', auto_qualify, 'sort_order', sort_order)
           order by sort_order, created_at, country), '[]'::jsonb)
    from public.ev_entries where event_id = p_event;
$$;

create or replace function public.ev__round_entry_ids(p_round uuid)
returns uuid[]
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(array_agg(e.id order by re.sort_order, e.sort_order, e.country), '{}')
    from public.ev_round_entries re
    join public.ev_entries e on e.id = re.entry_id
   where re.round_id = p_round;
$$;

create or replace function public.ev__ratings_summary(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object('entry_id', entry_id, 'avg', avg, 'count', cnt)
           order by avg desc, cnt desc), '[]'::jsonb)
    from (
      select entry_id, round(avg(score)::numeric, 2) as avg, count(*)::int as cnt
        from public.ev_ratings where event_id = p_event group by entry_id
    ) s;
$$;

create or replace function public.ev__winner_votes(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object('entry_id', winner_id, 'count', n) order by n desc), '[]'::jsonb)
    from (
      select (k.ranking)[1] as winner_id, count(*)::int as n
        from public.ev_picks k
        join public.ev_rounds r on r.id = k.round_id
       where k.event_id = p_event and r.kind = 'final' and (k.ranking)[1] is not null
       group by 1
    ) s;
$$;

create or replace function public.ev__roster(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', p.name,
           'submitted', jsonb_build_object(
             'sf1', exists (select 1 from public.ev_picks k join public.ev_rounds r on r.id=k.round_id
                             where k.player_id=p.id and r.kind='sf1' and k.qualifier_ids is not null),
             'sf2', exists (select 1 from public.ev_picks k join public.ev_rounds r on r.id=k.round_id
                             where k.player_id=p.id and r.kind='sf2' and k.qualifier_ids is not null),
             'final', exists (select 1 from public.ev_picks k join public.ev_rounds r on r.id=k.round_id
                               where k.player_id=p.id and r.kind='final' and k.ranking is not null)
           )
         ) order by p.created_at, p.name), '[]'::jsonb)
    from public.ev_players p
   where p.event_id = p_event;
$$;

create or replace function public.ev__picks_public(p_round uuid, p_full boolean)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare rd public.ev_rounds; locked boolean;
begin
  select * into rd from public.ev_rounds where id = p_round;
  if not found then return '[]'::jsonb; end if;
  locked := rd.locked_at is not null or now() >= rd.lock_at;
  if not p_full and not locked then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'name', p.name,
             'qualifier_ids', to_jsonb(k.qualifier_ids),
             'ranking', to_jsonb(k.ranking),
             'winner_id', (k.ranking)[1],
             'points', k.points,
             'penalty', k.points,
             'exact_hits', k.exact_hits,
             'winner_hit', k.winner_hit,
             'scored_places', case when k.breakdown ? 'scored_places' then (k.breakdown->>'scored_places')::int else null end,
             'breakdown', k.breakdown,
             'submitted_at', k.submitted_at)
           order by
             k.points asc nulls last,
             k.exact_hits desc nulls last,
             k.winner_hit desc nulls last,
             k.submitted_at, p.created_at)
      from public.ev_picks k
      join public.ev_players p on p.id = k.player_id
     where k.round_id = p_round
  ), '[]'::jsonb);
end $$;

create or replace function public.ev__score_qualifiers(p_predicted uuid[], p_official uuid[])
returns jsonb
language plpgsql immutable set search_path = public
as $$
declare
  pred uuid[] := coalesce(p_predicted, '{}');
  off  uuid[] := coalesce(p_official, '{}');
  n_off int := coalesce(array_length(off, 1), 0);
  hits int := 0;
  eid uuid;
  bd jsonb := '[]'::jsonb;
begin
  if n_off = 0 then
    return jsonb_build_object('penalty', null, 'exact_hits', 0, 'winner_hit', false,
                             'scored_places', 0, 'complete', false, 'breakdown', bd);
  end if;
  foreach eid in array off loop
    if eid is not null and eid = any(pred) then
      hits := hits + 1;
      bd := bd || jsonb_build_array(jsonb_build_object('entry_id', eid, 'hit', true, 'penalty', 0));
    elsif eid is not null then
      bd := bd || jsonb_build_array(jsonb_build_object('entry_id', eid, 'hit', false, 'penalty', 1));
    end if;
  end loop;
  foreach eid in array pred loop
    if eid is not null and not (eid = any(off)) then
      bd := bd || jsonb_build_array(jsonb_build_object('entry_id', eid, 'hit', false, 'wrong_pick', true, 'penalty', 0));
    end if;
  end loop;
  return jsonb_build_object(
    'penalty', n_off - hits,
    'exact_hits', hits,
    'winner_hit', false,
    'scored_places', n_off,
    'complete', true,
    'breakdown', bd
  );
end $$;

create or replace function public.ev__score_round(p_round uuid)
returns void
language plpgsql security definer set search_path = public, extensions
as $$
declare
  rd public.ev_rounds;
  pk public.ev_picks;
  pl public.ev_players;
  sc jsonb;
  missed int;
  n_off int;
  n_ent int;
begin
  select * into rd from public.ev_rounds where id = p_round;
  if not found then return; end if;

  if rd.kind in ('sf1','sf2') then
    n_off := coalesce(array_length(rd.official_qualifiers, 1), 0);
    if n_off = 0 then
      update public.ev_picks set points = null, exact_hits = null, winner_hit = null, breakdown = null
       where round_id = p_round;
      return;
    end if;
    missed := n_off;
    for pk in select * from public.ev_picks where round_id = p_round loop
      sc := public.ev__score_qualifiers(pk.qualifier_ids, rd.official_qualifiers);
      update public.ev_picks
         set points = (sc->>'penalty')::int,
             exact_hits = (sc->>'exact_hits')::int,
             winner_hit = false,
             breakdown = sc
       where id = pk.id;
    end loop;
    -- puuduvad ennustused: maksimaalne karistus
    for pl in select p.* from public.ev_players p where p.event_id = rd.event_id
               and not exists (select 1 from public.ev_picks k where k.round_id = p_round and k.player_id = p.id)
    loop
      insert into public.ev_picks (event_id, round_id, player_id, qualifier_ids, points, exact_hits, winner_hit, breakdown)
        values (rd.event_id, p_round, pl.id, null, missed, 0, false,
                jsonb_build_object('penalty', missed, 'exact_hits', 0, 'winner_hit', false,
                                   'scored_places', n_off, 'complete', false, 'missed', true, 'breakdown', '[]'::jsonb))
        on conflict (player_id, round_id) do update set
          points = excluded.points, exact_hits = 0, winner_hit = false, breakdown = excluded.breakdown;
    end loop;

  else
    n_off := coalesce(array_length(rd.official_ranking, 1), 0);
    select count(*)::int into n_ent from public.ev_round_entries where round_id = p_round;
    if n_off = 0 then
      update public.ev_picks set points = null, exact_hits = null, winner_hit = null, breakdown = null
       where round_id = p_round;
      return;
    end if;
    missed := n_off * greatest(n_ent, n_off);
    for pk in select * from public.ev_picks where round_id = p_round loop
      sc := public.rank_penalty_score(pk.ranking, rd.official_ranking);
      update public.ev_picks
         set points = case when sc->>'penalty' is null then null else (sc->>'penalty')::int end,
             exact_hits = (sc->>'exact_hits')::int,
             winner_hit = (sc->>'winner_hit')::boolean,
             breakdown = sc
       where id = pk.id;
    end loop;
    for pl in select p.* from public.ev_players p where p.event_id = rd.event_id
               and not exists (
                 select 1 from public.ev_picks k
                  where k.round_id = p_round and k.player_id = p.id and k.ranking is not null)
    loop
      insert into public.ev_picks (event_id, round_id, player_id, ranking, points, exact_hits, winner_hit, breakdown)
        values (rd.event_id, p_round, pl.id, null, missed, 0, false,
                jsonb_build_object('penalty', missed, 'exact_hits', 0, 'winner_hit', false,
                                   'scored_places', n_off, 'complete', false, 'missed', true, 'breakdown', '[]'::jsonb))
        on conflict (player_id, round_id) do update set
          points = excluded.points, exact_hits = 0, winner_hit = false, breakdown = excluded.breakdown
          where ev_picks.ranking is null;
    end loop;
  end if;
end $$;

create or replace function public.ev__season_json(p_event uuid, p_full boolean)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
begin
  return coalesce((
    select jsonb_agg(rowj order by
             (rowj->>'penalty')::int asc nulls last,
             (rowj->>'exact_hits')::int desc nulls last,
             (rowj->>'winner_hit')::boolean desc nulls last,
             (rowj->>'name'))
      from (
        select jsonb_build_object(
          'name', p.name,
          'penalty', sum(k.points) filter (
                       where k.points is not null
                         and (p_full or r.locked_at is not null or now() >= r.lock_at)
                         and (r.official_qualifiers is not null or r.official_ranking is not null)),
          'exact_hits', coalesce(sum(k.exact_hits) filter (
                       where k.exact_hits is not null
                         and (p_full or r.locked_at is not null or now() >= r.lock_at)), 0),
          'winner_hit', coalesce(bool_or(k.winner_hit) filter (
                       where r.kind = 'final'
                         and (p_full or r.locked_at is not null or now() >= r.lock_at)), false),
          'rounds', coalesce(jsonb_object_agg(r.kind, jsonb_build_object(
                       'penalty', k.points,
                       'exact_hits', k.exact_hits,
                       'winner_hit', k.winner_hit,
                       'submitted', (k.ranking is not null or k.qualifier_ids is not null)
                     )) filter (
                       where (p_full or r.locked_at is not null or now() >= r.lock_at)
                         and (r.official_qualifiers is not null or r.official_ranking is not null or p_full)
                     ), '{}'::jsonb)
        ) as rowj
          from public.ev_players p
          left join public.ev_picks k on k.player_id = p.id
          left join public.ev_rounds r on r.id = k.round_id
         where p.event_id = p_event
         group by p.id, p.name
      ) s
  ), '[]'::jsonb);
end $$;

create or replace function public.ev__round_json(p_round uuid, p_full boolean)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare rd public.ev_rounds; locked boolean; n_ent int; n_off int; has_res boolean;
begin
  select * into rd from public.ev_rounds where id = p_round;
  if not found then return null; end if;
  locked := rd.locked_at is not null or now() >= rd.lock_at;
  select count(*)::int into n_ent from public.ev_round_entries where round_id = rd.id;
  if rd.kind = 'final' then
    n_off := coalesce(array_length(rd.official_ranking, 1), 0);
    has_res := n_off > 0;
  else
    n_off := coalesce(array_length(rd.official_qualifiers, 1), 0);
    has_res := n_off > 0;
  end if;
  return jsonb_build_object(
    'id', rd.id,
    'kind', rd.kind,
    'lock_at', rd.lock_at,
    'locked_at', rd.locked_at,
    'locked', locked,
    'qualifier_count', rd.qualifier_count,
    'entry_ids', to_jsonb(public.ev__round_entry_ids(rd.id)),
    'entry_count', n_ent,
    'results', case when (locked or p_full) and has_res then jsonb_build_object(
      'official_qualifiers', to_jsonb(rd.official_qualifiers),
      'official_ranking', to_jsonb(rd.official_ranking),
      'partial', rd.kind = 'final' and n_off > 0 and n_off < n_ent,
      'scored_places', n_off,
      'results_at', rd.results_at
    ) else null end,
    'has_results', has_res and (locked or p_full),
    'picks', public.ev__picks_public(rd.id, p_full)
  );
end $$;

create or replace function public.ev__event_core(p_event uuid, p_full boolean default false)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare ev public.ev_events; r_sf1 public.ev_rounds; r_sf2 public.ev_rounds; r_fin public.ev_rounds;
  final_locked boolean;
begin
  select * into ev from public.ev_events where id = p_event;
  if not found then return jsonb_build_object('ok', false, 'error', 'Mängu ei leitud'); end if;
  r_sf1 := public.ev__round(ev.id, 'sf1');
  r_sf2 := public.ev__round(ev.id, 'sf2');
  r_fin := public.ev__round(ev.id, 'final');
  final_locked := r_fin.locked_at is not null or now() >= r_fin.lock_at;
  return jsonb_build_object(
    'ok', true,
    'title', ev.title,
    'code', ev.code,
    'server_now', now(),
    'entries', public.ev__entries_json(ev.id),
    'rounds', jsonb_build_object(
      'sf1', public.ev__round_json(r_sf1.id, p_full),
      'sf2', public.ev__round_json(r_sf2.id, p_full),
      'final', public.ev__round_json(r_fin.id, p_full)
    ),
    'roster', public.ev__roster(ev.id),
    'season', public.ev__season_json(ev.id, p_full),
    'ratings', case when final_locked or p_full then public.ev__ratings_summary(ev.id) else null end,
    'winner_votes', case when final_locked or p_full then public.ev__winner_votes(ev.id) else null end
  );
end $$;

create or replace function public.ev__seed_2027(p_event uuid)
returns void
language plpgsql security definer set search_path = public, extensions
as $$
declare rec record; r_fin uuid;
begin
  select id into r_fin from public.ev_rounds where event_id = p_event and kind = 'final';
  for rec in
    select * from (values
      (1,  'Albaania',          'AL', false),
      (2,  'Armeenia',          'AM', false),
      (3,  'Aserbaidžaan',      'AZ', false),
      (4,  'Austraalia',        'AU', false),
      (5,  'Austria',           'AT', false),
      (6,  'Belgia',            'BE', false),
      (7,  'Bulgaaria',         'BG', true),
      (8,  'Eesti',             'EE', false),
      (9,  'Gruusia',           'GE', false),
      (10, 'Horvaatia',         'HR', false),
      (11, 'Iisrael',           'IL', false),
      (12, 'Itaalia',           'IT', true),
      (13, 'Kanada',            'CA', false),
      (14, 'Kreeka',            'GR', false),
      (15, 'Küpros',            'CY', false),
      (16, 'Leedu',             'LT', false),
      (17, 'Luksemburg',        'LU', false),
      (18, 'Läti',              'LV', false),
      (19, 'Malta',             'MT', false),
      (20, 'Moldova',           'MD', false),
      (21, 'Montenegro',        'ME', false),
      (22, 'Norra',             'NO', false),
      (23, 'Poola',             'PL', false),
      (24, 'Portugal',          'PT', false),
      (25, 'Prantsusmaa',       'FR', true),
      (26, 'Põhja-Makedoonia',  'MK', false),
      (27, 'Rootsi',            'SE', false),
      (28, 'Rumeenia',          'RO', false),
      (29, 'Saksamaa',          'DE', true),
      (30, 'San Marino',        'SM', false),
      (31, 'Serbia',            'RS', false),
      (32, 'Soome',             'FI', false),
      (33, 'Suurbritannia',     'GB', true),
      (34, 'Taani',             'DK', false),
      (35, 'Ukraina',           'UA', false),
      (36, 'Šveits',            'CH', false)
    ) as t(ord, country, iso, auto_q)
  loop
    insert into public.ev_entries (event_id, country, iso, artist, song, auto_qualify, sort_order)
      values (p_event, rec.country, rec.iso, '', '', rec.auto_q, rec.ord)
      on conflict (event_id, lower(country)) do nothing;
    if rec.auto_q and r_fin is not null then
      insert into public.ev_round_entries (round_id, entry_id, sort_order)
        select r_fin, e.id, rec.ord
          from public.ev_entries e
         where e.event_id = p_event and lower(e.country) = lower(rec.country)
        on conflict do nothing;
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------
-- Avalikud RPC-d
-- ---------------------------------------------------------------

create or replace function public.ev_create_event(
  p_title text, p_admin_pin text,
  p_lock_sf1_at timestamptz, p_lock_sf2_at timestamptz, p_lock_final_at timestamptz,
  p_seed_2027 boolean default true
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare v_code text; v_id uuid; v_sf1 timestamptz; v_sf2 timestamptz; v_fin timestamptz;
begin
  if btrim(coalesce(p_title, '')) = '' or length(btrim(p_title)) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta mängu nimi (kuni 80 märki)');
  end if;
  if coalesce(p_admin_pin, '') !~ '^\d{4}$' then
    return jsonb_build_object('ok', false, 'error', 'Admin PIN peab olema 4 numbrit');
  end if;
  v_sf1 := coalesce(p_lock_sf1_at, timestamptz '2027-05-11 22:00:00+03');
  v_sf2 := coalesce(p_lock_sf2_at, timestamptz '2027-05-13 22:00:00+03');
  v_fin := coalesce(p_lock_final_at, timestamptz '2027-05-15 22:00:00+03');
  if v_sf2 < v_sf1 or v_fin < v_sf2 then
    return jsonb_build_object('ok', false, 'error', 'Lukud peavad olema järjekorras: 1. poolfinaal, 2. poolfinaal, finaal');
  end if;
  loop
    v_code := (100000 + floor(random() * 900000))::int::text;
    exit when not exists (select 1 from public.ev_events where code = v_code);
  end loop;
  insert into public.ev_events (code, title, admin_pin_hash)
    values (v_code, btrim(p_title), crypt(p_admin_pin, gen_salt('bf')))
    returning id into v_id;
  insert into public.ev_rounds (event_id, kind, lock_at, qualifier_count) values
    (v_id, 'sf1', v_sf1, 10),
    (v_id, 'sf2', v_sf2, 10),
    (v_id, 'final', v_fin, 0);
  if coalesce(p_seed_2027, true) then
    perform public.ev__seed_2027(v_id);
  end if;
  return jsonb_build_object('ok', true, 'code', v_code, 'event', public.ev__event_core(v_id, true));
end $$;

create or replace function public.ev_event_info(p_code text)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare ev public.ev_events;
begin
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  return public.ev__event_core(ev.id, false);
end $$;

create or replace function public.ev_join(p_code text, p_name text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.ev_events; p public.ev_players; err text; v_name text; r_fin public.ev_rounds;
begin
  v_name := btrim(coalesce(p_name, ''));
  if v_name = '' or length(v_name) > 40 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta nimi (kuni 40 märki)');
  end if;
  if coalesce(p_pin, '') !~ '^\d{4}$' then
    return jsonb_build_object('ok', false, 'error', 'PIN peab olema 4 numbrit');
  end if;
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, '')) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  r_fin := public.ev__round(ev.id, 'final');

  select * into p from public.ev_players where event_id = ev.id and lower(name) = lower(v_name);
  if found then
    if p.pin_hash is null then
      update public.ev_players set pin_hash = crypt(p_pin, gen_salt('bf')), name = v_name where id = p.id;
    else
      err := public.ev__check_player_pin(p.id, p_pin);
      if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;
    end if;
    return jsonb_build_object('ok', true, 'name', p.name, 'new', false);
  end if;

  if r_fin.locked_at is not null or now() >= r_fin.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Finaal on lukus — uusi osalejaid enam lisada ei saa');
  end if;
  if (select count(*) from public.ev_players where event_id = ev.id) >= 80 then
    return jsonb_build_object('ok', false, 'error', 'Selles mängus on juba liiga palju osalejaid');
  end if;
  insert into public.ev_players (event_id, name, pin_hash)
    values (ev.id, v_name, crypt(p_pin, gen_salt('bf')));
  return jsonb_build_object('ok', true, 'name', v_name, 'new', true);
end $$;

create or replace function public.ev_me(p_code text, p_name text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.ev_events; p public.ev_players; err text; core jsonb; mypicks jsonb; myratings jsonb;
begin
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  select * into p from public.ev_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sa ei ole selles mängus. Liitu esmalt oma nime ja PIN-iga.'); end if;
  err := public.ev__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  core := public.ev__event_core(ev.id, false);
  select coalesce(jsonb_object_agg(r.kind, jsonb_build_object(
           'qualifier_ids', to_jsonb(k.qualifier_ids),
           'ranking', to_jsonb(k.ranking),
           'winner_id', (k.ranking)[1],
           'points', k.points,
           'penalty', k.points,
           'exact_hits', k.exact_hits,
           'winner_hit', k.winner_hit,
           'breakdown', k.breakdown,
           'submitted_at', k.submitted_at
         )), '{}'::jsonb)
    into mypicks
    from public.ev_picks k
    join public.ev_rounds r on r.id = k.round_id
   where k.player_id = p.id;
  select coalesce(jsonb_object_agg(entry_id::text, score), '{}'::jsonb) into myratings
    from public.ev_ratings where player_id = p.id;

  return core || jsonb_build_object(
    'me', jsonb_build_object('name', p.name, 'picks', mypicks, 'ratings', myratings)
  );
end $$;

create or replace function public.ev_submit_qualifiers(
  p_code text, p_name text, p_pin text, p_kind text, p_qualifier_ids uuid[]
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  ev public.ev_events; p public.ev_players; rd public.ev_rounds; err text;
  ids uuid[]; n int; need int; n_ent int;
begin
  if p_kind not in ('sf1','sf2') then
    return jsonb_build_object('ok', false, 'error', 'Poolfinaal on sf1 või sf2');
  end if;
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, '')) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  rd := public.ev__round(ev.id, p_kind);
  if rd.id is null then return jsonb_build_object('ok', false, 'error', 'Vooru ei leitud'); end if;
  if rd.locked_at is not null or now() >= rd.lock_at then
    return jsonb_build_object('ok', false, 'error', 'See voor on lukus — rohkem muuta ei saa');
  end if;
  select * into p from public.ev_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Liitu esmalt mänguga'); end if;
  err := public.ev__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  select count(*)::int into n_ent from public.ev_round_entries where round_id = rd.id;
  if n_ent < 2 then
    return jsonb_build_object('ok', false, 'error', 'Admin pole selle poolfinaali riike veel määranud');
  end if;
  need := least(rd.qualifier_count, n_ent);
  if exists (select 1 from unnest(coalesce(p_qualifier_ids, '{}')) x where x is null) then
    return jsonb_build_object('ok', false, 'error', 'Valikus ei tohi olla tühje kohti');
  end if;
  select array_agg(distinct x) into ids from unnest(coalesce(p_qualifier_ids, '{}')) as x;
  n := coalesce(array_length(ids, 1), 0);
  if n <> need then
    return jsonb_build_object('ok', false, 'error', 'Vali täpselt '||need||' edasipääsejat');
  end if;
  if (select count(*) from public.ev_round_entries where round_id = rd.id and entry_id = any(ids)) <> n then
    return jsonb_build_object('ok', false, 'error', 'Kõik valikud peavad olema selles poolfinaalis');
  end if;

  insert into public.ev_picks (event_id, round_id, player_id, qualifier_ids, submitted_at, updated_at)
    values (ev.id, rd.id, p.id, ids, now(), now())
    on conflict (player_id, round_id) do update set
      qualifier_ids = excluded.qualifier_ids, ranking = null, updated_at = now(),
      points = null, exact_hits = null, winner_hit = null, breakdown = null;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.ev_submit_ranking(
  p_code text, p_name text, p_pin text, p_ranking uuid[]
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.ev_events; p public.ev_players; rd public.ev_rounds; err text;
  n_ent int; n int; cleaned uuid[];
begin
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, '')) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  rd := public.ev__round(ev.id, 'final');
  if rd.locked_at is not null or now() >= rd.lock_at then
    return jsonb_build_object('ok', false, 'error', 'Finaal on lukus — rohkem muuta ei saa');
  end if;
  select * into p from public.ev_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Liitu esmalt mänguga'); end if;
  err := public.ev__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  select count(*)::int into n_ent from public.ev_round_entries where round_id = rd.id;
  if n_ent < 2 then
    return jsonb_build_object('ok', false, 'error', 'Finaalinimekiri pole veel paigas (lisa esmalt finalistid adminis)');
  end if;
  if p_ranking is null or exists (select 1 from unnest(p_ranking) x where x is null) then
    return jsonb_build_object('ok', false, 'error', 'Järjesta kõik finalistid');
  end if;
  select array_agg(x) into cleaned from unnest(p_ranking) as x;
  n := coalesce(array_length(cleaned, 1), 0);
  if (select count(distinct x) from unnest(cleaned) x) <> n then
    return jsonb_build_object('ok', false, 'error', 'Iga riik tohib järjestuses olla ainult üks kord');
  end if;
  if n <> n_ent then
    return jsonb_build_object('ok', false, 'error', 'Järjesta kõik finalistid ('||n_ent||')');
  end if;
  if (select count(*) from public.ev_round_entries where round_id = rd.id and entry_id = any(cleaned)) <> n then
    return jsonb_build_object('ok', false, 'error', 'Järjestuses on riik, kes ei ole finaalinimekirjas');
  end if;

  insert into public.ev_picks (event_id, round_id, player_id, ranking, submitted_at, updated_at)
    values (ev.id, rd.id, p.id, cleaned, now(), now())
    on conflict (player_id, round_id) do update set
      ranking = excluded.ranking, qualifier_ids = null, updated_at = now(),
      points = null, exact_hits = null, winner_hit = null, breakdown = null;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.ev_rate(p_code text, p_name text, p_pin text, p_entry_id uuid, p_score int)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.ev_events; p public.ev_players; err text; r_fin public.ev_rounds;
begin
  if p_score is null or p_score < 1 or p_score > 10 then
    return jsonb_build_object('ok', false, 'error', 'Hinne peab olema 1–10');
  end if;
  select * into ev from public.ev_events where code = btrim(coalesce(p_code, ''));
  if not found then return jsonb_build_object('ok', false, 'error', 'Sellise koodiga mängu ei leitud'); end if;
  select * into p from public.ev_players where event_id = ev.id and lower(name) = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('ok', false, 'error', 'Liitu esmalt mänguga'); end if;
  err := public.ev__check_player_pin(p.id, coalesce(p_pin, ''));
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;
  if not exists (select 1 from public.ev_entries where event_id = ev.id and id = p_entry_id) then
    return jsonb_build_object('ok', false, 'error', 'Sellist riiki selles mängus pole');
  end if;
  insert into public.ev_ratings (event_id, player_id, entry_id, score, updated_at)
    values (ev.id, p.id, p_entry_id, p_score, now())
    on conflict (player_id, entry_id) do update set score = excluded.score, updated_at = now();
  r_fin := public.ev__round(ev.id, 'final');
  return jsonb_build_object('ok', true, 'ratings',
    case when r_fin.locked_at is not null or now() >= r_fin.lock_at
         then public.ev__ratings_summary(ev.id) else null end);
end $$;

create or replace function public.ev_admin_status(p_code text, p_admin_pin text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  return public.ev__event_core((a->>'event_id')::uuid, true) || jsonb_build_object('admin', true);
end $$;

create or replace function public.ev_admin_set_lock(p_code text, p_admin_pin text, p_kind text, p_lock_at timestamptz)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; rd public.ev_rounds;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  if p_kind not in ('sf1','sf2','final') then
    return jsonb_build_object('ok', false, 'error', 'Voor on sf1, sf2 või final');
  end if;
  if p_lock_at is null then
    return jsonb_build_object('ok', false, 'error', 'Sisesta luku tähtaeg');
  end if;
  rd := public.ev__round((a->>'event_id')::uuid, p_kind);
  if rd.official_qualifiers is not null or rd.official_ranking is not null then
    return jsonb_build_object('ok', false, 'error', 'Tulemused on juba sisestatud — lukku enam muuta ei saa');
  end if;
  update public.ev_rounds set lock_at = p_lock_at where id = rd.id;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(rd.event_id, true));
end $$;

create or replace function public.ev_admin_lock_now(p_code text, p_admin_pin text, p_kind text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; rd public.ev_rounds;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  if p_kind not in ('sf1','sf2','final') then
    return jsonb_build_object('ok', false, 'error', 'Voor on sf1, sf2 või final');
  end if;
  rd := public.ev__round((a->>'event_id')::uuid, p_kind);
  update public.ev_rounds set locked_at = coalesce(locked_at, now()) where id = rd.id;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(rd.event_id, true));
end $$;

create or replace function public.ev_admin_reopen(p_code text, p_admin_pin text, p_kind text, p_lock_at timestamptz)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; rd public.ev_rounds;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  if p_kind not in ('sf1','sf2','final') then
    return jsonb_build_object('ok', false, 'error', 'Voor on sf1, sf2 või final');
  end if;
  if p_lock_at is null or p_lock_at <= now() then
    return jsonb_build_object('ok', false, 'error', 'Uus luku tähtaeg peab olema tulevikus');
  end if;
  rd := public.ev__round((a->>'event_id')::uuid, p_kind);
  if rd.official_qualifiers is not null or rd.official_ranking is not null then
    return jsonb_build_object('ok', false, 'error', 'Tulemused on juba sisestatud. Tühista enne tulemused.');
  end if;
  update public.ev_rounds set locked_at = null, lock_at = p_lock_at where id = rd.id;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(rd.event_id, true));
end $$;

create or replace function public.ev_admin_add_entry(
  p_code text, p_admin_pin text, p_country text,
  p_artist text default '', p_song text default '',
  p_iso text default '', p_auto_qualify boolean default false
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; v_country text; v_artist text; v_song text; v_iso text;
  v_ord int; v_id uuid; r_fin uuid;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  v_country := btrim(coalesce(p_country, ''));
  v_artist := btrim(coalesce(p_artist, ''));
  v_song := btrim(coalesce(p_song, ''));
  v_iso := upper(btrim(coalesce(p_iso, '')));
  if v_country = '' or length(v_country) > 40 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta riigi nimi (kuni 40 märki)');
  end if;
  if length(v_artist) > 80 or length(v_song) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Esitaja ja loo nimi võivad olla kuni 80 märki');
  end if;
  if v_iso not in ('') and v_iso !~ '^[A-Z]{2}$' then
    return jsonb_build_object('ok', false, 'error', 'Riigikood peab olema 2 tähte (nt EE)');
  end if;
  if (select count(*) from public.ev_entries where event_id = ev_id) >= 50 then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju riike (maks. 50)');
  end if;
  select coalesce(max(sort_order), 0) + 1 into v_ord from public.ev_entries where event_id = ev_id;
  insert into public.ev_entries (event_id, country, iso, artist, song, auto_qualify, sort_order)
    values (ev_id, v_country, v_iso, v_artist, v_song, coalesce(p_auto_qualify, false), v_ord)
    returning id into v_id;
  if coalesce(p_auto_qualify, false) then
    select id into r_fin from public.ev_rounds where event_id = ev_id and kind = 'final';
    insert into public.ev_round_entries (round_id, entry_id, sort_order) values (r_fin, v_id, v_ord)
      on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id, 'event', public.ev__event_core(ev_id, true));
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'See riik on juba nimekirjas');
end $$;

create or replace function public.ev_admin_update_entry(
  p_code text, p_admin_pin text, p_entry_id uuid,
  p_country text, p_artist text default '', p_song text default '',
  p_iso text default '', p_auto_qualify boolean default false
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; en public.ev_entries; v_country text; v_artist text; v_song text; v_iso text;
  v_auto boolean; r_fin uuid; r_sf record;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  select * into en from public.ev_entries where id = p_entry_id and event_id = ev_id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Riiki ei leitud'); end if;
  v_country := btrim(coalesce(p_country, ''));
  v_artist := btrim(coalesce(p_artist, ''));
  v_song := btrim(coalesce(p_song, ''));
  v_iso := upper(btrim(coalesce(p_iso, '')));
  v_auto := coalesce(p_auto_qualify, false);
  if v_country = '' or length(v_country) > 40 then
    return jsonb_build_object('ok', false, 'error', 'Sisesta riigi nimi (kuni 40 märki)');
  end if;
  if length(v_artist) > 80 or length(v_song) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Esitaja ja loo nimi võivad olla kuni 80 märki');
  end if;
  if v_iso not in ('') and v_iso !~ '^[A-Z]{2}$' then
    return jsonb_build_object('ok', false, 'error', 'Riigikood peab olema 2 tähte (nt EE)');
  end if;
  if v_auto and not en.auto_qualify then
    -- otse finaali: eemalda poolfinaalist
    for r_sf in select r.* from public.ev_rounds r
                 join public.ev_round_entries re on re.round_id = r.id
                where r.event_id = ev_id and r.kind in ('sf1','sf2') and re.entry_id = en.id
    loop
      if public.ev__is_locked(r_sf.id) then
        return jsonb_build_object('ok', false, 'error', 'See riik on juba lukustatud poolfinaalis');
      end if;
      delete from public.ev_round_entries where round_id = r_sf.id and entry_id = en.id;
    end loop;
    select id into r_fin from public.ev_rounds where event_id = ev_id and kind = 'final';
    insert into public.ev_round_entries (round_id, entry_id, sort_order)
      values (r_fin, en.id, en.sort_order) on conflict do nothing;
  end if;
  update public.ev_entries
     set country = v_country, iso = v_iso, artist = v_artist, song = v_song, auto_qualify = v_auto
   where id = en.id;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(ev_id, true));
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'See riik on juba nimekirjas');
end $$;

create or replace function public.ev_admin_remove_entry(p_code text, p_admin_pin text, p_entry_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  if exists (
    select 1 from public.ev_rounds r
     where r.event_id = ev_id and (r.locked_at is not null or now() >= r.lock_at)
  ) then
    return jsonb_build_object('ok', false, 'error', 'Pärast esimest lukku ei saa riike eemaldada');
  end if;
  delete from public.ev_entries where id = p_entry_id and event_id = ev_id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Riiki ei leitud'); end if;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(ev_id, true));
end $$;

create or replace function public.ev_admin_set_semi(p_code text, p_admin_pin text, p_entry_id uuid, p_kind text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; en public.ev_entries; rd public.ev_rounds; other public.ev_rounds;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  select * into en from public.ev_entries where id = p_entry_id and event_id = ev_id;
  if not found then return jsonb_build_object('ok', false, 'error', 'Riiki ei leitud'); end if;
  if p_kind is not null and p_kind not in ('sf1','sf2') then
    return jsonb_build_object('ok', false, 'error', 'Poolfinaal on sf1, sf2 või tühi');
  end if;
  if en.auto_qualify and p_kind is not null then
    return jsonb_build_object('ok', false, 'error', 'Otse finaalis olevat riiki ei saa poolfinaali panna');
  end if;
  -- eemalda teistest poolfinaalidest
  for other in select r.* from public.ev_rounds r
                join public.ev_round_entries re on re.round_id = r.id
               where r.event_id = ev_id and r.kind in ('sf1','sf2') and re.entry_id = en.id
  loop
    if p_kind is distinct from other.kind and public.ev__is_locked(other.id) then
      return jsonb_build_object('ok', false, 'error', 'Riik on juba lukustatud poolfinaalis');
    end if;
    if p_kind is distinct from other.kind then
      delete from public.ev_round_entries where round_id = other.id and entry_id = en.id;
    end if;
  end loop;
  if p_kind is not null then
    rd := public.ev__round(ev_id, p_kind);
    if public.ev__is_locked(rd.id) then
      return jsonb_build_object('ok', false, 'error', 'See poolfinaal on juba lukus');
    end if;
    insert into public.ev_round_entries (round_id, entry_id, sort_order)
      values (rd.id, en.id, en.sort_order) on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(ev_id, true));
end $$;

create or replace function public.ev_admin_set_qualifiers(
  p_code text, p_admin_pin text, p_kind text, p_qualifier_ids uuid[]
)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  a jsonb; ev_id uuid; rd public.ev_rounds; r_fin public.ev_rounds;
  ids uuid[]; n int; n_ent int; need int; eid uuid;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  if p_kind not in ('sf1','sf2') then
    return jsonb_build_object('ok', false, 'error', 'Voor on sf1 või sf2');
  end if;
  rd := public.ev__round(ev_id, p_kind);
  select count(*)::int into n_ent from public.ev_round_entries where round_id = rd.id;
  if n_ent < 2 then
    return jsonb_build_object('ok', false, 'error', 'Selles poolfinaalis pole veel riike');
  end if;
  need := least(rd.qualifier_count, n_ent);
  if exists (select 1 from unnest(coalesce(p_qualifier_ids,'{}')) x where x is null) then
    return jsonb_build_object('ok', false, 'error', 'Valikus ei tohi olla tühje kohti');
  end if;
  select array_agg(distinct x) into ids from unnest(coalesce(p_qualifier_ids,'{}')) as x;
  n := coalesce(array_length(ids, 1), 0);
  if n <> need then
    return jsonb_build_object('ok', false, 'error', 'Sisesta täpselt '||need||' edasipääsejat');
  end if;
  if (select count(*) from public.ev_round_entries where round_id = rd.id and entry_id = any(ids)) <> n then
    return jsonb_build_object('ok', false, 'error', 'Kõik edasipääsejad peavad olema selles poolfinaalis');
  end if;

  r_fin := public.ev__round(ev_id, 'final');
  -- eemalda selle PF endised finalistid, kes seekord edasi ei läinud
  delete from public.ev_round_entries re
   using public.ev_round_entries se, public.ev_entries e
   where re.round_id = r_fin.id
     and se.round_id = rd.id
     and se.entry_id = re.entry_id
     and e.id = re.entry_id
     and not e.auto_qualify
     and not (re.entry_id = any(ids));

  foreach eid in array ids loop
    insert into public.ev_round_entries (round_id, entry_id, sort_order)
      select r_fin.id, eid, e.sort_order from public.ev_entries e where e.id = eid
      on conflict do nothing;
  end loop;

  update public.ev_rounds set
    official_qualifiers = ids,
    results_at = now(),
    locked_at = coalesce(locked_at, now())
  where id = rd.id;

  perform public.ev__score_round(rd.id);
  return public.ev__event_core(ev_id, true) || jsonb_build_object('ok', true);
end $$;

create or replace function public.ev_admin_set_finalists(p_code text, p_admin_pin text, p_entry_ids uuid[])
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; rd public.ev_rounds; ids uuid[]; n int; i int;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  rd := public.ev__round(ev_id, 'final');
  if rd.official_ranking is not null then
    return jsonb_build_object('ok', false, 'error', 'Finaali tulemused on juba sisestatud. Tühista enne tulemused.');
  end if;
  if public.ev__is_locked(rd.id) and rd.locked_at is not null then
    return jsonb_build_object('ok', false, 'error', 'Finaal on lukus — finaliste enam muuta ei saa');
  end if;
  if exists (select 1 from unnest(coalesce(p_entry_ids,'{}')) x where x is null) then
    return jsonb_build_object('ok', false, 'error', 'Nimekirjas ei tohi olla tühje kohti');
  end if;
  select array_agg(distinct x) into ids from unnest(coalesce(p_entry_ids,'{}')) as x;
  n := coalesce(array_length(ids, 1), 0);
  if n < 2 then
    return jsonb_build_object('ok', false, 'error', 'Finaalis peab olema vähemalt 2 riiki');
  end if;
  if n > 40 then
    return jsonb_build_object('ok', false, 'error', 'Liiga palju finaliste');
  end if;
  if (select count(*) from public.ev_entries where event_id = ev_id and id = any(ids)) <> n then
    return jsonb_build_object('ok', false, 'error', 'Kõik finalistid peavad olema selle mängu riigid');
  end if;
  delete from public.ev_round_entries where round_id = rd.id;
  for i in 1..n loop
    insert into public.ev_round_entries (round_id, entry_id, sort_order)
      values (rd.id, ids[i], i);
  end loop;
  -- vanad finaaliennustused, mis ei klapi uue nimekirjaga, tühjendame
  update public.ev_picks set ranking = null, points = null, exact_hits = null, winner_hit = null, breakdown = null
   where round_id = rd.id
     and ranking is not null
     and (select count(*) from unnest(ranking) x where x = any(ids)) <> n;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(ev_id, true));
end $$;

create or replace function public.ev_admin_set_ranking(p_code text, p_admin_pin text, p_official_ranking uuid[])
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; rd public.ev_rounds; cleaned uuid[]; n int; n_ent int;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  rd := public.ev__round(ev_id, 'final');
  select count(*)::int into n_ent from public.ev_round_entries where round_id = rd.id;
  if n_ent < 2 then
    return jsonb_build_object('ok', false, 'error', 'Finaalinimekiri on tühi');
  end if;
  if p_official_ranking is null or exists (select 1 from unnest(p_official_ranking) x where x is null) then
    return jsonb_build_object('ok', false, 'error', 'Sisesta vähemalt 1. koht');
  end if;
  select array_agg(x) into cleaned from unnest(p_official_ranking) as x;
  n := coalesce(array_length(cleaned, 1), 0);
  if n < 1 then return jsonb_build_object('ok', false, 'error', 'Sisesta vähemalt 1. koht'); end if;
  if (select count(distinct x) from unnest(cleaned) x) <> n then
    return jsonb_build_object('ok', false, 'error', 'Iga riik tohib olla ainult üks kord');
  end if;
  if n > n_ent then return jsonb_build_object('ok', false, 'error', 'Liiga palju kohti'); end if;
  if (select count(*) from public.ev_round_entries where round_id = rd.id and entry_id = any(cleaned)) <> n then
    return jsonb_build_object('ok', false, 'error', 'Kõik kohad peavad olema finalistid');
  end if;

  update public.ev_rounds set
    official_ranking = cleaned,
    results_at = now(),
    locked_at = coalesce(locked_at, now())
  where id = rd.id;

  perform public.ev__score_round(rd.id);
  return public.ev__event_core(ev_id, true) || jsonb_build_object('ok', true);
end $$;

create or replace function public.ev_admin_clear_results(p_code text, p_admin_pin text, p_kind text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev_id uuid; rd public.ev_rounds;
begin
  a := public.ev__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  ev_id := (a->>'event_id')::uuid;
  if p_kind is not null and p_kind not in ('sf1','sf2','final') then
    return jsonb_build_object('ok', false, 'error', 'Voor on sf1, sf2, final või tühi (kõik)');
  end if;
  for rd in select * from public.ev_rounds
             where event_id = ev_id and (p_kind is null or kind = p_kind)
  loop
    update public.ev_rounds
       set official_qualifiers = null, official_ranking = null, results_at = null
     where id = rd.id;
    update public.ev_picks
       set points = null, exact_hits = null, winner_hit = null, breakdown = null
     where round_id = rd.id;
    -- automaatselt loodud "vahelejäänud" read ilma ennustuseta kustutame
    delete from public.ev_picks
     where round_id = rd.id and ranking is null and qualifier_ids is null;
  end loop;
  return jsonb_build_object('ok', true, 'event', public.ev__event_core(ev_id, true));
end $$;

-- ---------------------------------------------------------------
-- Õigused
-- ---------------------------------------------------------------
revoke all on function public.ev__check_player_pin(uuid, text) from public, anon, authenticated;
revoke all on function public.ev__admin_auth(text, text) from public, anon, authenticated;
revoke all on function public.ev__round(uuid, text) from public, anon, authenticated;
revoke all on function public.ev__is_locked(uuid) from public, anon, authenticated;
revoke all on function public.ev__entries_json(uuid) from public, anon, authenticated;
revoke all on function public.ev__round_entry_ids(uuid) from public, anon, authenticated;
revoke all on function public.ev__ratings_summary(uuid) from public, anon, authenticated;
revoke all on function public.ev__winner_votes(uuid) from public, anon, authenticated;
revoke all on function public.ev__roster(uuid) from public, anon, authenticated;
revoke all on function public.ev__picks_public(uuid, boolean) from public, anon, authenticated;
revoke all on function public.ev__score_qualifiers(uuid[], uuid[]) from public, anon, authenticated;
revoke all on function public.ev__score_round(uuid) from public, anon, authenticated;
revoke all on function public.ev__season_json(uuid, boolean) from public, anon, authenticated;
revoke all on function public.ev__round_json(uuid, boolean) from public, anon, authenticated;
revoke all on function public.ev__event_core(uuid, boolean) from public, anon, authenticated;
revoke all on function public.ev__seed_2027(uuid) from public, anon, authenticated;

grant execute on function public.ev_create_event(text, text, timestamptz, timestamptz, timestamptz, boolean) to anon, authenticated;
grant execute on function public.ev_event_info(text) to anon, authenticated;
grant execute on function public.ev_join(text, text, text) to anon, authenticated;
grant execute on function public.ev_me(text, text, text) to anon, authenticated;
grant execute on function public.ev_submit_qualifiers(text, text, text, text, uuid[]) to anon, authenticated;
grant execute on function public.ev_submit_ranking(text, text, text, uuid[]) to anon, authenticated;
grant execute on function public.ev_rate(text, text, text, uuid, int) to anon, authenticated;
grant execute on function public.ev_admin_status(text, text) to anon, authenticated;
grant execute on function public.ev_admin_set_lock(text, text, text, timestamptz) to anon, authenticated;
grant execute on function public.ev_admin_lock_now(text, text, text) to anon, authenticated;
grant execute on function public.ev_admin_reopen(text, text, text, timestamptz) to anon, authenticated;
grant execute on function public.ev_admin_add_entry(text, text, text, text, text, text, boolean) to anon, authenticated;
grant execute on function public.ev_admin_update_entry(text, text, uuid, text, text, text, text, boolean) to anon, authenticated;
grant execute on function public.ev_admin_remove_entry(text, text, uuid) to anon, authenticated;
grant execute on function public.ev_admin_set_semi(text, text, uuid, text) to anon, authenticated;
grant execute on function public.ev_admin_set_qualifiers(text, text, text, uuid[]) to anon, authenticated;
grant execute on function public.ev_admin_set_finalists(text, text, uuid[]) to anon, authenticated;
grant execute on function public.ev_admin_set_ranking(text, text, uuid[]) to anon, authenticated;
grant execute on function public.ev_admin_clear_results(text, text, text) to anon, authenticated;

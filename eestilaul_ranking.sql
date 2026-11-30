-- Eesti Laul: järjesta kõik lood, karistus = |ennustatud koht − tegelik koht|.
-- Väikseim summa võidab, 0 = täiuslik. Viik: rohkem täpseid kohti, siis õige võitja.
--
-- Additive / ohutu: uusi veerge ja funktsioone, vanu el_ veerge ei kustutata.
-- Vanad RPC-d (el_submit_picks, el_admin_set_results) jäävad live-lehe jaoks alles.
-- Uus UI kasutab el_submit_ranking ja el_admin_set_ranking.
-- Kontroll (enne rakendamist): public.el_events oli tühi, päris mänge ei olnud.
--
-- Taaskasutus: public.rank_penalty_score(predicted, official) on puhas funktsioon
-- (ilma tabeliteta), mida saab kasutada ka Eurovisiooni ennustusmängus.

alter table public.el_events
  add column if not exists official_ranking uuid[];

alter table public.el_picks
  add column if not exists ranking uuid[];

alter table public.el_picks
  add column if not exists exact_hits int;

-- ---------------------------------------------------------------
-- Ühine punktituum (Eurovisioon saab sama funktsiooni välja kutsuda)
-- p_predicted[i] = lugu, kellele mängija andis koha i (1-põhine)
-- p_official[i]  = lugu, kes tegelikult sai koha i; lühem massiiv = osaline tulemus
-- Igale teadaolevale ametlikule kohale: karistus += |ennustus − tegelik|.
-- ---------------------------------------------------------------
create or replace function public.rank_penalty_score(p_predicted uuid[], p_official uuid[])
returns jsonb
language plpgsql
immutable
set search_path = public
as $$
declare
  pred uuid[] := coalesce(p_predicted, '{}');
  off  uuid[] := coalesce(p_official, '{}');
  n_off int := coalesce(array_length(off, 1), 0);
  n_pred int := coalesce(array_length(pred, 1), 0);
  i int;
  eid uuid;
  pred_place int;
  delta int;
  penalty int := 0;
  exact int := 0;
  known int := 0;
  bd jsonb := '[]'::jsonb;
begin
  if n_off = 0 or n_pred = 0 then
    return jsonb_build_object(
      'penalty', null,
      'exact_hits', 0,
      'winner_hit', false,
      'scored_places', 0,
      'complete', false,
      'breakdown', bd
    );
  end if;

  for i in 1..n_off loop
    eid := off[i];
    if eid is null then continue; end if;
    pred_place := array_position(pred, eid);
    if pred_place is null then continue; end if;
    known := known + 1;
    delta := abs(pred_place - i);
    penalty := penalty + delta;
    if delta = 0 then exact := exact + 1; end if;
    bd := bd || jsonb_build_array(jsonb_build_object(
      'entry_id', eid,
      'official', i,
      'predicted', pred_place,
      'penalty', delta
    ));
  end loop;

  return jsonb_build_object(
    'penalty', penalty,
    'exact_hits', exact,
    'winner_hit', (off[1] is not null and n_pred >= 1 and pred[1] = off[1]),
    'scored_places', known,
    'complete', known > 0 and known = n_pred,
    'breakdown', bd
  );
end $$;

create or replace function public.el__score_event(p_event uuid)
returns void
language plpgsql security definer set search_path = public, extensions
as $$
declare
  ev public.el_events;
  pk public.el_picks;
  official uuid[];
  pred uuid[];
  sc jsonb;
  -- vana (kõrgem on parem) skoor ainult siis, kui uut tabelit pole
  use_legacy boolean;
  bq public.el_bonus_questions;
  pts int;
  bd jsonb;
  top3 uuid[];
  sid uuid;
  ans jsonb;
  official_ans jsonb;
  d numeric;
  addp int;
begin
  select * into ev from public.el_events where id = p_event;
  if not found then return; end if;

  official := ev.official_ranking;
  if official is null and ev.winner_id is not null then
    official := array_remove(array[ev.winner_id, ev.place2_id, ev.place3_id], null);
  end if;

  use_legacy := (ev.official_ranking is null);

  if not use_legacy then
    for pk in select * from public.el_picks where event_id = p_event loop
      pred := pk.ranking;
      if pred is null and pk.winner_id is not null then
        pred := array_remove(array[pk.winner_id, pk.place2_id, pk.place3_id], null);
      end if;
      sc := public.rank_penalty_score(pred, official);
      update public.el_picks
         set points = (sc->>'penalty')::int,
             exact_hits = (sc->>'exact_hits')::int,
             breakdown = sc
       where id = pk.id;
    end loop;
    return;
  end if;

  -- Vana punktisüsteem (live-leht enne merget): jääb alles, kui official_ranking on tühi.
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
    for bq in select * from public.el_bonus_questions where event_id = ev.id and official_answer is not null
              order by sort_order, created_at loop
      official_ans := bq.official_answer;
      ans := pk.bonus_answers -> bq.id::text;
      if ans is null or ans = 'null'::jsonb then continue; end if;
      addp := 0;
      if bq.kind = 'number' then
        if jsonb_typeof(ans) in ('number', 'string') and jsonb_typeof(official_ans) in ('number', 'string') then
          d := abs((ans #>> '{}')::numeric - (official_ans #>> '{}')::numeric);
          if d = 0 then addp := 8;
          elsif d <= 2 then addp := 5;
          elsif d <= 5 then addp := 3;
          elsif d <= 10 then addp := 1;
          end if;
        end if;
      elsif bq.kind in ('yesno','entry','choice') then
        if (ans = official_ans) or ((ans #>> '{}') = (official_ans #>> '{}')) then addp := 5; end if;
      end if;
      if addp > 0 then
        pts := pts + addp;
        bd := bd || jsonb_build_array(jsonb_build_object('key','bonus','label',bq.prompt,'points',addp,'question_id',bq.id));
      end if;
    end loop;
    update public.el_picks set points = pts, breakdown = bd where id = pk.id;
  end loop;
end $$;

create or replace function public.el__picks_public(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', p.name,
           'ranking', to_jsonb(k.ranking),
           'winner_id', coalesce((k.ranking)[1], k.winner_id),
           'place2_id', k.place2_id,
           'place3_id', k.place3_id,
           'superfinal_ids', to_jsonb(k.superfinal_ids),
           'bonus_answers', k.bonus_answers,
           'points', k.points,
           'penalty', k.points,
           'exact_hits', k.exact_hits,
           'winner_hit', case when k.breakdown ? 'winner_hit' then (k.breakdown->>'winner_hit')::boolean else null end,
           'scored_places', case when k.breakdown ? 'scored_places' then (k.breakdown->>'scored_places')::int else null end,
           'breakdown', k.breakdown,
           'submitted_at', k.submitted_at)
           order by
             case when k.exact_hits is not null then k.points end asc nulls last,
             k.exact_hits desc nulls last,
             case when k.breakdown ? 'winner_hit' then (k.breakdown->>'winner_hit')::boolean end desc nulls last,
             case when k.exact_hits is null then k.points end desc nulls last,
             k.submitted_at,
             p.created_at), '[]'::jsonb)
    from public.el_picks k
    join public.el_players p on p.id = k.player_id
   where k.event_id = p_event;
$$;

create or replace function public.el__winner_votes(p_event uuid)
returns jsonb
language sql stable security definer set search_path = public, extensions
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'entry_id', winner_id, 'count', n)
           order by n desc), '[]'::jsonb)
    from (
      select coalesce((ranking)[1], winner_id) as winner_id, count(*)::int as n
        from public.el_picks
       where event_id = p_event
         and coalesce((ranking)[1], winner_id) is not null
       group by 1
    ) s;
$$;

create or replace function public.el__event_core(p_event uuid)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare ev public.el_events; locked boolean; has_results boolean; n_ent int; n_off int;
begin
  select * into ev from public.el_events where id = p_event;
  if not found then return jsonb_build_object('ok', false, 'error', 'Mängu ei leitud'); end if;
  locked := ev.locked_at is not null or now() >= ev.lock_at;
  select count(*)::int into n_ent from public.el_entries where event_id = ev.id;
  n_off := coalesce(array_length(ev.official_ranking, 1), 0);
  has_results := n_off > 0
                 or ev.winner_id is not null or ev.superfinal_ids is not null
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
    'results', case when locked and has_results
      then jsonb_build_object(
        'official_ranking', to_jsonb(ev.official_ranking),
        'winner_id', coalesce((ev.official_ranking)[1], ev.winner_id),
        'place2_id', coalesce((ev.official_ranking)[2], ev.place2_id),
        'place3_id', coalesce((ev.official_ranking)[3], ev.place3_id),
        'superfinal_ids', to_jsonb(coalesce(
          ev.official_ranking[1:3],
          ev.superfinal_ids)),
        'partial', n_off > 0 and n_off < n_ent,
        'scored_places', n_off,
        'results_at', ev.results_at)
      else null end,
    'picks', case when locked then public.el__picks_public(ev.id) else null end,
    'ratings', case when locked then public.el__ratings_summary(ev.id) else null end,
    'winner_votes', case when locked then public.el__winner_votes(ev.id) else null end,
    'has_results', has_results and locked
  );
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
        'ranking', to_jsonb(mypick.ranking),
        'winner_id', coalesce((mypick.ranking)[1], mypick.winner_id),
        'place2_id', mypick.place2_id,
        'place3_id', mypick.place3_id,
        'superfinal_ids', to_jsonb(mypick.superfinal_ids),
        'bonus_answers', mypick.bonus_answers,
        'points', mypick.points,
        'penalty', mypick.points,
        'exact_hits', mypick.exact_hits,
        'breakdown', mypick.breakdown,
        'submitted_at', mypick.submitted_at
      ) else null end,
      'ratings', myratings
    )
  );
end $$;

create or replace function public.el__validate_ranking(p_event uuid, p_ranking uuid[], p_allow_partial boolean)
returns text
language plpgsql stable security definer set search_path = public, extensions
as $$
declare n_ent int; n int; cleaned uuid[];
begin
  select count(*)::int into n_ent from public.el_entries where event_id = p_event;
  if p_ranking is null then return 'Järjesta kõik lood'; end if;
  if exists (select 1 from unnest(p_ranking) x where x is null) then
    return 'Järjestuses ei tohi olla tühje kohti';
  end if;
  select array_agg(x) into cleaned from unnest(p_ranking) as x;
  n := coalesce(array_length(cleaned, 1), 0);
  if n = 0 then return 'Järjesta lood'; end if;
  if (select count(distinct x) from unnest(cleaned) x) <> n then
    return 'Iga lugu tohib järjestuses olla ainult üks kord';
  end if;
  if (select count(*) from public.el_entries where event_id = p_event and id = any(cleaned)) <> n then
    return 'Järjestuses on lugu, mis ei kuulu sellesse mängu';
  end if;
  if p_allow_partial then
    if n > n_ent then return 'Liiga palju kohti'; end if;
  else
    if n <> n_ent then
      return 'Järjesta kõik lood ('||n_ent||')';
    end if;
  end if;
  return null;
end $$;

create or replace function public.el_submit_ranking(p_code text, p_name text, p_pin text, p_ranking uuid[])
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare ev public.el_events; p public.el_players; err text;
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
  err := public.el__validate_ranking(ev.id, p_ranking, false);
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;

  insert into public.el_picks (
      event_id, player_id, ranking,
      winner_id, place2_id, place3_id, superfinal_ids,
      bonus_answers, submitted_at, updated_at)
    values (
      ev.id, p.id, p_ranking,
      p_ranking[1], p_ranking[2], p_ranking[3],
      case when ev.has_superfinal and coalesce(array_length(p_ranking,1),0) >= 3
           then p_ranking[1:3] else null end,
      '{}'::jsonb, now(), now())
    on conflict (player_id) do update set
      ranking = excluded.ranking,
      winner_id = excluded.winner_id,
      place2_id = excluded.place2_id,
      place3_id = excluded.place3_id,
      superfinal_ids = excluded.superfinal_ids,
      updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.el_admin_set_ranking(p_code text, p_admin_pin text, p_official_ranking uuid[])
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare a jsonb; ev public.el_events; err text; n int;
begin
  a := public.el__admin_auth(p_code, p_admin_pin);
  if not (a->>'ok')::boolean then return a; end if;
  select * into ev from public.el_events where id = (a->>'event_id')::uuid for update;
  err := public.el__validate_ranking(ev.id, p_official_ranking, true);
  if err is not null then return jsonb_build_object('ok', false, 'error', err); end if;
  n := coalesce(array_length(p_official_ranking, 1), 0);
  if n < 1 then return jsonb_build_object('ok', false, 'error', 'Sisesta vähemalt 1. koht'); end if;

  update public.el_events set
    official_ranking = p_official_ranking,
    winner_id = p_official_ranking[1],
    place2_id = p_official_ranking[2],
    place3_id = p_official_ranking[3],
    superfinal_ids = case when n >= 3 then p_official_ranking[1:3] else ev.superfinal_ids end,
    results_at = now(),
    locked_at = coalesce(ev.locked_at, now())
  where id = ev.id;

  perform public.el__score_event(ev.id);
  return public.el__event_core(ev.id) || jsonb_build_object('admin', true, 'picks', public.el__picks_public(ev.id));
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
         superfinal_ids = null, official_ranking = null, results_at = null
   where id = ev_id;
  update public.el_bonus_questions set official_answer = null where event_id = ev_id;
  update public.el_picks set points = null, exact_hits = null, breakdown = null where event_id = ev_id;
  return jsonb_build_object('ok', true);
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
  if ev.results_at is not null or ev.winner_id is not null or ev.superfinal_ids is not null
     or ev.official_ranking is not null then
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

revoke all on function public.rank_penalty_score(uuid[], uuid[]) from public, anon, authenticated;
revoke all on function public.el__validate_ranking(uuid, uuid[], boolean) from public, anon, authenticated;

grant execute on function public.el_submit_ranking(text, text, text, uuid[]) to anon, authenticated;
grant execute on function public.el_admin_set_ranking(text, text, uuid[]) to anon, authenticated;

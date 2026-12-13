-- =====================================================================
-- PolyRank : périmètres Elo 1V1 et 2V2 fixés par le format du match
--
-- recompute_ratings() rangeait un match en 1V1 dès qu'il n'y avait qu'un
-- compte lié par camp, et en 2V2 dès qu'il y en avait deux. Un 2v2 avec un
-- invité de chaque côté comptait donc comme un 1v1 (le joueur obtenait un
-- Elo 1v1 sans avoir joué de match 1V1), et un 3v3 à deux comptes par camp
-- comme un duo. Les périmètres exigent désormais aussi le bon format.
-- Le périmètre GLOBAL ne change pas.
-- =====================================================================

create or replace function public.recompute_ratings()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  K  constant numeric := 40;
  R0 constant numeric := 1000;
  m       record;
  a_ids   uuid[];
  b_ids   uuid[];
  na      int;
  nb      int;
  ra      numeric;
  rb      numeric;
  ea      numeric;
  d       numeric;
  da      numeric;
  db      numeric;
  a_won   boolean;
  a_lo uuid; a_hi uuid;
  b_lo uuid; b_hi uuid;
begin
  perform pg_advisory_xact_lock(hashtext('recompute_ratings'));

  drop table if exists _pr;
  drop table if exists _dr;
  drop table if exists _hist;
  drop table if exists _duo_hist;
  create temp table _pr (
    game_id uuid, profile_id uuid, scope text,
    rating numeric, played int, won int, lost int,
    primary key (game_id, profile_id, scope)
  ) on commit drop;
  create temp table _dr (
    game_id uuid, lo uuid, hi uuid,
    rating numeric, played int, won int, lost int,
    primary key (game_id, lo, hi)
  ) on commit drop;
  create temp table _hist (
    game_id uuid, profile_id uuid, scope text,
    match_id uuid, rating numeric, played_at timestamptz
  ) on commit drop;
  create temp table _duo_hist (
    game_id uuid, lo uuid, hi uuid,
    match_id uuid, rating numeric, played_at timestamptz
  ) on commit drop;

  -- Les matchs amicaux (is_friendly = true) sont exclus du calcul Élo.
  for m in
    select id, game_id, format, winner_side, played_at
      from public.matches
     where not is_friendly
     order by played_at asc, created_at asc, id asc
  loop
    if m.winner_side not in ('A', 'B') then
      continue;
    end if;
    a_won := (m.winner_side = 'A');

    select array_agg(profile_id) into a_ids
      from public.match_participants
     where match_id = m.id and side = 'A' and profile_id is not null;
    select array_agg(profile_id) into b_ids
      from public.match_participants
     where match_id = m.id and side = 'B' and profile_id is not null;

    na := coalesce(array_length(a_ids, 1), 0);
    nb := coalesce(array_length(b_ids, 1), 0);

    if na = 0 or nb = 0 then
      continue;
    end if;

    -- ===================== Périmètre GLOBAL (tous les matchs) =====================
    select coalesce(avg(coalesce(p.rating, R0)), R0) into ra
      from unnest(a_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';
    select coalesce(avg(coalesce(p.rating, R0)), R0) into rb
      from unnest(b_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';

    ea := 1 / (1 + power(10, (rb - ra) / 400));
    d  := case when a_won then K * (1 - ea) else K * ea end;
    da := case when a_won then d else -d end;
    db := -da;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + da, 1, case when a_won then 1 else 0 end, case when a_won then 0 else 1 end
      from unnest(a_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + da, played = _pr.played + 1,
          won = _pr.won + case when a_won then 1 else 0 end,
          lost = _pr.lost + case when a_won then 0 else 1 end;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + db, 1, case when a_won then 0 else 1 end, case when a_won then 1 else 0 end
      from unnest(b_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + db, played = _pr.played + 1,
          won = _pr.won + case when a_won then 0 else 1 end,
          lost = _pr.lost + case when a_won then 1 else 0 end;

    insert into _hist (game_id, profile_id, scope, match_id, rating, played_at)
    select m.game_id, t.pid, 'GLOBAL', m.id, pr.rating, m.played_at
      from unnest(a_ids || b_ids) t(pid)
      join _pr pr on pr.game_id = m.game_id and pr.profile_id = t.pid and pr.scope = 'GLOBAL';

    -- ===================== Périmètre 1V1 (un contre un) =====================
    if m.format = '1V1' and na = 1 and nb = 1 then
      ra := coalesce((select rating from _pr
                       where game_id = m.game_id and profile_id = a_ids[1] and scope = '1V1'), R0);
      rb := coalesce((select rating from _pr
                       where game_id = m.game_id and profile_id = b_ids[1] and scope = '1V1'), R0);
      ea := 1 / (1 + power(10, (rb - ra) / 400));
      d  := case when a_won then K * (1 - ea) else K * ea end;
      da := case when a_won then d else -d end;
      db := -da;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      values (m.game_id, a_ids[1], '1V1', R0 + da, 1,
              case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + da, played = _pr.played + 1,
            won = _pr.won + case when a_won then 1 else 0 end,
            lost = _pr.lost + case when a_won then 0 else 1 end;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      values (m.game_id, b_ids[1], '1V1', R0 + db, 1,
              case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + db, played = _pr.played + 1,
            won = _pr.won + case when a_won then 0 else 1 end,
            lost = _pr.lost + case when a_won then 1 else 0 end;

      insert into _hist (game_id, profile_id, scope, match_id, rating, played_at)
      select m.game_id, t.pid, '1V1', m.id, pr.rating, m.played_at
        from unnest(array[a_ids[1], b_ids[1]]) t(pid)
        join _pr pr on pr.game_id = m.game_id and pr.profile_id = t.pid and pr.scope = '1V1';
    end if;

    -- ===================== Périmètre 2V2 (duo, paire = entité) =====================
    if m.format = '2V2' and na = 2 and nb = 2 then
      a_lo := least(a_ids[1], a_ids[2]); a_hi := greatest(a_ids[1], a_ids[2]);
      b_lo := least(b_ids[1], b_ids[2]); b_hi := greatest(b_ids[1], b_ids[2]);

      ra := coalesce((select rating from _dr
                       where game_id = m.game_id and lo = a_lo and hi = a_hi), R0);
      rb := coalesce((select rating from _dr
                       where game_id = m.game_id and lo = b_lo and hi = b_hi), R0);
      ea := 1 / (1 + power(10, (rb - ra) / 400));
      d  := case when a_won then K * (1 - ea) else K * ea end;
      da := case when a_won then d else -d end;
      db := -da;

      insert into _dr (game_id, lo, hi, rating, played, won, lost)
      values (m.game_id, a_lo, a_hi, R0 + da, 1,
              case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
      on conflict (game_id, lo, hi) do update
        set rating = _dr.rating + da, played = _dr.played + 1,
            won = _dr.won + case when a_won then 1 else 0 end,
            lost = _dr.lost + case when a_won then 0 else 1 end;

      insert into _dr (game_id, lo, hi, rating, played, won, lost)
      values (m.game_id, b_lo, b_hi, R0 + db, 1,
              case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
      on conflict (game_id, lo, hi) do update
        set rating = _dr.rating + db, played = _dr.played + 1,
            won = _dr.won + case when a_won then 0 else 1 end,
            lost = _dr.lost + case when a_won then 1 else 0 end;

      insert into _duo_hist (game_id, lo, hi, match_id, rating, played_at)
      values (m.game_id, a_lo, a_hi, m.id,
              (select rating from _dr where game_id = m.game_id and lo = a_lo and hi = a_hi),
              m.played_at);
      insert into _duo_hist (game_id, lo, hi, match_id, rating, played_at)
      values (m.game_id, b_lo, b_hi, m.id,
              (select rating from _dr where game_id = m.game_id and lo = b_lo and hi = b_hi),
              m.played_at);
    end if;
  end loop;

  truncate public.player_ratings;
  truncate public.duo_ratings;
  truncate public.rating_history;
  truncate public.duo_rating_history;

  insert into public.player_ratings (game_id, profile_id, scope, rating, played, won, lost, updated_at)
    select game_id, profile_id, scope, round(rating, 2), played, won, lost, now() from _pr;
  insert into public.duo_ratings (game_id, profile_lo, profile_hi, rating, played, won, lost, updated_at)
    select game_id, lo, hi, round(rating, 2), played, won, lost, now() from _dr;
  insert into public.rating_history (game_id, profile_id, scope, match_id, rating, played_at)
    select game_id, profile_id, scope, match_id, round(rating, 2), played_at from _hist;
  insert into public.duo_rating_history (game_id, profile_lo, profile_hi, match_id, rating, played_at)
    select game_id, lo, hi, match_id, round(rating, 2), played_at from _duo_hist;
end;
$$;

select public.recompute_ratings();

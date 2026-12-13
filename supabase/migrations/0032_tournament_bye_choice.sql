-- =====================================================================
-- PolyRank — exemptés : les vrais meilleurs (retours de test)
--
-- Quand les qualifiés ne remplissent pas un arbre de 4, 8, 16…, l'organisateur
-- choisit au lancement entre un arbre avec exemptés (par défaut) et un
-- barrage (params.barrage). Les exemptions vont aux MEILLEURS qualifiés :
-- sauter un tour est un avantage, le donner aux plus faibles récompenserait
-- une mauvaise poule.
--
-- Défaut corrigé : parmi les premiers de poule (puis parmi les deuxièmes…),
-- l'ordre suivait la lettre de la poule. Avec 3 poules et 2 exemptions, les
-- 1ers des poules A et B passaient, même si celui de la C avait un meilleur
-- bilan. À rang égal, les équipes de poules différentes sont désormais
-- classées au ratio (victoires par match, puis différence et buts marqués par
-- match), puis à l'Elo au lancement. Et un premier tour ne fait pas rejouer
-- un match de poule quand un échange entre équipes de même rang peut l'éviter.
--
-- (Une première version de cette migration, « toujours un barrage », jamais
-- appliquée, a été retirée : elle supprimait ce choix.)
-- =====================================================================

-- Qualifiés directs, rang par rang, classés entre poules au ratio.
create or replace function public.tournament_direct_candidates(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns table (ord int, entrant_id uuid, group_id uuid, tier int)
language sql
stable
security definer
set search_path = public
as $$
  with ranked as (
    select g.id as group_id,
           r.entrant_id, r.won, r.played, r.goals_for, r.goals_against,
           row_number() over (partition by g.id order by r.rank) as qual_rank
      from tournament_groups g
      cross join lateral tournament_group_ranking(g.id) r
      join tournament_entrants e on e.id = r.entrant_id
     where g.tournament_id = p_tournament_id
       and g.kind = 'POULE'
       and (e.status = 'ACTIF' or e.abandoned_at > p_as_of)
  )
  select row_number() over (
           order by x.qual_rank,
                    x.won::numeric / nullif(x.played, 0) desc nulls last,
                    (x.goals_for - x.goals_against)::numeric / nullif(x.played, 0) desc nulls last,
                    x.goals_for::numeric / nullif(x.played, 0) desc nulls last,
                    e.seed_rating desc nulls last,
                    e.seed
         )::int,
         x.entrant_id, x.group_id, x.qual_rank::int
    from ranked x
    join tournament_entrants e on e.id = x.entrant_id
   where x.qual_rank <= (
     select coalesce((params ->> 'qualifies_par_poule')::int, 2)
       from tournaments where id = p_tournament_id
   )
   order by 1;
$$;

create or replace function public.tournament_direct_seeds(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns uuid[]
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(array_agg(entrant_id order by ord), array[]::uuid[])
    from tournament_direct_candidates(p_tournament_id, p_as_of);
$$;

-- Qualifiés directs dans l'ordre des têtes de série, avec un premier tour
-- sans match de poule rejoué : dans un arbre de taille S, la tête de série i
-- affronte la S + 1 - i. Si les deux viennent de la même poule, on échange
-- l'adversaire avec une équipe de même rang, plus bas dans l'ordre. Les
-- exemptés (têtes de série 1 à S - n) ne bougent jamais.
create or replace function public.tournament_avoid_rematches(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns uuid[]
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_l    uuid[];
  v_g    uuid[];
  v_r    int[];
  v_n    int;
  v_size int := 1;
  v_i    int;
  v_j    int;
  v_k    int;
  v_tmp  uuid;
  v_tr   int;
begin
  select coalesce(array_agg(entrant_id order by ord), array[]::uuid[]),
         coalesce(array_agg(group_id order by ord), array[]::uuid[]),
         coalesce(array_agg(tier order by ord), array[]::int[])
    into v_l, v_g, v_r
    from tournament_direct_candidates(p_tournament_id, p_as_of);

  v_n := coalesce(array_length(v_l, 1), 0);
  while v_size < v_n loop v_size := v_size * 2; end loop;

  for v_i in 1..(v_size / 2) loop
    v_j := v_size + 1 - v_i;
    continue when v_j > v_n or v_g[v_i] <> v_g[v_j];

    for v_k in (v_size / 2 + 1)..v_n loop
      if v_k <> v_j
         and v_r[v_k] = v_r[v_j]
         and v_g[v_k] <> v_g[v_i]
         and v_g[v_j] <> v_g[v_size + 1 - v_k] then
        v_tmp := v_l[v_j]; v_l[v_j] := v_l[v_k]; v_l[v_k] := v_tmp;
        v_tmp := v_g[v_j]; v_g[v_j] := v_g[v_k]; v_g[v_k] := v_tmp;
        v_tr  := v_r[v_j]; v_r[v_j] := v_r[v_k]; v_r[v_k] := v_tr;
        exit;
      end if;
    end loop;
  end loop;

  return v_l;
end;
$$;

-- Têtes de série de la phase finale : exemptés ou barrage, au choix.
create or replace function public.tournament_qualified_seeds(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns uuid[]
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_q      int;
  v_direct uuid[];
  v_shape  record;
  v_m      int;
  v_b      uuid[];
  v_bg     uuid[];
  v_i      int;
  v_j      int;
  v_k      int;
  v_tmp    uuid;
begin
  v_direct := tournament_direct_seeds(p_tournament_id, p_as_of);
  select * into v_shape from tournament_barrage_shape(p_tournament_id, p_as_of);
  if not coalesce(v_shape.feasible, false) then
    -- Arbre avec exemptés : les meilleurs sautent le premier tour, les autres
    -- le jouent entre eux. On évite qu'il rejoue un match de poule.
    return tournament_avoid_rematches(p_tournament_id, p_as_of);
  end if;

  select coalesce((params ->> 'qualifies_par_poule')::int, 2) into v_q
    from tournaments where id = p_tournament_id;
  v_m := v_shape.missing;

  if v_shape.near >= 2 * v_m then
    -- Assez de presque qualifiés : les 2M meilleurs.
    select array_agg(entrant_id order by ord), array_agg(group_id order by ord)
      into v_b, v_bg
      from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 1)
     where ord <= 2 * v_m;
  else
    -- Tous les presque qualifiés, complétés par les meilleurs suivants.
    select array_agg(entrant_id order by lvl, ord), array_agg(group_id order by lvl, ord)
      into v_b, v_bg
      from (
        select 1 as lvl, ord, entrant_id, group_id
          from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 1)
        union all
        select 2, ord, entrant_id, group_id
          from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 2)
         where ord <= 2 * v_m - v_shape.near
      ) z;
  end if;

  -- Les barrages opposent le i-ème au (2M + 1 - i)-ème. On évite qu'ils
  -- rejouent un match de poule en échangeant les moins bien classés.
  for v_i in 1..v_m loop
    v_j := 2 * v_m + 1 - v_i;
    if v_bg[v_i] = v_bg[v_j] then
      for v_k in (v_m + 1)..(2 * v_m) loop
        if v_k <> v_j
           and v_bg[v_k] <> v_bg[v_i]
           and v_bg[v_j] <> v_bg[2 * v_m + 1 - v_k] then
          v_tmp := v_b[v_j];  v_b[v_j] := v_b[v_k];  v_b[v_k] := v_tmp;
          v_tmp := v_bg[v_j]; v_bg[v_j] := v_bg[v_k]; v_bg[v_k] := v_tmp;
          exit;
        end if;
      end loop;
    end if;
  end loop;

  return v_direct || v_b;
end;
$$;

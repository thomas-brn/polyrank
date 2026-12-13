-- =====================================================================
-- PolyRank — tournois (palier 1 : tables, contraintes, RLS)
--
-- Un tournoi est un CONTENEUR de matchs normaux : chaque manche jouée crée
-- une vraie ligne `matches` (+ `match_participants`), donc l'Elo, l'historique
-- et les stats de profil fonctionnent sans modification.
--
-- Vocabulaire (voir docs/TOURNOIS.md) :
--   équipe (entrant)  : 1 ou 2 joueurs, identité stable même si la composition change
--   poule (group)     : groupe où toutes les équipes se rencontrent
--   rencontre (tie)   : une case du tournoi, A contre B, en BO1 / BO3 / BO5
--   manche (leg)      : une partie réellement jouée = une ligne `matches`
-- =====================================================================

-- =====================================================================
-- tournaments
-- =====================================================================
create table public.tournaments (
  id          uuid primary key default gen_random_uuid(),
  game_id     uuid not null references public.games (id),
  name        text not null check (length(btrim(name)) between 2 and 60),
  created_by  uuid not null references public.profiles (id),
  team_size   int  not null default 1 check (team_size in (1, 2)),

  -- Type et paramètres : choisis AU LANCEMENT (l'effectif n'est pas connu avant).
  type        text check (type in ('ELIM_SIMPLE', 'ROUND_ROBIN', 'POULES_FINALES')),
  params      jsonb not null default '{}'::jsonb,

  seeding     text not null default 'ELO'
                check (seeding in ('ELO', 'ALEATOIRE', 'MANUEL')),
  score_entry text not null default 'JOUEURS'
                check (score_entry in ('JOUEURS', 'ORGANISATEUR')),

  -- Classé ou non : modifiable en BROUILLON, verrouillé au lancement.
  -- Toutes les manches héritent de is_friendly = not is_rated.
  is_rated    boolean not null default true,

  status      text not null default 'BROUILLON'
                check (status in ('BROUILLON', 'EN_COURS', 'TERMINE', 'ANNULE')),
  location    text,
  started_at  timestamptz,
  finished_at timestamptz,
  winner_entrant_id uuid,                        -- FK ajoutée après tournament_entrants
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),

  -- Le type est obligatoire dès que le tournoi est lancé.
  constraint tournaments_type_required_when_started
    check (status = 'BROUILLON' or type is not null)
);

create index on public.tournaments (game_id, status);
create index on public.tournaments (created_by);

create trigger tournaments_set_updated_at
  before update on public.tournaments
  for each row execute function public.set_updated_at();

-- =====================================================================
-- tournament_organizers : créateur + co-organisateurs, à égalité de droits
-- (un détenteur unique des droits = tournoi bloqué si son téléphone meurt)
-- =====================================================================
create table public.tournament_organizers (
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  profile_id    uuid not null references public.profiles (id) on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (tournament_id, profile_id)
);

create index on public.tournament_organizers (profile_id);

-- Le créateur devient organisateur automatiquement (évite le problème de
-- l'œuf et la poule côté RLS : la policy d'update exige une ligne organisateur).
create or replace function public.tournaments_add_creator_as_organizer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.tournament_organizers (tournament_id, profile_id)
  values (new.id, new.created_by)
  on conflict do nothing;
  return new;
end;
$$;

create trigger tournaments_creator_is_organizer
  after insert on public.tournaments
  for each row execute function public.tournaments_add_creator_as_organizer();

-- L'utilisateur courant est-il organisateur de ce tournoi (ou admin) ?
create or replace function public.is_tournament_organizer(p_tournament_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.is_admin() or exists (
    select 1 from public.tournament_organizers
     where tournament_id = p_tournament_id
       and profile_id = auth.uid()
  );
$$;

-- =====================================================================
-- tournament_entrants : les équipes inscrites
-- L'identité d'une équipe est STABLE (seed, place dans l'arbre, résultats)
-- même si sa composition change en cours de tournoi.
-- =====================================================================
create table public.tournament_entrants (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  seed          int,                              -- calculé au lancement
  label         text,                             -- nom d'équipe libre (optionnel)
  seed_rating   numeric(8,2),                     -- Elo global figé au lancement (départage)
  status        text not null default 'ACTIF' check (status in ('ACTIF', 'ABANDON')),
  abandoned_at  timestamptz,
  created_at    timestamptz not null default now(),

  constraint tournament_entrants_abandon_coherent
    check ((status = 'ABANDON') = (abandoned_at is not null)),
  -- Permet la FK composite depuis tournament_entrant_players.
  unique (id, tournament_id)
);

create index on public.tournament_entrants (tournament_id);
create unique index tournament_entrants_seed_uniq
  on public.tournament_entrants (tournament_id, seed)
  where seed is not null;

alter table public.tournaments
  add constraint tournaments_winner_entrant_fk
  foreign key (winner_entrant_id)
  references public.tournament_entrants (id) on delete set null;

-- =====================================================================
-- tournament_entrant_players : composition TEMPORELLE d'une équipe
-- left_at null = joueur actif. Les matchs déjà joués gardent leurs propres
-- match_participants : rien n'est à reconstruire rétroactivement.
-- =====================================================================
create table public.tournament_entrant_players (
  id            uuid primary key default gen_random_uuid(),
  entrant_id    uuid not null,
  tournament_id uuid not null,                    -- dénormalisé : rend l'anti-doublon déclaratif
  profile_id    uuid references public.profiles (id) on delete set null,
  guest_name    text,
  joined_at     timestamptz not null default now(),
  left_at       timestamptz,
  created_at    timestamptz not null default now(),

  constraint tournament_entrant_players_identity
    check (profile_id is not null or guest_name is not null),
  foreign key (entrant_id, tournament_id)
    references public.tournament_entrants (id, tournament_id) on delete cascade
);

create index on public.tournament_entrant_players (entrant_id);

-- Anti-doublon : un joueur tagué ne peut pas être actif dans deux équipes
-- du même tournoi (même règle que l'anti-doublon d'un match).
create unique index tournament_entrant_players_one_team
  on public.tournament_entrant_players (tournament_id, profile_id)
  where profile_id is not null and left_at is null;

-- =====================================================================
-- tournament_groups : les poules
-- =====================================================================
create table public.tournament_groups (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  name          text not null,                    -- « Poule A »
  position      int  not null,
  created_at    timestamptz not null default now(),
  unique (tournament_id, position)
);

-- =====================================================================
-- tournament_ties : les rencontres (cases du tournoi)
--
-- POULE : round = numéro de la rencontre entre les deux équipes (1..rencontres),
--         chaque rencontre compte séparément au classement, best_of toujours 1.
-- ARBRE : round = numéro de tour (1 = premier tour), propagation du vainqueur
--         via next_tie_id/next_slot et du perdant via loser_tie_id/loser_slot
--         (petite finale).
-- =====================================================================
create table public.tournament_ties (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  phase         text not null check (phase in ('POULE', 'ARBRE')),
  group_id      uuid references public.tournament_groups (id) on delete cascade,
  round         int  not null,
  position      int  not null,
  label         text,

  entrant_a     uuid references public.tournament_entrants (id) on delete set null,
  entrant_b     uuid references public.tournament_entrants (id) on delete set null,

  -- Vainqueur = première équipe à atteindre ceil(best_of / 2) manches gagnées,
  -- en ordre chronologique. Modifiable à tout moment (voir set_tie_best_of).
  best_of       int not null default 1 check (best_of in (1, 3, 5)),

  next_tie_id   uuid references public.tournament_ties (id) on delete set null,
  next_slot     text check (next_slot in ('A', 'B')),
  loser_tie_id  uuid references public.tournament_ties (id) on delete set null,
  loser_slot    text check (loser_slot in ('A', 'B')),

  status        text not null default 'EN_ATTENTE'
                  check (status in ('EN_ATTENTE', 'PRET', 'EN_COURS',
                                    'TERMINE', 'FORFAIT', 'A_REJOUER')),
  winner_entrant_id  uuid references public.tournament_entrants (id) on delete set null,
  forfeit_entrant_id uuid references public.tournament_entrants (id) on delete set null,
  forfeit_reason     text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),

  constraint tournament_ties_group_matches_phase
    check ((phase = 'POULE') = (group_id is not null)),
  constraint tournament_ties_bo_only_in_bracket
    check (phase = 'ARBRE' or best_of = 1),
  constraint tournament_ties_next_coherent
    check ((next_tie_id is null) = (next_slot is null)),
  constraint tournament_ties_loser_coherent
    check ((loser_tie_id is null) = (loser_slot is null)),
  constraint tournament_ties_distinct_entrants
    check (entrant_a is null or entrant_b is null or entrant_a <> entrant_b)
);

create index on public.tournament_ties (tournament_id, phase, round, position);
create index on public.tournament_ties (group_id);
create index on public.tournament_ties (next_tie_id);
create unique index tournament_ties_slot_uniq
  on public.tournament_ties (
    tournament_id, phase,
    coalesce(group_id, '00000000-0000-0000-0000-000000000000'::uuid),
    round, position
  );

create trigger tournament_ties_set_updated_at
  before update on public.tournament_ties
  for each row execute function public.set_updated_at();

-- =====================================================================
-- matches : rattachement à un tournoi
-- « on delete set null » : un match détaché (ou un tournoi supprimé) reste
-- dans l'historique et au classement Elo. On détache, on ne supprime pas.
-- =====================================================================
alter table public.matches
  add column tournament_id uuid references public.tournaments (id) on delete set null,
  add column tie_id        uuid references public.tournament_ties (id) on delete set null,
  add column leg           int;

create index on public.matches (tournament_id);
create unique index matches_tie_leg_uniq
  on public.matches (tie_id, leg)
  where tie_id is not null;

-- =====================================================================
-- tournament_events : journal d'audit
-- Indispensable : corrections rétroactives, abandons, remplacements et
-- best_of qui bougent. Il faut pouvoir répondre à « qui a changé quoi ».
-- =====================================================================
create table public.tournament_events (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  tie_id        uuid references public.tournament_ties (id) on delete set null,
  actor_id      uuid references public.profiles (id),
  type          text not null check (type in (
                  'LANCEMENT', 'RESULTAT', 'CORRECTION', 'DETACHEMENT',
                  'ABANDON_EQUIPE', 'ABANDON_JOUEUR', 'REMPLACEMENT',
                  'CHANGEMENT_BO', 'FORFAIT', 'CLOTURE')),
  payload       jsonb,
  created_at    timestamptz not null default now()
);

create index on public.tournament_events (tournament_id, created_at);

-- =====================================================================
-- Row-Level Security
-- Lecture publique partout. Les écritures « structurelles » (groupes,
-- rencontres, événements) ne passent que par les RPC security definer :
-- la permission de saisir dépend du mode de saisie et de l'état de l'arbre,
-- ce qu'une policy seule ne sait pas exprimer proprement.
-- =====================================================================
alter table public.tournaments                enable row level security;
alter table public.tournament_organizers      enable row level security;
alter table public.tournament_entrants        enable row level security;
alter table public.tournament_entrant_players enable row level security;
alter table public.tournament_groups          enable row level security;
alter table public.tournament_ties            enable row level security;
alter table public.tournament_events          enable row level security;

create policy "tournaments_select_all" on public.tournaments
  for select using (true);
create policy "tournaments_insert_own" on public.tournaments
  for insert with check (auth.uid() = created_by);
create policy "tournaments_update_organizer" on public.tournaments
  for update using (public.is_tournament_organizer(id))
  with check (public.is_tournament_organizer(id));
-- Suppression : organisateur tant que le tournoi n'est pas lancé, admin ensuite.
create policy "tournaments_delete_organizer_draft" on public.tournaments
  for delete using (
    public.is_admin()
    or (status = 'BROUILLON' and public.is_tournament_organizer(id))
  );

create policy "tournament_organizers_select_all" on public.tournament_organizers
  for select using (true);
create policy "tournament_organizers_write_organizer" on public.tournament_organizers
  for all using (public.is_tournament_organizer(tournament_id))
  with check (public.is_tournament_organizer(tournament_id));

create policy "tournament_entrants_select_all" on public.tournament_entrants
  for select using (true);
create policy "tournament_entrants_write_organizer" on public.tournament_entrants
  for all using (public.is_tournament_organizer(tournament_id))
  with check (public.is_tournament_organizer(tournament_id));

create policy "tournament_entrant_players_select_all" on public.tournament_entrant_players
  for select using (true);
create policy "tournament_entrant_players_write_organizer" on public.tournament_entrant_players
  for all using (public.is_tournament_organizer(tournament_id))
  with check (public.is_tournament_organizer(tournament_id));

create policy "tournament_groups_select_all" on public.tournament_groups
  for select using (true);
create policy "tournament_groups_admin_all" on public.tournament_groups
  for all using (public.is_admin()) with check (public.is_admin());

create policy "tournament_ties_select_all" on public.tournament_ties
  for select using (true);
create policy "tournament_ties_admin_all" on public.tournament_ties
  for all using (public.is_admin()) with check (public.is_admin());

create policy "tournament_events_select_all" on public.tournament_events
  for select using (true);
create policy "tournament_events_admin_all" on public.tournament_events
  for all using (public.is_admin()) with check (public.is_admin());

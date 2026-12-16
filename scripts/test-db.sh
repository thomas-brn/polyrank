#!/usr/bin/env bash
# Rejoue le schéma (bouchon auth + migrations) sur un Postgres jetable, puis
# lance les suites de tests SQL de supabase/tests. Utilisé tel quel par le CI.
#
# Connexion : variables standard de psql (PGHOST, PGPORT, PGUSER, PGPASSWORD).
# Exemple en local, sur le cluster décrit dans supabase/tests/README.md :
#   PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres scripts/test-db.sh
#
# Chaque suite a sa propre base, recréée à chaque lancement : les tests
# modifient les données et ne doivent pas se voir entre eux.
set -euo pipefail

cd "$(dirname "$0")/.."

MIGRATIONS=supabase/migrations
TESTS=supabase/tests
SEED_CHAMPISH=supabase/seed/champish

# -X : ignore ~/.psqlrc ; ON_ERROR_STOP : sortie non nulle à la première erreur.
psql_run() {
  psql -X -q -v ON_ERROR_STOP=1 "$@"
}

# Crée une base vide, puis y rejoue le bouchon auth et toutes les migrations.
fresh_db() {
  local db=$1
  echo "::group::Base $db : schéma"
  psql_run -d postgres -c "drop database if exists $db" -c "create database $db"
  psql_run -d "$db" -f "$TESTS/auth_stub.sql"
  for f in "$MIGRATIONS"/*.sql; do
    echo "  $f"
    psql_run -d "$db" -f "$f" > /dev/null
  done
  echo "::endgroup::"
}

# 1. Moteur de tournoi : migrations seules.
fresh_db polyrank_tournaments
echo "== Suite tournois"
psql_run -d polyrank_tournaments -f "$TESTS/tournaments.sql"

# 2. Droits d'accès (RLS, GRANT) : migrations seules, rejouées sous les rôles
#    de l'API (anon, authenticated).
fresh_db polyrank_rls
echo "== Suite RLS"
psql_run -d polyrank_rls -f "$TESTS/rls.sql"

# 3. Valeurs exactes de l'Elo, comparées à un calcul fait à la main d'après
#    docs/ELO.md : protège la formule elle-même.
fresh_db polyrank_elo_values
echo "== Suite Elo (valeurs exactes)"
psql_run -d polyrank_elo_values -f "$TESTS/elo_values.sql"

# 4. Recalcul Elo incrémental, sur le seed fictif versionné (partout, CI
#    compris), puis sur le seed champish s'il est présent : vrais matchs,
#    plus nombreux, mais vrais noms, donc hors de Git et seulement en local.
fresh_db polyrank_elo
echo "::group::Base polyrank_elo : seed fictif"
psql_run -d polyrank_elo -f "$TESTS/seed_elo.sql"
echo "::endgroup::"
echo "== Suite Elo incrémental (seed fictif)"
psql_run -d polyrank_elo -f "$TESTS/elo_incremental.sql"

if [ -d "$SEED_CHAMPISH" ]; then
  fresh_db polyrank_elo_champish
  echo "::group::Base polyrank_elo_champish : seed champish"
  for f in "$SEED_CHAMPISH"/*.sql; do
    psql_run -d polyrank_elo_champish -f "$f" > /dev/null
  done
  echo "::endgroup::"
  echo "== Suite Elo incrémental (seed champish)"
  psql_run -d polyrank_elo_champish -f "$TESTS/elo_incremental.sql"
else
  echo "== Suite Elo incrémental (seed champish) ignorée : $SEED_CHAMPISH absent"
fi

echo "Toutes les suites SQL passent."

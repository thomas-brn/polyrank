# Tests et jeux de données SQL

## 1. Suite automatique du moteur de tournoi

`tournaments.sql` couvre les migrations `0024` à `0032` (35 groupes) : les 3
formats, le croisement des qualifiés, les permissions de saisie, les
garde-fous sur les matchs de tournoi, le BO3, les forfaits, le départage d'une
poule, la purge des brouillons, l'attribution équitable des tables, la
correction en cascade (aperçu sans écriture, détachement ou annulation,
réouverture, requalification), la composition vivante (remplacement, 2v1),
l'abandon d'une équipe, l'unicité des noms, les poules de 5 et 6 avec jusqu'à
n - 1 qualifiés, l'absence de limite de durée, et le barrage des presque
qualifiés (un ou deux barrages, cas impossible, stabilité après correction,
4e contre 5e), le découpage en poules, l'égalité en cercle, et les matchs
d'appui (qualification, appui en cercle, titre, appui entre poules), et les
exemptés (donnés au meilleur bilan entre poules, choix respecté face au barrage).

Ces tests ont besoin d'un Postgres jetable, **pas** de Supabase : le schéma
`auth` est remplacé par un bouchon (`auth_stub.sql`) et `auth.uid()` lit le
réglage de session `polyrank.uid`.

```bash
# 1. Cluster jetable (une fois)
export LC_ALL=C PGDATA=/tmp/polyrank-pg
initdb -U postgres --encoding=UTF8 --locale=C
pg_ctl -D $PGDATA -o "-p 55432 -c listen_addresses=127.0.0.1" start

# 2. Rejouer le schéma puis les tests
export PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres
psql -d postgres -c "drop database if exists polyrank" -c "create database polyrank"
psql -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/auth_stub.sql
for f in supabase/migrations/*.sql; do psql -q -v ON_ERROR_STOP=1 -d polyrank -f "$f"; done
psql -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/tournaments.sql
```

Le script s'arrête à la première assertion fausse (`ASSERT: ...`) et affiche
`TOUS LES TESTS PASSENT` s'il va au bout.

## 1 bis. Recalcul Elo incrémental

`elo_incremental.sql` vérifie que `recompute_ratings()` (incrémental,
migration `0034`) donne exactement le même état que `recompute_ratings(true)`
(rejeu complet) après chaque type de changement : nouveau match, vainqueur
inversé, date déplacée, passage en amical, participant repointé, 2v2,
suppression, plusieurs changements avant un seul recalcul. Il vérifie aussi
qu'un changement de statut ou un match amical ne pose pas de point de reprise.

Il lui faut des matchs, chargés après les migrations dans une base neuve
(pas celle de la suite tournois, dont les matchs de tournoi la gêneraient) :

- `seed_elo.sql` : 32 joueurs et 800 matchs **fictifs** et déterministes
  (deux jeux, 1V1, 2V2 et formats déséquilibrés, nuls, amicaux, invités,
  dates partagées). Versionné, c'est celui du CI ;
- `supabase/seed/champish/*.sql` : les vrais matchs importés, plus nombreux,
  mais hors de Git (vrais noms) : seulement en local.

```bash
psql -q -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/auth_stub.sql
for f in supabase/migrations/*.sql; do psql -q -v ON_ERROR_STOP=1 -d polyrank -f "$f"; done
psql -q -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/seed_elo.sql
psql -q -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/elo_incremental.sql
```

Affiche `TOUS LES TESTS ELO PASSENT` s'il va au bout.

## 1 bis bis. Valeurs exactes de l'Elo

`elo_values.sql` rejoue un scénario de 9 matchs (1V1, 2V2, asymétrique,
amical, invité, nul, score sans effet) et compare chaque note à une valeur
calculée **à la main** d'après `docs/ELO.md` (départ 1000, K = 40). C'est un
oracle indépendant du moteur : `elo_incremental.sql` compare le moteur à
lui-même et ne verrait pas une erreur de formule.

Base neuve, migrations seules, puis :

```bash
psql -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/elo_values.sql
```

## 1 ter. Droits d'accès (RLS)

`rls.sql` rejoue des requêtes sous les rôles de l'API (`anon`,
`authenticated`), comme un client Supabase : lecture publique, email masqué,
profil modifiable seulement par son titulaire et sans `is_admin`, matchs
écrits seulement par leur créateur ou un admin, Elo et moteur de tournoi
inaccessibles en écriture, droits des organisateurs. Chaque interdiction a
son témoin autorisé sur la même table.

Le bouchon `auth_stub.sql` reproduit pour cela les droits par défaut d'un
projet Supabase (tout est accordé à `anon` et `authenticated` sur `public`) :
seules la RLS et les GRANT/REVOKE des migrations les restreignent.

Base neuve, migrations seules, puis :

```bash
psql -v ON_ERROR_STOP=1 -d polyrank -f supabase/tests/rls.sql
```

Affiche `TOUS LES TESTS RLS PASSENT` s'il va au bout.

## Tout lancer d'un coup

`scripts/test-db.sh` recrée une base par suite et lance tout (la suite Elo
sur le seed fictif, puis sur le seed champish s'il est présent). C'est ce
que fait le CI.

```bash
PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres scripts/test-db.sh
```

## 2. Faux joueurs pour tester un tournoi à la main

À jouer dans l'éditeur SQL Supabase, dans cet ordre.

| Script | Rôle |
|---|---|
| `seed_fake_players.sql` | Crée 24 profils « Test-… » sans compte auth, taguables avec @ |
| `seed_fake_elo.sql` | **Optionnel.** Crée des matchs entre eux pour étaler l'Elo et tester le tirage par tête de série |
| `cleanup_fake_players.sql` | Supprime les faux joueurs, leurs matchs et les tournois de test |

**24 joueurs**, parce que c'est ce qu'il faut pour balayer tous les formats :

| À tester | Équipes |
|---|---|
| Round robin, et son aller-retour | 3 à 5 |
| Élimination directe avec exemptés | 6 (2 exemptés), 12 (4 exemptés) |
| Poules + finales, poules de 3 puis de 4 | 12, puis 16 |
| Élimination seule recommandée | 17 et plus |
| Duos (2v2), jusqu'à 4 poules de 3 duos | 12 duos, soit 24 joueurs |

Deux des 24 sont des « Exté » (sans année), pour couvrir ce cas d'affichage.

### Bon à savoir

- Ces profils **n'ont pas de compte auth** : personne ne peut s'y connecter.
  Pour tester la saisie « par les joueurs » vue de l'autre côté, inscris-toi
  toi-même dans une équipe, ou utilise un second vrai compte.
- Ils sont visibles dans la recherche de joueurs de l'app pendant les tests.
- `is_legacy` reste `false` : ils n'apparaissent pas comme profils réclamables
  dans le flux d'inscription.
- Les invités (joueurs sans compte saisis au nom) n'ont besoin d'aucun seed :
  tape simplement un nom dans le champ.

### Effets de `seed_fake_elo.sql`

Il écrit de vrais matchs (48 pour 24 joueurs, 4 par joueur) :

- ils apparaissent dans l'historique public `/matchs` ;
- 4 matchs par joueur, soit **sous le seuil de 5** du classement joueurs : ils
  n'y apparaissent pas par défaut ;
- le classement **Villes** compte tout le monde dès 1 match : il est faussé
  jusqu'au nettoyage.

Sans ce script, tous les faux joueurs sont à 1000 d'Elo et le tirage par tête
de série retombe sur la date de création. Avec, la tête de série 1 doit être
`Test-Ana`.

### Ce que le nettoyage garantit

Un seul bloc, donc une seule transaction : en cas d'erreur, rien n'est
supprimé. Il efface les matchs (des tournois de test et de tous les faux
joueurs), les tournois de test, puis les profils, et recalcule l'Elo à partir
de ce qui reste.

Deux garde-fous : seuls les profils préfixés « Test- » **sans aucun compte
auth** sont touchés (un vrai compte ne peut pas être supprimé, même s'il
s'appelait « Test-quelquechose »), et le drapeau `polyrank.engine` est posé
pour que le trigger de la migration `0025` laisse supprimer les matchs de
tournoi (dans l'éditeur SQL, `auth.uid()` est nul, donc `is_admin()` est faux).

Un tournoi de test composé **uniquement de vrais comptes** n'est pas détecté :
supprime-le depuis l'app, ou ajoute son id à la main dans le script.

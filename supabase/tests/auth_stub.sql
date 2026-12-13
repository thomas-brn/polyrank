-- Bouchon du schéma `auth` de Supabase, pour rejouer les migrations sur un
-- Postgres nu. auth.uid() lit le réglage de session `polyrank.uid`.
create extension if not exists pgcrypto;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role; end if;
end $$;

create schema auth;

create table auth.users (
  id    uuid primary key default gen_random_uuid(),
  email text
);

create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('polyrank.uid', true), '')::uuid;
$$;

-- Droits par défaut d'un projet Supabase : les rôles de l'API (anon,
-- authenticated) reçoivent TOUS les droits sur ce que postgres crée dans
-- `public`. Seules la RLS et les GRANT/REVOKE des migrations les restreignent.
-- Sans ces lignes, les tests RLS passeraient pour de mauvaises raisons
-- (« permission denied » faute de GRANT, et non grâce aux policies).
grant usage on schema auth to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant all on sequences to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant all on functions to anon, authenticated, service_role;

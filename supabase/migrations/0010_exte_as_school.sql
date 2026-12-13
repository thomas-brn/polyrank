-- Exté devient une école comme les autres dans la table schools.
-- Avantage : plus de colonne is_external, school_id suffit pour tout le monde,
-- les Exté apparaissent naturellement dans les classements et filtres.

-- 1. Ajoute l'école Exté.
insert into public.schools (name, slug)
values ('Exté', 'exte');

-- 2. Migre les profils is_external=true vers school_id → Exté.
update public.profiles
set school_id = (select id from public.schools where slug = 'exte')
where is_external = true;

-- 3. Supprime la colonne is_external devenue inutile.
alter table public.profiles drop column is_external;

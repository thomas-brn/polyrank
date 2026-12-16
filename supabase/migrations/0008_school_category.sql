-- Supprime le préfixe "Polytech " des noms d'écoles en base.
UPDATE public.schools
SET name = regexp_replace(name, '^Polytech\s+', '')
WHERE name LIKE 'Polytech %';

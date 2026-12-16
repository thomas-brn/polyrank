-- Corrige le nom "Creuso" → "Le Creusot" (nom officiel de l'école).
UPDATE public.schools
SET name = 'Le Creusot', slug = 'le-creusot'
WHERE slug = 'creuso';

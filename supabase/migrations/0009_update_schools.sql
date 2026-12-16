-- Sépare Annecy-Chambéry en deux écoles distinctes.
UPDATE public.schools SET name = 'Annecy', slug = 'annecy'
  WHERE slug = 'annecy-chambery';

INSERT INTO public.schools (name, slug) VALUES
  ('Chambéry', 'chambery'),
  ('Gavy',     'gavy'),
  ('Creuso',   'creuso');

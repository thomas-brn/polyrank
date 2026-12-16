-- Ajoute la colonne color à la table schools et initialise les couleurs Pantone officielles.

ALTER TABLE public.schools ADD COLUMN color text;

UPDATE public.schools SET color = '#EC9384' WHERE slug = 'angers';
UPDATE public.schools SET color = '#E6007E' WHERE slug IN ('annecy', 'chambery');
UPDATE public.schools SET color = '#86A824' WHERE slug = 'clermont';
UPDATE public.schools SET color = '#B2A4D4' WHERE slug IN ('dijon', 'le-creusot');
UPDATE public.schools SET color = '#BF9C71' WHERE slug = 'grenoble';
UPDATE public.schools SET color = '#E4022E' WHERE slug = 'lille';
UPDATE public.schools SET color = '#781C00' WHERE slug = 'lyon';
UPDATE public.schools SET color = '#009CB4' WHERE slug = 'marseille';
UPDATE public.schools SET color = '#2581C4' WHERE slug = 'montpellier';
UPDATE public.schools SET color = '#E63023' WHERE slug = 'nancy';
UPDATE public.schools SET color = '#FFDD00' WHERE slug IN ('nantes', 'gavy');
UPDATE public.schools SET color = '#C7D301' WHERE slug = 'nice-sophia';
UPDATE public.schools SET color = '#F39200' WHERE slug = 'orleans';
UPDATE public.schools SET color = '#A4A2B4' WHERE slug = 'paris-saclay';
UPDATE public.schools SET color = '#CABEBA' WHERE slug = 'sorbonne';
UPDATE public.schools SET color = '#A84D98' WHERE slug = 'tours';
UPDATE public.schools SET color = '#000000' WHERE slug = 'exte';

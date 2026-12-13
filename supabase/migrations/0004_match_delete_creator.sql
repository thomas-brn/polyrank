-- Le créateur d'un match peut le supprimer (cascade supprime participants et événements).
create policy "matches_delete_creator" on public.matches
  for delete using (auth.uid() = created_by);

-- =====================================================================
-- PolyRank — hygiène des brouillons de tournoi
--
-- Un tournoi naît en BROUILLON : c'est ce qui permet à l'organisateur de
-- fermer son téléphone et de reprendre les inscriptions plus tard. Le revers,
-- c'est qu'une création abandonnée laisse une ligne inutile.
--
-- Cette RPC supprime les brouillons **de l'appelant** qui n'ont jamais reçu
-- une seule équipe et qui ont dépassé un certain âge. L'app l'appelle quand
-- un utilisateur crée un nouveau tournoi : pas besoin de pg_cron.
-- Un brouillon qui contient des équipes n'est jamais supprimé automatiquement,
-- c'est un travail en cours ; l'organisateur le supprime lui-même.
-- =====================================================================

create or replace function public.delete_stale_tournament_drafts(
  p_max_age interval default interval '24 hours'
)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_deleted int;
begin
  if auth.uid() is null then
    return 0;
  end if;

  with gone as (
    delete from public.tournaments t
     where t.status = 'BROUILLON'
       and t.created_by = auth.uid()
       and t.created_at < now() - p_max_age
       and not exists (
         select 1 from public.tournament_entrants e where e.tournament_id = t.id
       )
    returning 1
  )
  select count(*) into v_deleted from gone;

  return v_deleted;
end;
$$;

grant execute on function public.delete_stale_tournament_drafts(interval) to authenticated;

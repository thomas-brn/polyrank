import { invalidateLeaderboard } from "@/lib/cache-tags";

import type { createClient } from "./server";

type ServerClient = Awaited<ReturnType<typeof createClient>>;

/**
 * Rejoue tout l'Elo (`recompute_ratings()`). En cas d'échec (ex. timeout de
 * 8 s du rôle `authenticated`), la transaction est annulée : classements et
 * historique restent figés sur le dernier calcul réussi. On le journalise
 * pour que l'erreur remonte dans les logs Vercel au lieu de passer inaperçue.
 *
 * Invalide le cache des classements dans tous les cas : appelé uniquement
 * depuis des Server Actions qui viennent d'écrire un match.
 */
export async function recomputeRatings(supabase: ServerClient) {
  const { error } = await supabase.rpc("recompute_ratings");
  invalidateLeaderboard();
  if (error) {
    console.error("[recompute_ratings] échec du recalcul Elo", {
      code: error.code,
      message: error.message,
    });
  }
  return { error };
}

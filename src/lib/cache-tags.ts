import { updateTag } from "next/cache";

/**
 * Tag du cache inter-requêtes des classements (`/classement`). Les données
 * dépendent des ratings (recalculés à chaque match) et des profils (pseudo,
 * école, année) : toute écriture qui touche l'un ou l'autre doit appeler
 * `invalidateLeaderboard()`.
 */
export const LEADERBOARD_TAG = "leaderboard";

/**
 * Expire immédiatement le cache des classements : la requête suivante attend
 * des données fraîches (l'auteur voit tout de suite son match / son pseudo).
 * À appeler uniquement depuis une Server Action (contrainte d'`updateTag`).
 */
export function invalidateLeaderboard() {
  updateTag(LEADERBOARD_TAG);
}

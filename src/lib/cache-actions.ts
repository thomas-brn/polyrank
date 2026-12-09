"use server";

import { invalidateLeaderboard } from "./cache-tags";

/**
 * Pour les écritures faites depuis le navigateur (ex. finalisation de
 * l'inscription, réclamation d'un profil historique) : invalide le cache des
 * classements, qui ne peut l'être que depuis le serveur.
 */
export async function refreshLeaderboard() {
  invalidateLeaderboard();
}

/**
 * Lien "Retour" de la page d'un match : la page d'origine (liste des matchs,
 * profil, page d'un autre joueur, comparaison...) est transmise dans le
 * paramètre `from` de l'URL, avec ses propres filtres.
 */

const DEFAULT_BACK_HREF = "/matchs";

/** Valeurs historiques de `from`, encore présentes dans d'anciens liens. */
const LEGACY_FROM: Record<string, string> = {
  profil: "/profil",
  matchs: "/matchs",
};

/** Ne garde qu'un chemin interne (pas de `//host` ni d'URL absolue). */
export function safeBackHref(from: string | undefined): string {
  if (!from) return DEFAULT_BACK_HREF;
  if (LEGACY_FROM[from]) return LEGACY_FROM[from];
  if (!from.startsWith("/") || from.startsWith("//") || from.startsWith("/\\")) {
    return DEFAULT_BACK_HREF;
  }
  return from;
}

/** Ajoute `?from=<chemin>` à un lien, si un chemin d'origine est connu. */
export function withFrom(href: string, from: string | undefined): string {
  return from ? `${href}?from=${encodeURIComponent(from)}` : href;
}

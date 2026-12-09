/**
 * Copie, dans le sessionStorage de l'onglet, de la pile des pages de l'app
 * visitées. Elle permet aux boutons "Retour" de savoir si la page précédente
 * de l'historique du navigateur est une page de l'app (et laquelle) : dans ce
 * cas ils reviennent en arrière au lieu d'ouvrir une nouvelle page, ce qui
 * évite les allers-retours en boucle entre deux pages.
 */

const STORAGE_KEY = "polyrank:nav-stack";
const MAX_ENTRIES = 50;

/** Forme canonique d'une URL interne, pour comparer deux adresses. */
export function normalizeUrl(url: string): string {
  const parsed = new URL(url, "http://polyrank.local");
  const search = new URLSearchParams(parsed.search).toString();
  return search ? `${parsed.pathname}?${search}` : parsed.pathname;
}

function readStack(): string[] {
  try {
    const raw = sessionStorage.getItem(STORAGE_KEY);
    const parsed: unknown = raw ? JSON.parse(raw) : [];
    return Array.isArray(parsed) ? parsed.filter((x) => typeof x === "string") : [];
  } catch {
    return [];
  }
}

function writeStack(stack: string[]) {
  try {
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify(stack.slice(-MAX_ENTRIES)));
  } catch {
    // sessionStorage indisponible (navigation privée stricte) : on s'en passe.
  }
}

function pathOf(url: string | undefined): string | undefined {
  return url?.split("?")[0];
}

/**
 * Enregistre l'arrivée sur `url`. `traversal` = arrivée par les boutons
 * précédent/suivant du navigateur (ou un router.back()).
 *
 * La pile ne doit jamais compter plus de pages que l'historique réel, sinon un
 * "Retour" reviendrait en arrière vers une mauvaise page (ou hors du site).
 * D'où deux règles prudentes :
 * - un changement des seuls paramètres d'une page (onglets 1v1/2v2, période,
 *   partenaire duo...) remplace l'entrée courante : ces filtres utilisent le
 *   plus souvent `replace` et n'ajoutent rien à l'historique ;
 * - une arrivée par précédent/suivant vers une page inattendue repart d'une
 *   pile vide : on ne sait plus ce qu'il y a derrière.
 */
export function recordNavigation(url: string, traversal: boolean) {
  const current = normalizeUrl(url);
  const stack = readStack();

  // Arrivée par un bouton "Retour" de l'app : on remonte la pile jusqu'à la
  // page visée (ou on repart d'elle si elle n'y est pas). Le bouton ne fait
  // jamais grandir la pile : deux "Retour" ne peuvent pas boucler.
  const pending = takePendingBack();
  if (pending === current) {
    const index = stack.lastIndexOf(current, stack.length - 2);
    writeStack(index >= 0 ? stack.slice(0, index + 1) : [current]);
    return;
  }

  const top = stack[stack.length - 1];
  if (top === current) return; // rechargement

  if (traversal) {
    if (stack[stack.length - 2] === current) {
      stack.pop(); // retour en arrière sur la page attendue
    } else if (pathOf(top) === pathOf(current)) {
      stack[stack.length - 1] = current;
    } else {
      stack.splice(0, stack.length, current);
    }
  } else if (pathOf(top) === pathOf(current)) {
    stack[stack.length - 1] = current;
  } else {
    stack.push(current);
  }
  writeStack(stack);
}

const PENDING_KEY = "polyrank:nav-pending-back";

/** À appeler juste avant la navigation d'un bouton "Retour" vers `url`. */
export function markPendingBack(url: string) {
  try {
    sessionStorage.setItem(PENDING_KEY, normalizeUrl(url));
  } catch {
    // sessionStorage indisponible : la navigation sera vue comme une avancée.
  }
}

function takePendingBack(): string | undefined {
  try {
    const pending = sessionStorage.getItem(PENDING_KEY) ?? undefined;
    sessionStorage.removeItem(PENDING_KEY);
    return pending;
  } catch {
    return undefined;
  }
}

/** Page de l'app juste avant la page courante dans l'historique, si connue. */
export function previousUrl(): string | undefined {
  const stack = readStack();
  return stack.length >= 2 ? stack[stack.length - 2] : undefined;
}

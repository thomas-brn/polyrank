import { unstable_cache } from "next/cache";
import { createClient as createPublicClient } from "@supabase/supabase-js";

import { LEADERBOARD_TAG } from "@/lib/cache-tags";
import type { Mode } from "@/lib/mode";
import { SUPABASE_ANON_KEY, SUPABASE_URL } from "@/lib/supabase/config";

export type Scope = "GLOBAL" | "1V1" | "2V2" | "VILLES";

// Poids pour le classement des villes (identique à CFG.WEIGHTS du Google Sheet)
const WEIGHTS = { global: 1, v1: 1, v2: 1 };

export type Row = {
  key: string;
  rank: number;
  rating: number;
  played: number;
  won: number;
  lost: number;
  players: { id: string | null; name: string; color: string | null }[];
  school: string | null;
};

export type VilleRow = {
  ville: string;
  color: string | null;
  eloGlobal: number;
  elo1v1: number;
  elo2v2: number;
  eloPondere: number;
};

export type Leaderboard = { rows: Row[]; villeRows: VilleRow[] };

type ProfileLite = {
  id: string;
  pseudo: string | null;
  annee: string | null;
  school_slug: string | null;
  school_name: string | null;
  school_color: string | null;
};

/** Client anonyme, sans cookies ni session (lecture publique). */
function publicClient() {
  return createPublicClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

type PublicClient = ReturnType<typeof publicClient>;

function sumTop5(arr: number[]): number {
  return arr
    .slice()
    .sort((a, b) => b - a)
    .slice(0, 5)
    .reduce((s, x) => s + x, 0);
}

/**
 * Classement d'un jeu pour un périmètre et des filtres donnés.
 *
 * Mis en cache entre requêtes (tag `LEADERBOARD_TAG`) : le classement ne
 * change que lorsqu'un match ou un profil est modifié, et ces écritures
 * invalident le tag. Le `revalidate` sert de filet de sécurité pour les
 * modifications faites hors de l'app (dashboard Supabase, SQL).
 *
 * Toutes ces tables sont en lecture publique : le client est construit sans
 * cookies, ce qu'impose `unstable_cache` (pas de source dynamique dedans).
 */
export const getLeaderboard = unstable_cache(
  async (
    mode: Mode,
    scope: Scope,
    showAll: boolean,
    schoolSlug: string | null,
    annee: string | null,
  ): Promise<Leaderboard> => {
    const supabase = publicClient();
    const min = showAll ? 1 : 5;

    const [{ data: game }, { data: schoolsData }] = await Promise.all([
      supabase.from("games").select("id").eq("slug", mode).single<{ id: string }>(),
      supabase
        .from("schools")
        .select("id, slug, name, color")
        .returns<{ id: string; slug: string; name: string; color: string | null }[]>(),
    ]);
    const gameId = game?.id ?? null;
    const schools = schoolsData ?? [];
    const schoolColorByName = new Map(schools.map((s) => [s.name, s.color]));

    // Résout le school_id à partir du slug si filtrage actif
    let filterSchoolId: string | null = null;
    if (schoolSlug) {
      filterSchoolId = schools.find((s) => s.slug === schoolSlug)?.id ?? null;
    }

    if (!gameId) return { rows: [], villeRows: [] };

    if (scope === "VILLES") {
      return { rows: [], villeRows: await villesLeaderboard(supabase, gameId, schoolColorByName) };
    }

    if (scope === "2V2") {
      const { data: duos } = await supabase
        .from("duo_ratings")
        .select("profile_lo, profile_hi, rating, played, won, lost")
        .eq("game_id", gameId)
        .gte("played", min)
        .order("rating", { ascending: false })
        .limit(100)
        .returns<
          {
            profile_lo: string;
            profile_hi: string;
            rating: number;
            played: number;
            won: number;
            lost: number;
          }[]
        >();

      const ids = [...new Set((duos ?? []).flatMap((d) => [d.profile_lo, d.profile_hi]))];
      const profMap = await fetchProfiles(supabase, ids);

      // Filtre school/annee : au moins un des deux joueurs doit correspondre
      const filtered =
        filterSchoolId || annee
          ? (duos ?? []).filter((d) => {
              const lo = profMap.get(d.profile_lo);
              const hi = profMap.get(d.profile_hi);
              const loMatch =
                (!filterSchoolId || lo?.school_slug === schoolSlug) &&
                (!annee || lo?.annee === annee);
              const hiMatch =
                (!filterSchoolId || hi?.school_slug === schoolSlug) &&
                (!annee || hi?.annee === annee);
              return loMatch || hiMatch;
            })
          : (duos ?? []);

      const rows = filtered.map((d, i) => {
        const lo = profMap.get(d.profile_lo);
        const hi = profMap.get(d.profile_hi);
        return {
          key: `${d.profile_lo}-${d.profile_hi}`,
          rank: i + 1,
          rating: d.rating,
          played: d.played,
          won: d.won,
          lost: d.lost,
          players: [
            { id: d.profile_lo, name: lo?.pseudo ?? "?", color: lo?.school_color ?? null },
            { id: d.profile_hi, name: hi?.pseudo ?? "?", color: hi?.school_color ?? null },
          ],
          school: null,
        };
      });
      return { rows, villeRows: [] };
    }

    // GLOBAL or 1V1 — profil (+ école) embarqué via jointure interne : une
    // seule requête au lieu de profils-préfiltre + ratings + fetchProfiles.
    let rq = supabase
      .from("player_ratings")
      .select(
        "profile_id, rating, played, won, lost, profiles!inner(pseudo, annee, school_id, schools(name, slug, color))",
      )
      .eq("game_id", gameId)
      .eq("scope", scope)
      .gte("played", min);

    if (filterSchoolId || annee) {
      rq = rq.not("profiles.pseudo", "is", null);
      if (filterSchoolId) rq = rq.eq("profiles.school_id", filterSchoolId);
      if (annee) rq = rq.eq("profiles.annee", annee);
    }

    const { data: ratings } = await rq
      .order("rating", { ascending: false })
      .limit(100)
      .returns<
        {
          profile_id: string;
          rating: number;
          played: number;
          won: number;
          lost: number;
          profiles: {
            pseudo: string | null;
            annee: string | null;
            school_id: string | null;
            schools: { name: string; slug: string; color: string | null } | null;
          } | null;
        }[]
      >();

    const rows = (ratings ?? []).map((r, i) => {
      const p = r.profiles;
      return {
        key: r.profile_id,
        rank: i + 1,
        rating: r.rating,
        played: r.played,
        won: r.won,
        lost: r.lost,
        players: [{ id: r.profile_id, name: p?.pseudo ?? "?", color: p?.schools?.color ?? null }],
        school: p?.schools?.name ?? null,
      };
    });
    return { rows, villeRows: [] };
  },
  ["classement-leaderboard"],
  { tags: [LEADERBOARD_TAG], revalidate: 300 },
);

// ─── Classement par ville (école) ──────────────────────────────────────────────

async function villesLeaderboard(
  supabase: PublicClient,
  gameId: string,
  schoolColorByName: Map<string, string | null>,
): Promise<VilleRow[]> {
  // 1. Fetch all player ratings (GLOBAL + 1V1)
  const [{ data: allRatings }, { data: allDuoRatings }] = await Promise.all([
    supabase
      .from("player_ratings")
      .select("profile_id, scope, rating")
      .eq("game_id", gameId)
      .in("scope", ["GLOBAL", "1V1"])
      .gte("played", 1)
      .returns<{ profile_id: string; scope: string; rating: number }[]>(),
    supabase
      .from("duo_ratings")
      .select("profile_lo, profile_hi, rating")
      .eq("game_id", gameId)
      .gte("played", 1)
      .returns<{ profile_lo: string; profile_hi: string; rating: number }[]>(),
  ]);

  // 2. Fetch all involved profiles with their school
  const ratingIds = [...new Set((allRatings ?? []).map((r) => r.profile_id))];
  const duoIds = [
    ...new Set((allDuoRatings ?? []).flatMap((d) => [d.profile_lo, d.profile_hi])),
  ];
  const allIds = [...new Set([...ratingIds, ...duoIds])];

  const { data: profilesData } = await supabase
    .from("profiles")
    .select("id, schools(name, slug)")
    .in("id", allIds)
    .returns<{ id: string; schools: { name: string; slug: string } | null }[]>();

  const profileSchool = new Map(
    (profilesData ?? []).map((p) => [p.id, p.schools?.name ?? null]),
  );

  // 3. Aggregate by ville
  const agg = new Map<string, { g: number[]; v1: number[]; v2: number[] }>();
  function ensureVille(ville: string) {
    if (!agg.has(ville)) agg.set(ville, { g: [], v1: [], v2: [] });
    return agg.get(ville)!;
  }

  for (const r of allRatings ?? []) {
    const ville = profileSchool.get(r.profile_id);
    if (!ville) continue;
    const bucket = ensureVille(ville);
    if (r.scope === "GLOBAL") bucket.g.push(r.rating);
    else if (r.scope === "1V1") bucket.v1.push(r.rating);
  }

  for (const d of allDuoRatings ?? []) {
    const c1 = profileSchool.get(d.profile_lo);
    const c2 = profileSchool.get(d.profile_hi);
    if (!c1 || !c2 || c1 !== c2) continue;
    ensureVille(c1).v2.push(d.rating);
  }

  return [...agg.entries()]
    .map(([ville, { g, v1, v2 }]) => {
      const eloGlobal = sumTop5(g);
      const elo1v1 = sumTop5(v1);
      const elo2v2 = sumTop5(v2);
      const eloPondere =
        WEIGHTS.global * eloGlobal + WEIGHTS.v1 * elo1v1 + WEIGHTS.v2 * elo2v2;
      return {
        ville,
        color: schoolColorByName.get(ville) ?? null,
        eloGlobal,
        elo1v1,
        elo2v2,
        eloPondere,
      };
    })
    .sort((a, b) => b.eloPondere - a.eloPondere || a.ville.localeCompare(b.ville));
}

async function fetchProfiles(
  supabase: PublicClient,
  ids: string[],
): Promise<Map<string, ProfileLite>> {
  if (ids.length === 0) return new Map();
  const { data } = await supabase
    .from("profiles")
    .select("id, pseudo, annee, schools(name, slug, color)")
    .in("id", ids)
    .returns<
      { id: string; pseudo: string | null; annee: string | null; schools: { name: string; slug: string; color: string | null } | null }[]
    >();
  return new Map(
    (data ?? []).map((p) => [
      p.id,
      {
        id: p.id,
        pseudo: p.pseudo,
        annee: p.annee,
        school_slug: p.schools?.slug ?? null,
        school_name: p.schools?.name ?? null,
        school_color: p.schools?.color ?? null,
      },
    ]),
  );
}

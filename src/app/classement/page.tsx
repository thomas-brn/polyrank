import { Suspense } from "react";
import Link from "next/link";

import { ComingSoon } from "@/components/page-header";
import { EloOverlay } from "@/components/elo-overlay";
import { PageHero } from "@/components/page-hero";
import { SchoolPromoFilters } from "@/components/school-promo-filters";
import { RevealList } from "@/components/reveal-list";
import { getMode, MODES, type Mode } from "@/lib/mode";
import { isSupabaseConfigured } from "@/lib/supabase/config";
import { getSchools } from "@/lib/supabase/queries";

import { getLeaderboard, type Scope } from "./query";

const SCOPES_BY_MODE: Record<Mode, { scope: Scope; label: string }[]> = {
  fifachamp: [
    { scope: "GLOBAL", label: "Global" },
    { scope: "1V1", label: "1v1" },
    { scope: "2V2", label: "2v2" },
    { scope: "VILLES", label: "Villes" },
  ],
  coincoin: [
    { scope: "GLOBAL", label: "Global" },
    { scope: "1V1", label: "1v1" },
    { scope: "2V2", label: "2v2" },
    { scope: "VILLES", label: "Villes" },
  ],
};

function rankBadge(rank: number): string {
  return rank === 1 ? "🥇" : rank === 2 ? "🥈" : rank === 3 ? "🥉" : `${rank}`;
}

export default async function ClassementPage({
  searchParams,
}: {
  searchParams: Promise<{ scope?: string; all?: string; school?: string; annee?: string }>;
}) {
  const mode = await getMode();
  const sport = MODES[mode].sport;
  const tabs = SCOPES_BY_MODE[mode];
  const { scope: scopeParam, all, school: schoolSlug, annee } = await searchParams;

  const scope: Scope =
    tabs.find((t) => t.scope === scopeParam?.toUpperCase())?.scope ?? tabs[0].scope;
  const showAll = all === "1";

  if (!isSupabaseConfigured) {
    return (
      <div className="flex flex-col gap-6">
        <PageHero title={`Classement ${sport}`} description="Différents classements, différents modes de jeu." />
        <ComingSoon>Authentification non configurée (voir le README).</ComingSoon>
      </div>
    );
  }

  const tabHref = (s: Scope) => {
    const params = new URLSearchParams();
    if (s !== tabs[0].scope) params.set("scope", s.toLowerCase());
    if (showAll) params.set("all", "1");
    if (schoolSlug && s !== "VILLES") params.set("school", schoolSlug);
    if (annee && schoolSlug && s !== "VILLES") params.set("annee", annee);
    const qs = params.toString();
    return qs ? `/classement?${qs}` : "/classement";
  };

  // Clé de suspense : re-suspend (affiche le squelette) à chaque changement de
  // périmètre ou de filtre, sans bloquer l'affichage de l'en-tête / des onglets.
  const bodyKey = `${scope}-${schoolSlug ?? ""}-${annee ?? ""}-${showAll ? 1 : 0}`;

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-col gap-1">
        <PageHero
          title={`Classement ${sport}`}
          description="Différents classements, différents modes de jeu."
          topRightAction={<EloOverlay variant="bubble" />}
        >
          <div className="mt-3 hidden md:block">
            <EloOverlay />
          </div>
        </PageHero>

        {/* Onglets de périmètre — style identique au profil */}
        <div className="flex border-b border-slate-200">
          {tabs.map((t) => {
            const active = t.scope === scope;
            return (
              <Link
                key={t.scope}
                href={tabHref(t.scope)}
                className={`relative flex flex-1 items-center justify-center py-2.5 text-sm font-semibold transition-colors ${
                  active ? "text-brand-600" : "text-slate-400 hover:text-slate-600"
                }`}
              >
                {t.label}
                {active && (
                  <span className="absolute bottom-0 left-0 right-0 h-0.5 rounded-full bg-brand-600" />
                )}
              </Link>
            );
          })}
        </div>
      </div>

      {/* Filtres école / promo (masqués sur l'onglet Villes) */}
      {scope !== "VILLES" && (
        <Suspense fallback={<FiltersSkeleton />}>
          <FiltersBar />
        </Suspense>
      )}

      <Suspense key={bodyKey} fallback={<RankingSkeleton />}>
        <RankingBody
          mode={mode}
          scope={scope}
          showAll={showAll}
          schoolSlug={schoolSlug}
          annee={annee}
        />
      </Suspense>
    </div>
  );
}

// ─── Barre de filtres (streamée) ───────────────────────────────────────────────

async function FiltersBar() {
  const schools = await getSchools();
  return <SchoolPromoFilters schools={schools} basePath="/classement" />;
}

// ─── Corps du classement (streamé) ─────────────────────────────────────────────

async function RankingBody({
  mode,
  scope,
  showAll,
  schoolSlug,
  annee,
}: {
  mode: Mode;
  scope: Scope;
  showAll: boolean;
  schoolSlug?: string;
  annee?: string;
}) {
  const { rows, villeRows } = await getLeaderboard(
    mode,
    scope,
    showAll,
    schoolSlug ?? null,
    annee ?? null,
  );

  if (scope === "VILLES") {
    return villeRows.length === 0 ? (
      <ComingSoon>Aucune ville classée pour l&apos;instant.</ComingSoon>
    ) : (
      <RevealList step={50}>
        {villeRows.map((v, i) => (
          <li key={v.ville}>
            <div className="flex items-center gap-3 rounded-xl border border-slate-200 bg-white px-3 py-2.5">
              <span
                className={`w-7 shrink-0 text-center text-sm ${
                  i < 3 ? "text-base" : "font-bold text-slate-400"
                }`}
              >
                {rankBadge(i + 1)}
              </span>
              <div className="min-w-0 flex-1">
                <div className="flex flex-col gap-0 sm:flex-row sm:items-baseline sm:gap-2">
                  <p
                    className="text-sm font-semibold"
                    style={{ color: v.color ?? "#1e293b" }}
                  >
                    {v.ville}
                  </p>
                  <p className="text-[11px] text-slate-400">
                    Global ({Math.round(v.eloGlobal)})
                    {v.elo1v1 > 0 ? ` • 1v1 (${Math.round(v.elo1v1)})` : ""}
                    {v.elo2v2 > 0 ? ` • 2v2 (${Math.round(v.elo2v2)})` : ""}
                  </p>
                </div>
              </div>
              <span className="shrink-0 pr-1.5 text-right text-base font-bold tabular-nums text-brand-700">
                {Math.round(v.eloPondere)}
              </span>
            </div>
          </li>
        ))}
      </RevealList>
    );
  }

  return (
    <>
      {rows.length === 0 ? (
        <ComingSoon>
          Aucun joueur classé pour l&apos;instant
          {!showAll ? " (au moins 5 matchs requis)" : ""}.
        </ComingSoon>
      ) : (
        <RevealList step={50}>
          {rows.map((row) => (
            <li key={row.key}>
              <div className="flex items-center gap-3 rounded-xl border border-slate-200 bg-white px-3 py-2.5">
                <span
                  className={`w-7 shrink-0 text-center text-sm ${
                    row.rank <= 3 ? "text-base" : "font-bold text-slate-400"
                  }`}
                >
                  {rankBadge(row.rank)}
                </span>

                <div className="min-w-0 flex-1">
                  <div className="flex flex-col gap-0 sm:flex-row sm:items-baseline sm:gap-2">
                    <div className="flex flex-wrap items-center gap-x-1.5 gap-y-0.5">
                      {row.players.map((p, idx) => (
                        <span key={p.id ?? idx} className="flex items-center gap-1.5">
                          {idx > 0 && <span className="text-slate-300">&</span>}
                          {p.id ? (
                            <Link
                              href={`/joueurs/${p.id}`}
                              className="text-sm font-semibold hover:underline"
                              style={{ color: p.color ?? "#1e293b" }}
                            >
                              {p.name}
                            </Link>
                          ) : (
                            <span
                              className="text-sm font-semibold"
                              style={{ color: p.color ?? "#1e293b" }}
                            >
                              {p.name}
                            </span>
                          )}
                        </span>
                      ))}
                    </div>
                    <p className="text-[11px] text-slate-400">
                      {row.school ? `${row.school} • ` : ""}
                      {row.won}/{row.played}
                      {row.played > 0
                        ? ` • ${Math.round((row.won / row.played) * 100)}%`
                        : ""}
                    </p>
                  </div>
                </div>

                <span className="shrink-0 pr-1.5 text-right text-base font-bold tabular-nums text-brand-700">
                  {Math.round(row.rating)}
                </span>
              </div>
            </li>
          ))}
        </RevealList>
      )}

      <div className="text-center">
        <Link
          href={`/classement?scope=${scope.toLowerCase()}${showAll ? "" : "&all=1"}${schoolSlug ? `&school=${schoolSlug}` : ""}${annee ? `&annee=${annee}` : ""}`}
          className="text-xs text-slate-400 underline hover:text-slate-600"
        >
          {showAll
            ? "Masquer les joueurs avec moins de 5 matchs"
            : "Afficher tout le monde (même < 5 matchs)"}
        </Link>
      </div>
    </>
  );
}

// ─── Squelettes de chargement ──────────────────────────────────────────────────

function FiltersSkeleton() {
  return (
    <div className="flex flex-wrap gap-2">
      <div className="h-7 w-32 animate-pulse rounded-md bg-slate-100" />
      <div className="h-7 w-28 animate-pulse rounded-md bg-slate-100" />
    </div>
  );
}

function RankingSkeleton() {
  return (
    <ol className="flex flex-col gap-2">
      {Array.from({ length: 8 }).map((_, i) => (
        <li key={i}>
          <div className="flex items-center gap-3 rounded-xl border border-slate-200 bg-white px-3 py-2.5">
            <div className="h-5 w-7 shrink-0 animate-pulse rounded bg-slate-100" />
            <div className="min-w-0 flex-1">
              <div className="h-3.5 w-28 animate-pulse rounded bg-slate-100" />
              <div className="mt-1.5 h-2.5 w-20 animate-pulse rounded bg-slate-100" />
            </div>
            <div className="h-5 w-10 shrink-0 animate-pulse rounded bg-slate-100" />
          </div>
        </li>
      ))}
    </ol>
  );
}

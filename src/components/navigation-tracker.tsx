"use client";

import { useEffect, useRef } from "react";
import { usePathname, useSearchParams } from "next/navigation";

import { recordNavigation } from "@/lib/nav-history";

/** Tient à jour la pile des pages visitées (voir `@/lib/nav-history`). */
export function NavigationTracker() {
  const pathname = usePathname();
  const search = useSearchParams().toString();
  const url = search ? `${pathname}?${search}` : pathname;
  const popped = useRef(false);
  const firstRun = useRef(true);

  useEffect(() => {
    const onPopState = () => {
      popped.current = true;
    };
    // Page restaurée depuis le cache du navigateur (bouton précédent) :
    // aucun rendu ne se refait, on enregistre le retour ici.
    const onPageShow = (event: PageTransitionEvent) => {
      if (event.persisted) {
        recordNavigation(window.location.pathname + window.location.search, true);
      }
    };
    window.addEventListener("popstate", onPopState);
    window.addEventListener("pageshow", onPageShow);
    return () => {
      window.removeEventListener("popstate", onPopState);
      window.removeEventListener("pageshow", onPageShow);
    };
  }, []);

  useEffect(() => {
    let traversal = popped.current;
    popped.current = false;
    if (firstRun.current) {
      firstRun.current = false;
      // Chargement complet de la page : retour arrière si le navigateur le dit.
      const entry = performance.getEntriesByType("navigation")[0] as
        | PerformanceNavigationTiming
        | undefined;
      traversal = entry?.type === "back_forward";
    }
    recordNavigation(url, traversal);
  }, [url]);

  return null;
}

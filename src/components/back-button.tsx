"use client";

import { useRouter } from "next/navigation";
import { ArrowLeft } from "lucide-react";

import { markPendingBack, previousUrl } from "@/lib/nav-history";

/**
 * Lien "Retour" de l'app. Ouvre `href`, ou, avec `preferPrevious`, la page de
 * l'app visitée juste avant (si connue). La pile des pages visitées est
 * remontée jusqu'à cette page (voir `@/lib/nav-history`), si bien que
 * plusieurs "Retour" de suite repassent par les pages précédentes sans
 * jamais boucler.
 */
export function BackButton({
  href,
  preferPrevious = false,
  label = "Retour",
}: {
  href: string;
  preferPrevious?: boolean;
  label?: string;
}) {
  const router = useRouter();

  function handleClick() {
    const target = (preferPrevious ? previousUrl() : undefined) ?? href;
    markPendingBack(target);
    router.push(target);
  }

  return (
    <button
      type="button"
      onClick={handleClick}
      className="inline-flex cursor-pointer items-center gap-1 text-sm text-slate-500 hover:text-slate-700"
    >
      <ArrowLeft className="size-4" /> {label}
    </button>
  );
}

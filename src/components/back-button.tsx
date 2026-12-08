"use client";

import { useRouter } from "next/navigation";
import { ArrowLeft } from "lucide-react";

/**
 * Lien "Retour" vers la page précédente de l'historique. Si la page a été
 * ouverte directement (lien partagé, nouvel onglet), renvoie vers `fallbackHref`.
 */
export function BackButton({ fallbackHref }: { fallbackHref: string }) {
  const router = useRouter();

  function handleClick() {
    if (window.history.length > 1) {
      router.back();
    } else {
      router.push(fallbackHref);
    }
  }

  return (
    <button
      type="button"
      onClick={handleClick}
      className="inline-flex cursor-pointer items-center gap-1 text-sm text-slate-500 hover:text-slate-700"
    >
      <ArrowLeft className="size-4" /> Retour
    </button>
  );
}

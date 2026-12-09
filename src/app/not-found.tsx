import Link from "next/link";
import { ArrowLeft } from "lucide-react";

export default function NotFound() {
  return (
    <div className="flex min-h-[70vh] flex-col items-center justify-center text-center">
      <p className="bg-gradient-to-br from-brand-500 to-brand-accent bg-clip-text text-8xl font-black tracking-tighter text-transparent tabular-nums md:text-9xl">
        404
      </p>
      <h1 className="mt-4 text-lg font-semibold">Page introuvable</h1>
      <p className="mt-1 max-w-xs text-sm text-slate-500">
        Cette page n&apos;existe pas ou a été déplacée.
      </p>
      <Link
        href="/"
        className="mt-8 inline-flex items-center gap-2 rounded-xl bg-brand-600 px-5 py-2.5 text-sm font-semibold text-white transition hover:bg-brand-700"
      >
        <ArrowLeft className="h-4 w-4" />
        Retour à l&apos;accueil
      </Link>
    </div>
  );
}

import type { MetadataRoute } from "next";

/**
 * Chaque page est rendue côté serveur : un crawl coûte du CPU Vercel.
 * Les moteurs de recherche gardent l'accès aux pages principales (accueil,
 * classement, matchs) mais pas aux pages par joueur / par match ni aux pages
 * privées, qui se comptent par milliers. Les robots d'IA sont bloqués.
 */
export default function robots(): MetadataRoute.Robots {
  return {
    rules: [
      {
        userAgent: [
          "GPTBot",
          "ChatGPT-User",
          "OAI-SearchBot",
          "CCBot",
          "ClaudeBot",
          "anthropic-ai",
          "Google-Extended",
          "PerplexityBot",
          "Bytespider",
          "Amazonbot",
          "meta-externalagent",
        ],
        disallow: "/",
      },
      {
        userAgent: "*",
        allow: "/",
        disallow: [
          "/*?",
          "/joueurs/",
          "/matchs/",
          "/comparaison",
          "/profil",
          "/admin",
          "/inscription",
          "/auth/",
          "/tournois/",
        ],
      },
    ],
  };
}

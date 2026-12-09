import type { Metadata, Viewport } from "next";
import { Suspense } from "react";
import { Geist, Geist_Mono } from "next/font/google";

import { BottomNav, SideNav } from "@/components/site-nav";
import { InAppBrowserBanner } from "@/components/in-app-browser-banner";
import { NavigationTracker } from "@/components/navigation-tracker";
import { getMode } from "@/lib/mode";
import "./globals.css";
import "katex/dist/katex.min.css";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export const metadata: Metadata = {
  title: "PolyRank",
  description:
    "Saisis tes résultats de matchs et suis les classements par jeu et par école.",
  openGraph: {
    title: "PolyRank",
    description:
      "Saisis tes résultats de matchs et suis les classements par jeu et par école.",
    images: ["/apple-icon.png"],
  },
};

export const viewport: Viewport = {
  width: "device-width",
  initialScale: 1,
};

export default async function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  const mode = await getMode();

  return (
    <html
      lang="fr"
      data-mode={mode}
      className={`${geistSans.variable} ${geistMono.variable} h-full antialiased`}
    >
      <body
        className="flex min-h-full flex-col overflow-x-hidden font-sans"
        suppressHydrationWarning
      >
        <InAppBrowserBanner />
        <SideNav />
        <main className="mx-auto w-full max-w-3xl flex-1 px-4 pt-4 pb-24 md:pb-12 md:pl-24 lg:pl-4">
          {children}
          <Suspense fallback={null}>
            <NavigationTracker />
          </Suspense>
        </main>
        <BottomNav />
      </body>
    </html>
  );
}

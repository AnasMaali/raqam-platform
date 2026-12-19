import { SectionView, sectionMetadata } from "@/components/sections/SectionView";

/** The first page of /news (everything under it) (components/sections/SectionView). Blocking: its status comes before any byte. */
export const instant = false;

/**
 * One page for every visitor: /news has no filters (src/proxy.ts answers 404 for one), so its query is never read and
 * the page is kept and answered with its lifetime (s-maxage) from its first visit, for Cloudflare too (QA-12).
 */
export const ensureStatic = "navigation";

export async function generateMetadata() {
  return sectionMetadata("news", undefined, {});
}

export default async function NewsSection() {
  return <SectionView slug="news" query={{}} />;
}

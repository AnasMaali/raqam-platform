import { SectionView, sectionMetadata } from "@/components/sections/SectionView";

/** A further page of /news (everything under it), /page/{n}: its own canonical page; past the last one, a 404. */
export const instant = false;

/** Rendered whole and kept from its first visit, as /news is (../../page.tsx): a page no visit has rendered waits for it. */
export const ensureStatic = "navigation";

/** The second page is built ahead; any other renders on its first visit and is kept. */
export function generateStaticParams() {
  return [{ n: "2" }];
}

export async function generateMetadata({ params }: PageProps<"/news/page/[n]">) {
  return sectionMetadata("news", (await params).n, {});
}

export default async function NewsSectionPage({ params }: PageProps<"/news/page/[n]">) {
  return <SectionView slug="news" rawPage={(await params).n} query={{}} />;
}

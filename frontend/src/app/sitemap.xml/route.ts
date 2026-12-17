import { sitemapIndexFiles } from "@/lib/sitemap-index";
import { getSitemapIndex, loc, servedHere, xmlResponse } from "@/lib/server/seo-files";

/*
 * The sitemap index: each part is written by /sitemaps/{name}.xml from the platform's lists; which parts it names is
 * sitemapIndexFiles (src/lib/sitemap-index.ts).
 */

export async function GET() {
  const files = sitemapIndexFiles(await getSitemapIndex(), servedHere("/video/1"));

  return xmlResponse(`<?xml version="1.0" encoding="UTF-8"?>
<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
${files.map((f) => `<sitemap><loc>${loc(`/sitemaps/${f.name}`)}</loc>${f.updated ? `<lastmod>${f.updated}</lastmod>` : ""}</sitemap>`).join("\n")}
</sitemapindex>
`);
}

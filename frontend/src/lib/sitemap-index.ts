/*
 * Which files the sitemap index names (app/sitemap.xml), from the platform's GET /sitemaps: the pages, one file per page
 * of 2000 items (the platform lists each page as its own entry, posts?page=N, with that page's date), the news of the
 * last 48 hours, the videos. Left out: a part whose pages the site does not serve yet, and the news part while it holds
 * nothing (a sitemap must hold a <url>).
 */

export type SitemapIndexAnswer = {
  data: { type: "pages" | "posts" | "news" | "videos"; path: string; updated_at: string | null }[];
  meta: { posts_total: number; posts_per_page: number; news_total?: number };
};

export function sitemapIndexFiles(index: SitemapIndexAnswer, servesVideos: boolean): { name: string; updated: string | null }[] {
  const files: { name: string; updated: string | null }[] = [];
  for (const entry of index.data) {
    if (entry.type === "posts") {
      const page = Number(new URL(entry.path, "http://x").searchParams.get("page") ?? 1);
      if (Number.isInteger(page) && page >= 1) files.push({ name: `posts-${page}.xml`, updated: entry.updated_at });
    } else if (entry.type === "news") {
      if (index.meta.news_total !== 0) files.push({ name: "news.xml", updated: entry.updated_at });
    } else if (entry.type !== "videos" || servesVideos) files.push({ name: `${entry.type}.xml`, updated: entry.updated_at });
  }

  return files.filter((file, i) => files.findIndex((f) => f.name === file.name) === i);
}

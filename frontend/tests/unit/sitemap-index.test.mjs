// The files the sitemap index names (src/lib/sitemap-index.ts), from the platform's GET /sitemaps answer: one entry per
// page of 2000 items (posts?page=N), the news of the last 48 hours with their count, the videos. Run: npm run test:unit.
import assert from "node:assert/strict";
import { test } from "node:test";

const { sitemapIndexFiles } = await import("../../src/lib/sitemap-index.ts");

const index = (meta) => ({
  data: [
    { type: "pages", path: "/sitemaps/pages", updated_at: null },
    { type: "posts", path: "/sitemaps/posts?page=1", updated_at: null },
    { type: "posts", path: "/sitemaps/posts?page=2", updated_at: "2026-12-17T10:00:00Z" },
    { type: "news", path: "/sitemaps/news", updated_at: null },
    { type: "videos", path: "/sitemaps/videos", updated_at: null },
  ],
  meta: { posts_total: 2001, posts_per_page: 2000, ...meta },
});

test("every part once; each page of items once, with its own date", () => {
  assert.deepEqual(sitemapIndexFiles(index({ news_total: 3 }), true), [
    { name: "pages.xml", updated: null },
    { name: "posts-1.xml", updated: null },
    { name: "posts-2.xml", updated: "2026-12-17T10:00:00Z" },
    { name: "news.xml", updated: null },
    { name: "videos.xml", updated: null },
  ]);
});

test("while the news part holds nothing (no news in the last 48 hours) it is left out: a sitemap must hold a <url>", () => {
  assert.deepEqual(
    sitemapIndexFiles(index({ news_total: 0 }), true).map((f) => f.name),
    ["pages.xml", "posts-1.xml", "posts-2.xml", "videos.xml"],
  );
});

test("an answer without the news count keeps the news part", () => {
  assert.ok(sitemapIndexFiles(index({}), true).some((f) => f.name === "news.xml"));
});

test("the videos' part is left out while the site does not serve video pages", () => {
  assert.ok(!sitemapIndexFiles(index({ news_total: 3 }), false).some((f) => f.name === "videos.xml"));
});

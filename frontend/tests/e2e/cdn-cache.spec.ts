import { createHmac } from "node:crypto";
import { readFileSync } from "node:fs";

import { expect, test, type APIRequestContext } from "@playwright/test";

import { webhookSecret } from "./helpers";

/*
 * What Cloudflare may keep (docs/deployment-requirements.md, "Cloudflare's cache of the site's pages"). An article and
 * /news say how long from the visit that renders them, the same as every later visit: the page Cloudflare has just
 * purged after a webhook is kept again from its next visit, not only from the one after. Nothing in them is a
 * visitor's own. A page that failed is never kept (article.spec.ts, "a platform that does not answer").
 */

const kept = /^s-maxage=60, stale-while-revalidate=\d+$/;
// Any slug is this post's current one (tests/fake-api/server.mjs): a page no earlier visit has rendered.
const anySlugPost = 900200;
const fresh = () => `/news/${anySlugPost}/x-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
const news: { id: number; path: string } = JSON.parse(readFileSync("tests/fake-api/fixtures/posts.json", "utf8")).data.find(
  (p: { kind: { code: string }; id: number }) => p.kind.code === "news" && p.id !== 900001,
);

async function visit(request: APIRequestContext, path: string) {
  const response = await request.get(encodeURI(path), { maxRedirects: 0 });
  expect(response.status(), path).toBe(200);

  return response.headers()["cache-control"];
}

function refresh(request: APIRequestContext, message: object) {
  const body = JSON.stringify(message);
  const timestamp = Math.floor(Date.now() / 1000);
  const signature = `sha256=${createHmac("sha256", webhookSecret).update(`${timestamp}.${body}`).digest("hex")}`;

  return request.post("/api/revalidate", {
    data: Buffer.from(body),
    headers: { "Content-Type": "application/json", "X-Raqam-Timestamp": String(timestamp), "X-Raqam-Signature": signature },
  });
}

test.describe("pages a CDN may keep from the visit that renders them", () => {
  test.beforeEach(({}, info) => test.skip(info.project.name !== "desktop", "headers only: one size"));

  test("an article no visit has rendered yet: its first answer is kept as every later one is", async ({ request }) => {
    const path = fresh();
    const first = await visit(request, path);
    expect(first, "first visit").toMatch(kept);
    expect(await visit(request, path), "second visit").toBe(first);
  });

  test("an article the platform's webhook has just refreshed: the visit that renders it again is kept", async ({ request }) => {
    await visit(request, news.path);
    expect((await refresh(request, { type: "post", id: news.id, change: "updated", paths: [news.path] })).status()).toBe(200);
    expect(await visit(request, news.path)).toMatch(kept);
  });

  test("/news and its further pages, on every visit", async ({ request }) => {
    for (const path of ["/news", "/news/page/2"]) {
      for (let n = 1; n <= 2; n++) expect(await visit(request, path), `${path}, visit ${n}`).toMatch(kept);
    }
  });

  test("/news after a refresh, and with a query a shared link carries (a campaign's tag): kept the same way", async ({ request }) => {
    expect((await refresh(request, { type: "post", id: news.id, change: "updated", paths: [news.path] })).status()).toBe(200);
    expect(await visit(request, "/news"), "after the refresh").toMatch(kept);
    expect(await visit(request, `/news?utm_source=x${Date.now()}`), "with a query").toMatch(kept);
  });
});

// The posts prerendered at build time (src/lib/server/posts.ts): the newest ones, or one that builds as not found when the
// platform has no post yet, since a route built ahead needs at least one parameter (a new environment's first build).
// Run: npm run test:unit.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

process.env.API_BASE_URL = "http://api.test/api/v1";
process.env.API_SITE_TOKEN = "unit-test-site-token-0123456789";
process.env.SITE_URL = "https://raqam.example";

const { newestPostPaths, noPostYet, postPrefixes } = await import("../../src/lib/server/posts.ts");

const realFetch = globalThis.fetch;
afterEach(() => {
  globalThis.fetch = realFetch;
});

function answer(data) {
  globalThis.fetch = async (url) => {
    assert.equal(String(url), "http://api.test/api/v1/posts?per_page=12");
    return new Response(JSON.stringify({ data }), { status: 200, headers: { "Content-Type": "application/json" } });
  };
}

test("the newest posts, each by its section, id and slug", async () => {
  answer([
    { id: 300, slug: "مشروع-لتخزين-الطاقة", path: "/news/300/مشروع-لتخزين-الطاقة" },
    { id: 12, slug: "حلقة", path: "/podcast/12/حلقة" },
  ]);
  assert.deepEqual(await newestPostPaths(), [
    { section: "news", id: "300", slug: "مشروع-لتخزين-الطاقة" },
    { section: "podcast", id: "12", slug: "حلقة" },
  ]);
});

test("no post yet: one address that can never be a post's", async () => {
  answer([]);
  const paths = await newestPostPaths();
  assert.deepEqual(paths, [{ section: "news", id: "9999999999", slug: "-" }]);
  assert.ok(postPrefixes.includes(noPostYet.section));
  // The largest id an address may carry (src/proxy.ts and the post pages: [1-9] and at most nine more digits).
  assert.match(noPostYet.id, /^[1-9]\d{0,9}$/);
  assert.equal(noPostYet.id.length, 10);
});

import { expect, test } from "@playwright/test";

/*
 * The image optimiser (/_next/image) fetches a local picture from the site itself. Given "/\host/x.png" it asked for an
 * address the site answers with a redirect and broke on it, a raw 500 (QA-11, finding 13); a tab or a control
 * character makes the same kind of address. The site's check (src/proxy.ts) answers 400 before the optimiser runs,
 * and leaves every other picture to it.
 */

const ask = (url: string) => `/_next/image?url=${encodeURIComponent(url)}&w=64&q=75`;

test.describe.configure({ mode: "parallel" });

for (const url of ["/\\evil.example/x.png", "/brand\\logo-512.png", "/\t/evil.example/x.png", "/brand/logo-512.png\n", "/a\u0000.png", "/a\u007f.png", "/a\u0085.png"]) {
  test(`a picture address with a backslash or a control character is refused with 400: ${JSON.stringify(url)}`, async ({ request }) => {
    const response = await request.get(ask(url), { maxRedirects: 0 });
    expect(response.status()).toBe(400);
  });
}

test("a picture of the site's own still goes through the optimiser", async ({ request }) => {
  const response = await request.get(ask("/brand/logo-512.png"), { maxRedirects: 0 });
  expect(response.status()).toBe(200);
  expect(response.headers()["content-type"]).toMatch(/^image\//);
});

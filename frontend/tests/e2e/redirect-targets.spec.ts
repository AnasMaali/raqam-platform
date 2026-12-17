import { expect, test } from "@playwright/test";

import { site } from "./helpers";
import { redirectTarget, sitePath } from "../../src/lib/redirect-target";

/*
 * The site sends a visitor where the platform says (a post's current address, a move made in the panel), and never
 * to another site by accident: a browser reads "/\host" and "/<TAB>/host" as "//host". The fake API answers these
 * hostile targets on purpose (tests/fake-api/server.mjs, "hostile").
 */

// Each a target that a URL parser turns into another host, or that carries a character no address of the site has.
const hostile = ["/\\evil.example", "/\t/evil.example", "/\n/evil.example", "/\r/evil.example", "//evil.example", "/x\\y", "/a\u0000b", "/a\u007fb", "/a\u0085b", "\\\\evil.example"];

test("a target with a backslash, a control character or a second slash at its start is never usable", () => {
  for (const target of hostile) {
    expect(sitePath(target), JSON.stringify(target)).toBeNull();
    expect(redirectTarget(target), JSON.stringify(target)).toBeNull();
  }
  expect(redirectTarget("https://evil.example\\@x")).toBeNull();
  expect(redirectTarget("https:/\\evil.example")).toBeNull();
  // What the site does send visitors to.
  expect(sitePath("/news/300/مشروع")).toBe("/news/300/مشروع");
  expect(sitePath("/news/300/%D9%85")).toBe("/news/300/%D9%85");
  expect(sitePath("/")).toBe("/");
  expect(sitePath("https://example.org/x")).toBeNull();
  expect(redirectTarget("https://example.org/campaign")).toBe("https://example.org/campaign");
  expect(redirectTarget("/شروط-المسابقة")).toBe("/شروط-المسابقة");
  expect(redirectTarget("javascript:alert(1)")).toBeNull();
  expect(redirectTarget(42)).toBeNull();
});

/** The answer stays on this site: no Location, or one whose host is the site's own. */
function staysHere(location: string | undefined) {
  if (location === undefined) return true;

  return new URL(location, site).host === new URL(site).host;
}

test("a move made in the panel to a hostile target answers 404, never a redirect to another site", async ({ request }) => {
  for (const name of ["backslash", "tab", "newline", "carriage-return", "double-slash", "nul", "nel"]) {
    const answer = await request.get(`/hostile-${name}`, { maxRedirects: 0 });
    expect(staysHere(answer.headers().location), `/hostile-${name} -> ${answer.headers().location}`).toBe(true);
    expect(answer.status(), `/hostile-${name}`).toBe(404);
  }
});

test("a post whose address is hostile is never a redirect to another site", async ({ request }) => {
  // A move: 900601 to "/\evil.example", 900602 to "/<TAB>/evil.example", 900603 to "//evil.example" (in the
  // X-Raqam-Path header and in the body). 900604 is there, and its own address is "//evil.example".
  for (const id of [900601, 900602, 900603, 900604]) {
    for (const path of [`/news/${id}/old-slug`, `/news/${id}`]) {
      const answer = await request.get(path, { maxRedirects: 0 });
      expect(staysHere(answer.headers().location), `${path} -> ${answer.headers().location}`).toBe(true);
      expect(answer.status(), path).toBe(404);
    }
  }
});

test("without the address header the page itself never sends a visitor to another site", async ({ request }) => {
  // 900605 is there with "//evil.example" as its address (in the body only, so the proxy lets the page answer);
  // 900606 moves to "//evil.example", and the proxy's own check of it fails. A redirect the page streams (Next.js's
  // NEXT_REDIRECT) counts as one.
  for (const id of [900605, 900606]) {
    for (const path of [`/news/${id}/old-slug`, `/news/${id}`]) {
      const answer = await request.get(path, { maxRedirects: 0 });
      expect(staysHere(answer.headers().location), `${path} -> ${answer.headers().location}`).toBe(true);
      expect(await answer.text(), path).not.toContain("evil.example");
    }
  }
});

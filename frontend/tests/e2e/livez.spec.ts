import { expect, test } from "@playwright/test";

/* The container's health check (src/app/api/livez/route.ts): the server's own answer, never kept by anyone. */

test("/api/livez answers ok and is never cached", async ({ request }) => {
  const response = await request.get("/api/livez");
  expect(response.status()).toBe(200);
  expect(await response.text()).toBe("ok");
  expect(response.headers()["cache-control"]).toBe("no-store");
  expect(response.headers()["content-type"]).toBe("text/plain; charset=utf-8");
});

test("/api/livez takes GET only", async ({ request }) => {
  expect((await request.post("/api/livez")).status()).toBe(405);
});

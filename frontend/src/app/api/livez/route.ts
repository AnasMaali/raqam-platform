/*
 * The site container's health check (deploy/compose.yaml): this server answers. It asks nothing of the platform, so a
 * slow or stopped API never marks the site unhealthy, and a new release is put in front of visitors only once its own
 * server runs (deploy/site-switch.sh).
 *
 *   GET /api/livez  200 "ok"
 */

export function GET() {
  return new Response("ok", { headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" } });
}

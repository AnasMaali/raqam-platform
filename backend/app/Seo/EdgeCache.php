<?php

namespace App\Seo;

use Illuminate\Support\Facades\DB;

/**
 * Cloudflare's cache of the site's pages (QA-11, finding 14b). Cloudflare keeps a page as long as the site's s-maxage
 * says (60 to 90 s; docs/deployment-requirements.md, "Cloudflare's cache of the site's pages"). When content changes,
 * the site's webhook refreshes the site's own cache at once; the addresses the webhook names are then purged from
 * Cloudflare's by URL (App\Jobs\PurgeEdgeCache), so the next visitor gets the new page there too. What sits on every
 * page (menus, ads, the site's settings) is not purged by address: Cloudflare's copies expire within their s-maxage.
 */
final class EdgeCache
{
    /** The most addresses in one purge request (Cloudflare, every plan below Enterprise). */
    public const BATCH = 100;

    public static function configured(): bool
    {
        $site = (string) config('raqam.site_url');

        return preg_match('/^[0-9a-f]{32}$/', (string) config('raqam.edge_cache.zone')) === 1
            && (string) config('raqam.edge_cache.token') !== ''
            && (str_starts_with($site, 'https://') || (! app()->isProduction() && str_starts_with($site, 'http://')));
    }

    /**
     * The site's addresses a webhook message refreshed, as Cloudflare keys them: absolute, each part of the path
     * percent-encoded as a browser sends it (upper-case hex). A post adds the home page, which lists it, and its old
     * addresses, which now redirect to it but may still be cached with the old page.
     *
     * @param  array<string, mixed>  $payload
     * @return list<string>
     */
    public static function urlsFor(array $payload): array
    {
        $paths = array_values(array_filter((array) ($payload['paths'] ?? []),
            fn ($path) => is_string($path) && str_starts_with($path, '/') && ! str_starts_with($path, '//')));
        if ($paths !== [] && ($payload['type'] ?? null) === 'post') {
            $paths = [...$paths, '/', ...DB::table('redirects')->whereIn('to_path', $paths)->orderBy('id')->pluck('from_path')->all()];
        }
        $site = rtrim((string) config('raqam.site_url'), '/');

        return array_values(array_unique(array_map(
            fn (string $path) => $site.implode('/', array_map('rawurlencode', explode('/', $path))), $paths)));
    }
}

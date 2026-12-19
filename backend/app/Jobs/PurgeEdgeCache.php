<?php

namespace App\Jobs;

use App\Seo\EdgeCache;
use Illuminate\Contracts\Queue\ShouldQueue;
use Illuminate\Foundation\Queue\Queueable;
use Illuminate\Http\Client\ConnectionException;
use Illuminate\Support\Facades\Http;
use RuntimeException;

/**
 * Purges the site's changed addresses from Cloudflare's cache, by URL, in requests of at most 100 (App\Seo\EdgeCache).
 * Queued by the site's webhook once the site has refreshed. A busy or unreachable Cloudflare is tried again; a refusal
 * that will not change by trying again (a wrong token, another zone) fails at once, so the admins see it in the bell.
 * Until it is done, Cloudflare's copies expire by themselves within their s-maxage.
 */
class PurgeEdgeCache implements ShouldQueue
{
    use Queueable;

    public int $tries = 3;

    /** @var list<int> */
    public array $backoff = [10, 60];

    /** @param  list<string>  $urls */
    public function __construct(public array $urls) {}

    public function handle(): void
    {
        if (! EdgeCache::configured()) {
            return;
        }
        $endpoint = rtrim((string) config('raqam.edge_cache.api'), '/').'/zones/'.config('raqam.edge_cache.zone').'/purge_cache';

        foreach (array_chunk($this->urls, EdgeCache::BATCH) as $batch) {
            try {
                $response = Http::timeout(10)->acceptJson()->withoutRedirecting()
                    ->withToken((string) config('raqam.edge_cache.token'))->post($endpoint, ['files' => $batch]);
            } catch (ConnectionException) {
                throw new RuntimeException('Cloudflare could not be reached to purge the site\'s pages.');
            }
            if ($response->successful() && $response->json('success') === true) {
                continue;
            }
            $error = new RuntimeException('Cloudflare refused to purge the site\'s pages (HTTP '.$response->status().').');
            if ($response->status() === 429 || $response->serverError()) {
                throw $error;
            }
            $this->fail($error);

            return;
        }
    }
}

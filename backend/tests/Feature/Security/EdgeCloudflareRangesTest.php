<?php

use Illuminate\Http\Client\Factory;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Http;

/*
 * The edge server (deploy/edge/Caddyfile) believes Cloudflare's addresses from deploy/edge/cloudflare-ranges.caddy; PHP
 * believes them from config/cloudflare.php. Both lists must be the same: an address only the edge knew would be
 * refused by PHP as a visitor's, and one only PHP knew would be refused by the edge (403). proxies:cloudflare-ranges
 * --write writes both.
 */

const EDGE_RANGES_FILE = __DIR__.'/../../../../deploy/edge/cloudflare-ranges.caddy';
const EDGE_CADDYFILE = __DIR__.'/../../../../deploy/edge/Caddyfile';

/** @return list<string> the ranges of the edge's one trusted_proxies line */
function edgeRanges(): array
{
    $lines = array_values(array_filter(array_map('trim', file(EDGE_RANGES_FILE)), fn (string $l) => $l !== '' && ! str_starts_with($l, '#')));
    expect($lines)->toHaveCount(1)->and($lines[0])->toStartWith('trusted_proxies static ');

    return array_values(array_filter(explode(' ', substr($lines[0], strlen('trusted_proxies static ')))));
}

function fakeEdgeCloudflareLists(string $v4, string $v6): void
{
    Http::swap(new Factory);
    Http::fake(['www.cloudflare.com/ips-v4' => Http::response($v4), 'www.cloudflare.com/ips-v6' => Http::response($v6)]);
}

test("the edge's list of Cloudflare's addresses is config/cloudflare.php's, in the same order", function () {
    expect(edgeRanges())->toBe([...config('cloudflare.ipv4'), ...config('cloudflare.ipv6')]);
});

test('the edge reads the list on one line, in its servers options (a trusted_proxies block would silently be empty)', function () {
    $caddyfile = file_get_contents(EDGE_CADDYFILE);
    expect($caddyfile)->toMatch('/servers \{\s*(#[^\n]*\n\s*)*import cloudflare-ranges\.caddy\n/')
        ->and(preg_match_all('/trusted_proxies/', preg_replace('/#[^\n]*/', '', $caddyfile)))->toBe(0)
        ->and(file_get_contents(EDGE_RANGES_FILE))->not->toContain('{');
});

test('--write writes the edge\'s list together with config/cloudflare.php', function () {
    $config = config_path('cloudflare.php');
    $saved = [$config => file_get_contents($config), EDGE_RANGES_FILE => file_get_contents(EDGE_RANGES_FILE)];
    try {
        fakeEdgeCloudflareLists("173.245.48.0/20\n198.18.0.0/15\n", "2400:cb00::/32\n");
        expect(Artisan::call('proxies:cloudflare-ranges', ['--write' => true]))->toBe(0)
            ->and(edgeRanges())->toBe(['173.245.48.0/20', '198.18.0.0/15', '2400:cb00::/32'])
            ->and(file_get_contents(EDGE_RANGES_FILE))->toStartWith('#');
    } finally {
        foreach ($saved as $path => $text) {
            file_put_contents($path, $text);
        }
    }
});

test('a refused list writes neither file', function () {
    $saved = file_get_contents(EDGE_RANGES_FILE);
    fakeEdgeCloudflareLists("173.245.48.0/20\n0.0.0.0/0\n", implode("\n", config('cloudflare.ipv6')));
    expect(Artisan::call('proxies:cloudflare-ranges', ['--write' => true]))->toBe(1)
        ->and(file_get_contents(EDGE_RANGES_FILE))->toBe($saved);
});

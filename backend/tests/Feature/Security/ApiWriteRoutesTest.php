<?php

use App\Accounts\CustomerSessions;
use App\Ads\AdClickLink;
use App\Analytics\StatsKeys;
use App\Models\User;
use App\Payments\Gateways\FakeGateway;
use App\Services\ServiceCatalog;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\Factory;
use Illuminate\Routing\Route as LaravelRoute;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\Str;

uses(RefreshDatabase::class);

const WRITE_SITE_TOKEN = 'write-routes-site-token';

/**
 * Every route of the API that writes anything, and who may call it. A new one fails the first test until it is named here.
 * site: only the site's server (its token and a valid visitor address), else 403 site_only.
 * customer: the same, and then a signed-in customer's session, else 401 signed_out.
 * counted: always 204, so a caller learns nothing; counted only for the site's server naming the visitor.
 * brevo, gateway: called by an outside service, with its own secret.
 */
const WRITE_ROUTES = [
    'POST api/v1/contact' => 'site',
    'POST api/v1/chat/messages' => 'site',
    'POST api/v1/newsletter/subscribe' => 'site',
    'POST api/v1/newsletter/confirm' => 'site',
    'POST api/v1/newsletter/resend' => 'site',
    'POST api/v1/newsletter/unsubscribe' => 'site',
    'POST api/v1/account/register' => 'site',
    'POST api/v1/account/register/confirm' => 'site',
    'POST api/v1/account/register/resend' => 'site',
    'POST api/v1/account/login' => 'site',
    'POST api/v1/account/password/forgot' => 'site',
    'POST api/v1/account/password/reset' => 'site',
    'POST api/v1/bookings' => 'site',
    'POST api/v1/bookings/track' => 'site',
    'POST api/v1/bookings/pay' => 'site',
    'POST api/v1/payments/return' => 'site',
    'DELETE api/v1/account' => 'customer',
    'POST api/v1/account/logout' => 'customer',
    'POST api/v1/account/password' => 'customer',
    'PATCH api/v1/account/profile' => 'customer',
    'PUT api/v1/account/follows/{kind}/{id}' => 'customer',
    'DELETE api/v1/account/follows/{kind}/{id}' => 'customer',
    'PUT api/v1/account/saved/{post}' => 'customer',
    'DELETE api/v1/account/saved/{post}' => 'customer',
    'POST api/v1/stats/hits' => 'counted',
    'POST api/v1/ads/impressions' => 'counted',
    'POST api/v1/services/{slug}/contact' => 'counted',
    'POST api/v1/newsletter/brevo-webhook' => 'brevo',
    'POST api/v1/payments/webhooks/{gateway}' => 'gateway',
];

/** Requests that are not the site's server: none of them may pass for it. */
const WRITE_FORGERIES = [
    'no token' => ['X-Raqam-Visitor-Ip' => '203.0.113.9'],
    'a wrong token' => ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN.'x', 'X-Raqam-Visitor-Ip' => '203.0.113.9'],
    'the token cut short' => ['X-Raqam-Site-Token' => 'write-routes-site', 'X-Raqam-Visitor-Ip' => '203.0.113.9'],
    'the token, no visitor' => ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN],
    'the token, a visitor that is no address' => ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => 'not-an-address'],
    'the token, a list of visitors' => ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '203.0.113.9, 198.51.100.1'],
    'the token, an impossible address' => ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '999.0.0.1'],
];

beforeEach(function () {
    config(['raqam.api.site_token' => WRITE_SITE_TOKEN, 'mail.default' => 'array', 'raqam.newsletter.brevo.webhook_token' => str_repeat('w', 40),
        'raqam.payments.fake_secret' => 'fake-gateway-secret', 'raqam.turnstile.secret' => 'turnstile-secret', 'raqam.turnstile.hostnames' => 'raqam.ps']);
    Cache::flush();
    foreach (['customer_accounts' => 'حسابات العملاء', 'booking' => 'نظام الحجز الإلكتروني'] as $key => $label) {
        DB::table('feature_flags')->insertOrIgnore(['key' => $key, 'description_ar' => $label, 'is_enabled' => false]);
    }
    DB::table('feature_flags')->insertOrIgnore(['key' => 'online_payments', 'description_ar' => 'الدفع الإلكتروني', 'is_enabled' => false, 'depends_on' => 'booking']);
});

/** @return array<string, LaravelRoute> "METHOD uri" => route, for every API route that is not a read */
function writeRoutes(): array
{
    $routes = [];
    foreach (Route::getRoutes() as $route) {
        if (! str_starts_with($route->uri(), 'api/')) {
            continue;
        }
        foreach (array_diff($route->methods(), ['GET', 'HEAD', 'OPTIONS']) as $method) {
            $routes["{$method} {$route->uri()}"] = $route;
        }
    }

    return $routes;
}

/** The switches a route waits for (feature:a,b), none for a route of V1. @return list<string> */
function writeRouteSwitches(LaravelRoute $route): array
{
    foreach ($route->gatherMiddleware() as $middleware) {
        if (is_string($middleware) && preg_match('/^(?:feature|App\\\\Http\\\\Middleware\\\\RequireFeature):(.+)$/', $middleware, $m)) {
            return explode(',', $m[1]);
        }
    }

    return [];
}

function writeSwitchesOn(): void
{
    DB::table('feature_flags')->whereIn('key', ['customer_accounts', 'booking', 'online_payments'])->update(['is_enabled' => true]);
}

/** The address of a route with its parameters filled in. */
function writeRouteUrl(string $uri): string
{
    return '/'.strtr($uri, ['{kind}' => 'category', '{id}' => '1', '{post}' => '1', '{slug}' => 'no-such-service', '{gateway}' => 'fake']);
}

function writeCall(string $key, array $headers, array $body = [])
{
    [$method, $uri] = explode(' ', $key, 2);

    return test()->flushHeaders()->withHeaders($headers + ['User-Agent' => PERSON_AGENT])->json($method, writeRouteUrl($uri), $body);
}

test('every API route that writes is named with who may call it, and nothing named is gone', function () {
    $routes = array_keys(writeRoutes());
    sort($routes);
    $named = array_keys(WRITE_ROUTES);
    sort($named);

    expect($routes)->toBe($named)->and(count($routes))->toBeGreaterThan(25);
});

test('a dormant route is a 404 for everyone while its switch is off, the site\'s server included', function () {
    $dormant = array_filter(writeRoutes(), fn (LaravelRoute $route) => writeRouteSwitches($route) !== []);
    expect(array_keys($dormant))->toContain('POST api/v1/bookings', 'POST api/v1/payments/webhooks/{gateway}', 'DELETE api/v1/account');

    foreach (array_keys($dormant) as $key) {
        expect(writeCall($key, ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '203.0.113.9'])->status())->toBe(404, $key);
    }
});

test('only the site\'s server passes a site route: every forgery is refused before anything is read', function (string $forgery) {
    writeSwitchesOn();
    $headers = WRITE_FORGERIES[$forgery];
    $before = DB::table('contact_messages')->count() + DB::table('bot_messages')->count() + DB::table('users')->count();

    foreach (array_keys(array_filter(WRITE_ROUTES, fn ($kind) => in_array($kind, ['site', 'customer'], true))) as $key) {
        $answer = writeCall($key, $headers, ['email' => 'sami@example.com', 'message' => 'نص', 'turnstile_token' => 'tok']);
        expect([$key, $answer->status(), $answer->json('error.code')])->toBe([$key, 403, 'site_only']);
    }
    expect(DB::table('contact_messages')->count() + DB::table('bot_messages')->count() + DB::table('users')->count())->toBe($before);
})->with(array_keys(WRITE_FORGERIES));

test('a server without its token set refuses an empty one', function () {
    config(['raqam.api.site_token' => '']);
    writeSwitchesOn();

    foreach (array_keys(array_filter(WRITE_ROUTES, fn ($kind) => in_array($kind, ['site', 'customer'], true))) as $key) {
        expect(writeCall($key, ['X-Raqam-Site-Token' => '', 'X-Raqam-Visitor-Ip' => '203.0.113.9'])->status())->toBe(403, $key);
    }
});

test('a customer route needs a live session: none, a made-up one, and one already signed out are all signed out', function () {
    writeSwitchesOn();
    $sessions = app(CustomerSessions::class);
    $closed = $sessions->open(User::factory()->create());
    $sessions->close($closed);
    $site = ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '203.0.113.9'];

    foreach (array_keys(array_filter(WRITE_ROUTES, fn ($kind) => $kind === 'customer')) as $key) {
        foreach (['none' => [], 'made up' => ['Authorization' => 'Bearer '.str_repeat('a', 64)], 'signed out' => ['Authorization' => "Bearer {$closed}"]] as $case => $bearer) {
            $answer = writeCall($key, $site + $bearer);
            expect([$key, $case, $answer->status(), $answer->json('error.code')])->toBe([$key, $case, 401, 'signed_out']);
        }
    }
});

test('a counted route answers every forgery like the site and counts nothing; the site\'s own report is counted', function () {
    $campaign = adCampaign();
    Cache::increment('ads:version');
    $service = app(ServiceCatalog::class)->save(null, [
        'group_id' => DB::table('service_groups')->value('id'), 'name_ar' => 'خدمة', 'summary' => 'خدمة.', 'price_mode' => 'on_request', 'price' => null,
        'currency_code' => 'ILS', 'price_note' => null, 'is_active' => true, 'deliverables' => [], 'faqs' => [],
    ], null);
    $reports = [
        'POST api/v1/stats/hits' => fn (array $headers) => test()->flushHeaders()->withHeaders($headers + ['X-Raqam-Visitor-Ua' => PERSON_AGENT, 'User-Agent' => PERSON_AGENT])
            ->postJson('/api/v1/stats/hits', ['type' => 'view', 'path' => '/about']),
        'POST api/v1/ads/impressions' => fn (array $headers) => test()->flushHeaders()->withHeaders($headers + ['X-Raqam-Visitor-Ua' => PERSON_AGENT, 'User-Agent' => PERSON_AGENT])
            ->postJson('/api/v1/ads/impressions', ['view_id' => 'view-'.Str::random(8), 'items' => [['campaign_id' => $campaign->id, 'placement' => 'header_leaderboard']]]),
        'POST api/v1/services/{slug}/contact' => fn (array $headers) => test()->flushHeaders()->withHeaders($headers + ['X-Raqam-Visitor-Ua' => PERSON_AGENT, 'User-Agent' => PERSON_AGENT])
            ->postJson('/api/v1/services/'.rawurlencode($service->slug).'/contact', ['channel' => 'phone']),
    ];
    $counted = fn () => [
        (int) StatsKeys::redis()->hget(StatsKeys::day(StatsKeys::today(), 'site'), 'page_views'),
        (int) DB::table('ad_stats_daily')->sum('impressions'),
        (int) DB::table('service_contact_clicks_daily')->sum('clicks'),
    ];
    expect(array_keys($reports))->toBe(array_keys(array_filter(WRITE_ROUTES, fn ($kind) => $kind === 'counted')));

    foreach (WRITE_FORGERIES as $forgery => $headers) {
        foreach ($reports as $key => $report) {
            $this->travel(31)->seconds();
            expect([$key, $forgery, $report($headers)->status()])->toBe([$key, $forgery, 204]);
        }
    }
    expect($counted())->toBe([0, 0, 0]);

    foreach ($reports as $report) {
        $report(['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '198.51.100.20'])->assertNoContent();
    }
    expect($counted())->toBe([1, 1, 1]);
});

test('an address a caller names without the token is not believed: the ad click is the request\'s own visitor', function () {
    $campaign = adCampaign();
    $path = parse_url(AdClickLink::url($campaign->id, 'header_leaderboard'), PHP_URL_PATH);

    foreach (['198.51.100.1', '198.51.100.2', '198.51.100.3'] as $named) {
        $this->flushHeaders()->withHeaders(['User-Agent' => PERSON_AGENT, 'X-Raqam-Visitor-Ip' => $named])->get($path)->assertStatus(302);
    }
    // Three addresses named, one request address: one visitor, one click (the double-click gap).
    expect((int) DB::table('ad_stats_daily')->where('campaign_id', $campaign->id)->sum('clicks'))->toBe(1);
});

test('a Turnstile answer is asked for again each time: a solved challenge sent twice is refused the second time', function () {
    $answers = Http::sequence()
        ->push(['success' => true, 'action' => 'contact', 'hostname' => 'raqam.ps'])
        ->push(['success' => false, 'error-codes' => ['timeout-or-duplicate']]);
    Http::swap(new Factory);
    Http::fake(['challenges.cloudflare.com/*' => $answers]);
    $form = ['name' => 'سامي', 'email' => 'sami@example.com', 'phone' => '', 'subject' => 'سؤال', 'message' => 'نص الرسالة', 'turnstile_token' => 'the-same-token', 'website' => ''];
    $site = ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN, 'X-Raqam-Visitor-Ip' => '203.0.113.9', 'User-Agent' => PERSON_AGENT];

    $this->flushHeaders()->withHeaders($site)->postJson('/api/v1/contact', $form)->assertStatus(202);
    expect($this->flushHeaders()->withHeaders($site)->postJson('/api/v1/contact', $form)->status())->toBeGreaterThanOrEqual(400);

    Http::assertSentCount(2);
    expect(DB::table('contact_messages')->count())->toBe(1);
});

test('the outside services\' routes need their own secret: Brevo\'s token, the gateway\'s signature', function () {
    writeSwitchesOn();
    DB::table('payment_gateways')->where('code', 'fake')->update(['is_active' => true]);
    foreach ([[], ['X-Raqam-Brevo-Token' => ''], ['X-Raqam-Brevo-Token' => str_repeat('w', 39)], ['X-Raqam-Site-Token' => WRITE_SITE_TOKEN]] as $headers) {
        writeCall('POST api/v1/newsletter/brevo-webhook', $headers, ['event' => 'unsubscribed', 'email' => 'sami@example.com'])->assertNotFound();
    }
    writeCall('POST api/v1/newsletter/brevo-webhook', ['X-Raqam-Brevo-Token' => str_repeat('w', 40)], ['event' => 'unsubscribed', 'email' => 'sami@example.com'])->assertNoContent();

    $body = json_encode(['id' => 'evt-1', 'type' => 'paid', 'order_id' => 'order-1']);
    $send = fn (array $headers) => $this->flushHeaders()->call('POST', '/api/v1/payments/webhooks/fake', [], [], [], array_merge(['CONTENT_TYPE' => 'application/json'], $headers), $body);
    $send([])->assertStatus(401);
    $send(['HTTP_X_RAQAM_SITE_TOKEN' => WRITE_SITE_TOKEN])->assertStatus(401);
    $send(['HTTP_'.strtoupper(str_replace('-', '_', FakeGateway::SIGNATURE_HEADER)) => hash_hmac('sha256', $body.' ', 'fake-gateway-secret')])->assertStatus(401);
    $signed = ['HTTP_'.strtoupper(str_replace('-', '_', FakeGateway::SIGNATURE_HEADER)) => hash_hmac('sha256', $body, 'fake-gateway-secret')];
    $send($signed)->assertOk()->assertJsonPath('data.received', true);
    // The same notice again is kept once and done once.
    $send($signed)->assertOk();
    expect(DB::table('payment_events')->where('gateway_event_id', 'evt-1')->count())->toBe(1)
        ->and(DB::table('payment_events')->where('signature_valid', false)->count())->toBe(1);   // the same unsigned body, kept once
});

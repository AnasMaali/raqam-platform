<?php

use App\Content\PostSaver;
use App\Integrations\Secrets;
use App\Jobs\GenerateMediaVariants;
use App\Jobs\PublishScheduledPost;
use App\Jobs\PurgeEdgeCache;
use App\Jobs\SendSiteWebhook;
use App\Media\MediaUploader;
use App\Models\Category;
use App\Models\User;
use App\Seo\EdgeCache;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\ConnectionException;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Bus;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;

uses(RefreshDatabase::class);

const EDGE_ZONE = '0123456789abcdef0123456789abcdef';
const EDGE_TOKEN = 'a-cache-purge-token-for-tests-0123456789';

/** The webhook to the site and Cloudflare's purge, both set up. */
function edgeCacheOn(): void
{
    config([
        'raqam.site_webhook.url' => 'https://site.example/api/revalidate', 'raqam.site_webhook.secret' => 'test-secret-0123456789',
        'raqam.edge_cache.zone' => EDGE_ZONE, 'raqam.edge_cache.token' => EDGE_TOKEN,
        'raqam.edge_cache.api' => 'https://api.cloudflare.example/client/v4',
    ]);
}

function siteAddress(string $path): string
{
    return 'https://raqam.example'.implode('/', array_map('rawurlencode', explode('/', $path)));
}

beforeEach(function () {
    config(['raqam.site_url' => 'https://raqam.example']);
});

test('off unless the zone, the token and the site address are all set', function (array $settings) {
    edgeCacheOn();
    config($settings);
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 200)]);

    expect(EdgeCache::configured())->toBeFalse();
    (new SendSiteWebhook(['type' => 'page', 'id' => 1, 'paths' => ['/about']]))->handle();

    Bus::assertNotDispatched(PurgeEdgeCache::class);
    Http::assertSentCount(1);   // the webhook to the site, nothing to Cloudflare
})->with([
    'no zone' => [['raqam.edge_cache.zone' => '']],
    'no token' => [['raqam.edge_cache.token' => '']],
    'a zone that is not a zone id' => [['raqam.edge_cache.zone' => 'example.com']],
    'no site address' => [['raqam.site_url' => '']],
]);

test('set up, it is on; a plain http site address only while developing', function () {
    edgeCacheOn();
    expect(EdgeCache::configured())->toBeTrue();

    config(['raqam.site_url' => 'http://raqam.example']);
    expect(EdgeCache::configured())->toBeTrue();
    app()->detectEnvironment(fn () => 'production');
    expect(EdgeCache::configured())->toBeFalse();
});

test('once the site has refreshed, the same addresses are purged, written as Cloudflare keys them', function () {
    edgeCacheOn();
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 200)]);

    (new SendSiteWebhook(['type' => 'services', 'change' => 'service', 'paths' => ['/services', '/services/تصميم-شعار', '/advertise']]))->handle();

    Bus::assertDispatched(PurgeEdgeCache::class, fn (PurgeEdgeCache $job) => $job->urls === [
        'https://raqam.example/services', siteAddress('/services/تصميم-شعار'), 'https://raqam.example/advertise',
    ]);
    expect(siteAddress('/services/تصميم-شعار'))->toContain('%D8%AA%D8%B5');   // UTF-8, upper-case hex, as browsers send it
});

test('a post: its address, the home page that lists it, and its old addresses that now redirect to it', function () {
    edgeCacheOn();
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 200)]);
    DB::table('redirects')->insert([
        ['from_path' => '/news/5/عنوان-قديم', 'to_path' => '/news/5/عنوان-جديد', 'status_code' => 301],
        ['from_path' => '/news/5/أقدم', 'to_path' => '/news/5/عنوان-جديد', 'status_code' => 301],
        ['from_path' => '/news/6/غيره', 'to_path' => '/news/6/آخر', 'status_code' => 301],
    ]);

    (new SendSiteWebhook(['type' => 'post', 'id' => 5, 'change' => 'updated', 'paths' => ['/news/5/عنوان-جديد']]))->handle();

    Bus::assertDispatched(PurgeEdgeCache::class, function (PurgeEdgeCache $job) {
        $want = [siteAddress('/news/5/عنوان-جديد'), 'https://raqam.example/', siteAddress('/news/5/عنوان-قديم'), siteAddress('/news/5/أقدم')];
        sort($want);
        $got = $job->urls;
        sort($got);

        return $got === $want;
    });
});

test('nothing to purge by address (menus, ads, the site\'s settings, refresh everything): no purge', function (string $type) {
    edgeCacheOn();
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 200)]);

    (new SendSiteWebhook(['type' => $type, 'change' => 'x', 'paths' => []]))->handle();

    Bus::assertNotDispatched(PurgeEdgeCache::class);
})->with(['menus', 'ads', 'site', 'all']);

test('an address that is not a path of the site is never sent', function () {
    edgeCacheOn();
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 200)]);

    (new SendSiteWebhook(['type' => 'page', 'paths' => ['//evil.example/x', 'https://evil.example/', '', 7, '/ok']]))->handle();

    Bus::assertDispatched(PurgeEdgeCache::class, fn (PurgeEdgeCache $job) => $job->urls === ['https://raqam.example/ok']);
});

test('a site that did not refresh: nothing is purged (Cloudflare would only fetch the old page again)', function () {
    edgeCacheOn();
    Bus::fake([PurgeEdgeCache::class]);
    Http::fake(['site.example/*' => Http::response('', 500)]);

    expect(fn () => (new SendSiteWebhook(['type' => 'page', 'paths' => ['/about']]))->handle())->toThrow(Exception::class);
    Bus::assertNotDispatched(PurgeEdgeCache::class);
});

test('the purge: one request per 100 addresses, to the zone, with the token as a bearer', function () {
    edgeCacheOn();
    Http::fake(['api.cloudflare.example/*' => Http::response(['success' => true, 'errors' => [], 'result' => ['id' => EDGE_ZONE]])]);
    $urls = array_map(fn (int $i) => "https://raqam.example/p/{$i}", range(1, 230));

    (new PurgeEdgeCache($urls))->handle();

    Http::assertSentCount(3);
    $sent = [];
    Http::assertSent(function (Request $request) use (&$sent) {
        $sent[] = $request['files'];

        return $request->method() === 'POST'
            && $request->url() === 'https://api.cloudflare.example/client/v4/zones/'.EDGE_ZONE.'/purge_cache'
            && $request->header('Authorization') === ['Bearer '.EDGE_TOKEN]
            && array_keys($request->data()) === ['files'];
    });
    expect(array_map('count', $sent))->toBe([100, 100, 30])->and(array_merge(...$sent))->toBe($urls);
});

test('Cloudflare busy or out of reach: the job is tried again, and the token is in no message', function (Closure $answer) {
    edgeCacheOn();
    Http::fake(['api.cloudflare.example/*' => $answer]);

    try {
        (new PurgeEdgeCache(['https://raqam.example/x']))->handle();
        $this->fail('no exception');
    } catch (RuntimeException $e) {
        expect($e->getMessage())->toContain('Cloudflare')->not->toContain(EDGE_TOKEN);
    }
})->with([
    'too many requests' => [fn () => fn () => Http::response(['success' => false], 429)],
    'a server error' => [fn () => fn () => Http::response('', 502)],
    'no connection' => [fn () => fn () => throw new ConnectionException('refused')],
]);

test('a refusal that trying again will not change (a wrong token, another zone) fails at once', function (int $status, array $body) {
    edgeCacheOn();
    Http::fake(['api.cloudflare.example/*' => Http::response($body, $status)]);

    $job = (new PurgeEdgeCache(['https://raqam.example/x']))->withFakeQueueInteractions();
    $job->handle();

    $job->assertFailed();
})->with([
    'forbidden' => [403, ['success' => false, 'errors' => [['code' => 10000, 'message' => 'Authentication error']]]],
    'answered 200 but not done' => [200, ['success' => false, 'errors' => [['code' => 1012, 'message' => 'x']]]],
]);

test('the token is a secret: never written down', function () {
    edgeCacheOn();

    expect(Secrets::scrub('Bearer '.EDGE_TOKEN))->toBe('Bearer '.Secrets::MARK);
});

test('publishing a post purges its page and the home page from Cloudflare, after the site refreshed', function () {
    Storage::fake('media_local_public');
    Bus::fake([GenerateMediaVariants::class, PublishScheduledPost::class]);
    ensurePostKinds();
    $user = User::factory()->staff()->create();
    $this->actingAs($user);
    $cover = app(MediaUploader::class)->store(uploadFile(imageBytes(300, 200)), 'c.jpg', ['alt_text' => 'x'], null)->asset;
    edgeCacheOn();
    $order = [];
    Http::fake([
        'site.example/*' => function () use (&$order) {
            $order[] = 'site';

            return Http::response('', 200);
        },
        'api.cloudflare.example/*' => function () use (&$order) {
            $order[] = 'cloudflare';

            return Http::response(['success' => true]);
        },
    ]);

    $post = app(PostSaver::class)->create('news', 'خبر', $user->id);
    app(PostSaver::class)->save($post, ['title' => 'خبر عاجل', 'body' => '<p>نص</p>', 'category_id' => Category::value('id'),
        'cover_media_id' => $cover->id, 'status' => 'published'], $user->id);
    $post->refresh();

    expect($order)->toBe(['site', 'cloudflare']);
    Http::assertSent(fn (Request $request) => str_contains($request->url(), 'purge_cache')
        && in_array(siteAddress("/news/{$post->id}/{$post->slug}"), $request['files'], true)
        && in_array('https://raqam.example/', $request['files'], true));
});

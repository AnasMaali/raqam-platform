<?php

use App\Auth\AdminSignIn;
use App\Auth\ChallengeFailed;
use App\Console\PanelTurnstileCommand;
use App\Filament\Pages\Auth\AdminLogin;
use App\Mail\AdminLoginCode;
use App\Mail\TemplatedEmail;
use App\Models\User;
use App\Support\ProductionChecks;
use App\Support\Turnstile;
use Filament\Facades\Filament;
use Illuminate\Console\Scheduling\Schedule;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\ConnectionException;
use Illuminate\Http\Client\Factory;
use Illuminate\Http\Client\Request as SentRequest;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Mail;
use Livewire\Livewire;

uses(RefreshDatabase::class);

/*
 * Turnstile on the panel's sign-in (24.10, decisions A and B): its own widget and keys, checked by our server after the
 * limits and before the account is looked at, failing closed; a refusal is a login_attempts row, and one IP can never
 * write more rows than its hourly limit. The page loads Cloudflare's widget, and only that page allows it in its policy.
 * TURNSTILE_PANEL_OFF is the break-glass switch, told to the admins every day while it is set.
 *
 * Cloudflare's siteverify is faked with answers shaped like its real ones (the published test keys answer success with
 * hostname example.com and no action, so action and hostname can only be checked with a stand-in).
 */

const PT_SITE_KEY = '1x00000000000000000000AA';            // Cloudflare's "always passes" site key
const PT_SECRET = 'panel-widget-secret-for-tests';
const PT_HOST = 'panel.raqam.example';
const PT_IP = '203.0.113.50';

beforeEach(function () {
    Filament::setCurrentPanel('admin');
    Mail::fake();
    $this->withoutDefer();
    Http::swap(new Factory);
    Http::preventStrayRequests();
    config([
        'raqam.turnstile.panel.site_key' => PT_SITE_KEY,
        'raqam.turnstile.panel.secret' => PT_SECRET,
        'raqam.turnstile.panel.hostnames' => PT_HOST,
        'raqam.turnstile.panel.off' => false,
        'raqam.turnstile.secret' => 'the-site-widget-secret',
        'raqam.turnstile.hostnames' => 'raqam.example',
    ]);
    request()->server->set('REMOTE_ADDR', PT_IP);
    User::factory()->staff()->create(['email' => 'admin@raqam.ps', 'password_hash' => 'correct horse battery']);
});

/** siteverify answers this for every token. */
function ptCloudflare(array|Closure $answer, int $status = 200): void
{
    Http::fake(['challenges.cloudflare.com/*' => $answer instanceof Closure ? $answer : Http::response($answer, $status)]);
}

function ptSolved(string $action = Turnstile::PANEL_ACTION, string $hostname = PT_HOST): array
{
    return ['success' => true, 'challenge_ts' => '2026-11-28T10:00:00.000Z', 'hostname' => $hostname, 'action' => $action, 'error-codes' => []];
}

function ptBegin(string $email = 'admin@raqam.ps', ?string $token = 'a-token', string $password = 'correct horse battery'): string
{
    try {
        return app(AdminSignIn::class)->begin($email, $password, $token) === null ? 'moved on' : 'throttled';
    } catch (ChallengeFailed) {
        return 'challenge';
    }
}

function ptAlertMails(): int
{
    $ours = fn (TemplatedEmail $m) => $m->templateKey === 'admin_panel_turnstile_off' && $m->hasTo('owner@raqam.example');

    return Mail::sent(TemplatedEmail::class, $ours)->count() + Mail::queued(TemplatedEmail::class, $ours)->count();
}

function ptRows(): array
{
    return DB::table('login_attempts')->orderBy('id')->pluck('failure_reason')->all();
}

// ---- the check -----------------------------------------------------------------------------------

test('a challenge solved for the sign-in on the panel host lets the sign-in go on, asked with our secret and the visitor\'s address', function () {
    ptCloudflare(ptSolved());

    expect(ptBegin())->toBe('moved on');

    Mail::assertSent(AdminLoginCode::class, 1);
    Http::assertSent(fn (SentRequest $r) => $r->url() === Turnstile::VERIFY_URL && $r['secret'] === PT_SECRET && $r['response'] === 'a-token'
        && $r['remoteip'] === PT_IP && filled($r['idempotency_key']));
    expect(ptRows())->toBe([]);
});

test('the panel uses its own widget: the site\'s secret and hosts are never used for the sign-in', function () {
    ptCloudflare(ptSolved(hostname: 'raqam.example'));          // solved on the site's host

    expect(ptBegin())->toBe('challenge');
    Http::assertSent(fn (SentRequest $r) => $r['secret'] === PT_SECRET);
    Http::assertNotSent(fn (SentRequest $r) => $r['secret'] === 'the-site-widget-secret');
});

test('every answer but a solved one for this form on the panel host refuses the sign-in (fails closed)', function (?array $answer, int $status) {
    ptCloudflare($answer ?? fn () => throw new ConnectionException('timed out'), $status);

    expect(ptBegin())->toBe('challenge')
        ->and(ptRows())->toBe(['turnstile']);
    if ($answer !== null) {
        Http::assertSentCount(1);                                 // asked, and refused on the answer
    }
    Mail::assertNothingSent();
    expect(session('admin_sign_in'))->toBeNull();               // no code page to move on to
})->with([
    'refused (always-fail key)' => [['success' => false, 'error-codes' => ['invalid-input-response'], 'messages' => []], 200],
    'solved for another form' => [['success' => true, 'hostname' => PT_HOST, 'action' => 'contact', 'error-codes' => []], 200],
    'solved without an action (test keys)' => [['success' => true, 'hostname' => PT_HOST, 'error-codes' => []], 200],
    'solved on another host' => [['success' => true, 'hostname' => 'evil.example', 'action' => Turnstile::PANEL_ACTION, 'error-codes' => []], 200],
    'a token used before' => [['success' => false, 'error-codes' => ['timeout-or-duplicate']], 200],
    'success as text' => [['success' => 'true', 'action' => Turnstile::PANEL_ACTION, 'hostname' => PT_HOST], 200],
    'Cloudflare down' => [['success' => true, 'action' => Turnstile::PANEL_ACTION, 'hostname' => PT_HOST], 503],
    'no answer in time' => [null, 200],
]);

test('no token, or one too long, is refused without asking Cloudflare', function (?string $token) {
    ptCloudflare(ptSolved());

    expect(ptBegin(token: $token))->toBe('challenge')
        ->and(ptRows())->toBe(['turnstile']);
    Http::assertNothingSent();
})->with(['none' => [null], 'empty' => [''], 'too long' => [str_repeat('a', 2049)]]);

test('a refused challenge says nothing about the account: a real one and an unknown one are recorded alike', function () {
    ptCloudflare(['success' => false, 'error-codes' => ['invalid-input-response']]);

    expect(ptBegin('admin@raqam.ps'))->toBe('challenge')
        ->and(ptBegin('nobody@raqam.ps', password: 'whatever password'))->toBe('challenge');

    expect(DB::table('login_attempts')->orderBy('id')->get(['email', 'user_id', 'succeeded', 'failure_reason'])->map(fn ($r) => (array) $r)->all())->toBe([
        ['email' => 'admin@raqam.ps', 'user_id' => null, 'succeeded' => false, 'failure_reason' => 'turnstile'],
        ['email' => 'nobody@raqam.ps', 'user_id' => null, 'succeeded' => false, 'failure_reason' => 'turnstile'],
    ]);
});

// ---- the limits ------------------------------------------------------------------------------------

test('a failed challenge counts against the limits, and a refused request never reaches Cloudflare', function () {
    ptCloudflare(['success' => false, 'error-codes' => ['invalid-input-response']]);

    foreach (range(1, 5) as $i) {
        expect(ptBegin())->toBe('challenge');
    }
    expect(ptBegin())->toBe('throttled');

    Http::assertSentCount(5);
});

test('1000 failed challenges from one IP write at most its hourly limit of rows, whatever e-mails they use', function (string $emails, int $secondsApart) {
    ptCloudflare(['success' => false, 'error-codes' => ['invalid-input-response']]);
    $this->freezeTime();

    foreach (range(1, 1000) as $i) {
        $email = match ($emails) {
            'one' => 'admin@raqam.ps',
            'new' => "robot{$i}@raqam.ps",
            'few' => 'robot'.($i % 7).'@raqam.ps',
        };
        ptBegin($email, 'robot-token-'.$i, 'robot password');
        if ($secondsApart > 0) {
            $this->travel($secondsApart)->seconds();
        }
    }

    $limit = (int) config('raqam.auth.attempts_per_ip_hour');
    expect(DB::table('login_attempts')->count())->toBeLessThanOrEqual($limit)
        ->and(Http::recorded())->toHaveCount(collect(ptRows())->filter(fn ($r) => $r === 'turnstile')->count());
})->with([
    'one e-mail, all at once' => ['one', 0],
    'a new e-mail each time, all at once' => ['new', 0],
    'one e-mail over most of an hour' => ['one', 3],
    'a few e-mails over most of an hour' => ['few', 3],
]);

test('once the IP\'s limit is used up, nothing more is written', function () {
    ptCloudflare(['success' => false, 'error-codes' => ['invalid-input-response']]);
    foreach (range(1, 30) as $i) {
        ptBegin("robot{$i}@raqam.ps");
    }
    $before = DB::table('login_attempts')->count();

    foreach (range(1, 50) as $i) {
        expect(ptBegin("late{$i}@raqam.ps"))->toBe('throttled');
    }

    expect(DB::table('login_attempts')->count())->toBe($before);
});

test('the sign-in attempts keep their retention, so the table cannot only grow', function () {
    $source = file_get_contents(base_path('tests/Feature/Schema/TableGrowthTest.php'));

    expect($source)->toContain("'login_attempts' => ['audit:prune'");
});

// ---- the page ------------------------------------------------------------------------------------

test('the sign-in page shows the panel widget and allows Cloudflare in its policy, there only', function () {
    $page = $this->get(Filament::getLoginUrl())->assertOk();

    $page->assertSee('data-sitekey="'.PT_SITE_KEY.'"', false)->assertSee('data-action="admin-login"', false)
        ->assertSee(Turnstile::SCRIPT, false);
    $policy = $page->headers->get('Content-Security-Policy');
    expect($policy)->toContain("script-src 'self' 'unsafe-inline' 'unsafe-eval' https://challenges.cloudflare.com")
        ->toContain('frame-src https://challenges.cloudflare.com')
        ->not->toContain("frame-src 'none'");

    $elsewhere = $this->get(route(Filament::getCurrentOrDefaultPanel()->generateRouteName('auth.login.code')))->headers->get('Content-Security-Policy');
    expect($elsewhere)->toContain("frame-src 'none'")->not->toContain('challenges.cloudflare.com');
});

test('a failed challenge keeps the visitor on the page with a general message and asks the widget for a new token', function () {
    ptCloudflare(['success' => false, 'error-codes' => ['invalid-input-response']]);

    Livewire::test(AdminLogin::class)
        ->set('turnstile', 'a-token')
        ->fillForm(['email' => 'admin@raqam.ps', 'password' => 'correct horse battery'])
        ->call('authenticate')
        ->assertNoRedirect()
        ->assertNotified('تعذّر التحقق، حاول مرة ثانية.')
        ->assertDispatched('raqam-turnstile-reset')
        ->assertSet('turnstile', null);
});

test('a solved challenge moves on to the code page with the token from the widget', function () {
    ptCloudflare(ptSolved());

    Livewire::test(AdminLogin::class)
        ->set('turnstile', 'the-widget-token')
        ->fillForm(['email' => 'admin@raqam.ps', 'password' => 'correct horse battery'])
        ->call('authenticate')
        ->assertRedirect();

    Http::assertSent(fn (SentRequest $r) => $r['response'] === 'the-widget-token');
});

// ---- break glass ---------------------------------------------------------------------------------

test('TURNSTILE_PANEL_OFF lets the sign-in go on without the challenge, and the page and its policy without the widget', function () {
    config(['raqam.turnstile.panel.off' => true]);
    ptCloudflare(['success' => false]);

    expect(ptBegin(token: null))->toBe('moved on');
    Http::assertNothingSent();

    $page = $this->get(Filament::getLoginUrl())->assertOk()->assertDontSee('data-sitekey', false);
    expect($page->headers->get('Content-Security-Policy'))->toContain("frame-src 'none'")->not->toContain('challenges.cloudflare.com');
});

test('while the switch is off the admins hear it every day, by bell and e-mail, and the audit log says when it changed', function () {
    staffAdmin('owner@raqam.example');

    $this->artisan('auth:panel-turnstile')->assertSuccessful();                 // on: nothing to say yet
    expect(DB::table('admin_notifications')->count())->toBe(0)->and(DB::table('audit_log')->count())->toBe(0);

    config(['raqam.turnstile.panel.off' => true]);
    $this->artisan('auth:panel-turnstile')->expectsOutputToContain('switched off')->assertSuccessful();
    // The alerts' dedupe reads the database clock, which travel() does not move: the rows are aged instead.
    $age = fn (string $by) => DB::update('UPDATE admin_notifications SET created_at = created_at - ?::interval', [$by]);
    $age('22 hours');
    $this->artisan('auth:panel-turnstile')->assertSuccessful();                 // the same day: no second alert
    $age('61 minutes');
    $this->artisan('auth:panel-turnstile')->assertSuccessful();                 // the next day: again

    $owner = User::where('email', 'owner@raqam.example')->value('id');
    $alerts = DB::table('admin_notifications')->where('dedupe_key', 'panel-turnstile-off')->where('user_id', $owner)->get();
    expect($alerts)->toHaveCount(2)->and($alerts[0]->category)->toBe('security')
        ->and(ptAlertMails())->toBe(2);

    config(['raqam.turnstile.panel.off' => false]);
    $this->artisan('auth:panel-turnstile')->assertSuccessful();

    $changes = DB::table('audit_log')->join('audit_log_changes', 'audit_id', '=', 'audit_log.id')->orderBy('audit_log.id')
        ->get(['action', 'field', 'old_value', 'new_value'])->map(fn ($r) => (array) $r)->all();
    expect($changes)->toBe([
        ['action' => 'settings', 'field' => 'panel_turnstile', 'old_value' => 'on', 'new_value' => 'off'],
        ['action' => 'settings', 'field' => 'panel_turnstile', 'old_value' => 'off', 'new_value' => 'on'],
    ])->and(DB::table('admin_notifications')->where('dedupe_key', 'panel-turnstile-off')->where('user_id', $owner)->count())->toBe(2);
});

test('found off with nothing seen before, the change is still in the audit log', function () {
    Cache::forget(PanelTurnstileCommand::STATE_KEY);
    config(['raqam.turnstile.panel.off' => true]);

    $this->artisan('auth:panel-turnstile')->assertSuccessful();

    expect(DB::table('audit_log_changes')->where('field', 'panel_turnstile')->value('new_value'))->toBe('off');
});

test('the scheduler looks every hour', function () {
    $task = collect(app(Schedule::class)->events())->first(fn ($e) => str_contains($e->command, 'auth:panel-turnstile'));

    expect($task?->expression)->toBe('0 * * * *');
});

// ---- production --------------------------------------------------------------------------------

test('production refuses to start without the panel widget, unless the switch is set on purpose', function () {
    productionConfig();
    expect(ProductionChecks::failures())->toBe([]);

    config(['raqam.turnstile.panel.site_key' => null, 'raqam.turnstile.panel.secret' => '', 'raqam.turnstile.panel.hostnames' => null]);
    expect(ProductionChecks::failures())->toContain('TURNSTILE_PANEL_SITE_KEY is not set (or set TURNSTILE_PANEL_OFF=1 on purpose).')
        ->toContain('TURNSTILE_PANEL_SECRET is not set (or set TURNSTILE_PANEL_OFF=1 on purpose).')
        ->toContain('TURNSTILE_PANEL_HOSTNAMES is not set (or set TURNSTILE_PANEL_OFF=1 on purpose).');

    config(['raqam.turnstile.panel.off' => true]);
    expect(ProductionChecks::failures())->toBe([]);
});

test('production refuses the site\'s secret for the panel, and Cloudflare\'s test keys anywhere', function (array $settings, string $failure) {
    productionConfig();
    config($settings);

    expect(ProductionChecks::failures())->toContain($failure);
})->with([
    'the site\'s secret' => [['raqam.turnstile.panel.secret' => 'a-turnstile-secret'], 'TURNSTILE_PANEL_SECRET must be the secret of the panel\'s own widget, not the site\'s.'],
    'test site key' => [['raqam.turnstile.panel.site_key' => '1x00000000000000000000AA'], 'TURNSTILE_PANEL_SITE_KEY is one of Cloudflare\'s test keys.'],
    'test panel secret' => [['raqam.turnstile.panel.secret' => '2x0000000000000000000000000000000AA'], 'TURNSTILE_PANEL_SECRET is one of Cloudflare\'s test keys.'],
    'test site secret' => [['raqam.turnstile.secret' => '1x0000000000000000000000000000000AA'], 'TURNSTILE_SECRET_KEY is one of Cloudflare\'s test keys.'],
]);

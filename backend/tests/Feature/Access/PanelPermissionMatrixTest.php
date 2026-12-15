<?php

use App\Access\Access;
use App\Access\PanelPermissions;
use App\Access\PermissionCatalog;
use App\Filament\Concerns\PageNeedsPermission;
use App\Mail\EmailTemplates;
use App\Models\User;
use Carbon\CarbonInterface;
use Filament\Pages\Page;
use Filament\Resources\Pages\Page as ResourcePage;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Routing\Route as RouteItem;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Route;
use Livewire\Features\SupportRedirects\SupportRedirects;
use Tests\TestCase;

/*
 * Who may open each screen of the panel, generated from the route list: every route of the panel is a screen with a rule
 * in App\Access\PanelPermissions (a resource's pages share its rule), or one of the few open routes below; a new route
 * with neither fails here. Each screen is asked by nobody, the admin, a role holding one permission alone (one for each
 * permission of the catalogue, with `multi_admin` on), a stopped admin, a staff account without a role and a customer.
 */

uses(RefreshDatabase::class);

beforeEach(function () {
    ensure('roles', ['code' => 'admin', 'name_ar' => 'مدير المنصة', 'is_system' => true]);
    DB::table('feature_flags')->insertOrIgnore(['key' => 'multi_admin', 'description_ar' => 'أكثر من مستخدم وأدوار لفريق الإدارة', 'is_enabled' => false]);
    $this->artisan('permissions:install')->assertSuccessful();
});

/** The routes of the panel that are no screen: open to whoever may enter (the sign-out, the session dialog's calls). */
const MATRIX_OPEN_ROUTES = ['filament.admin.auth.logout', 'filament.admin.session.keep-alive', 'filament.admin.session.status'];

/** The sign-in pages: for those not signed in. */
const MATRIX_GUEST_ROUTES = ['filament.admin.auth.login', 'filament.admin.auth.login.code'];

/** @return array<string, RouteItem> the panel's routes by name */
function matrixPanelRoutes(): array
{
    $routes = [];
    foreach (Route::getRoutes() as $route) {
        if (str_starts_with((string) $route->getName(), 'filament.admin.')) {
            $routes[$route->getName()] = $route;
        }
    }
    ksort($routes);

    return $routes;
}

/** The screen a route opens: its resource for a resource's page, the page class for a page; null for anything else. */
function matrixScreen(RouteItem $route): ?string
{
    $class = $route->getControllerClass();
    if ($class === null || ! class_exists($class)) {
        return null;
    }

    return is_subclass_of($class, ResourcePage::class) ? $class::getResource() : $class;
}

/** A row for a record page, so the page has something to open. */
function matrixRecord(string $routeName): int|string|null
{
    $resource = explode('.', $routeName)[3] ?? '';

    return match ($resource) {
        'posts' => insertPost(),
        'pages' => DB::table('pages')->insertGetId(['title' => 'صفحة', 'slug' => 'matrix-page']),
        'media-assets' => insertMedia(),
        'categories' => insertCategory('matrix-category'),
        'tags' => DB::table('tags')->insertGetId(['name_ar' => 'وسم', 'slug' => 'matrix-tag']),
        'authors' => DB::table('authors')->insertGetId(['name' => 'كاتب', 'slug' => 'matrix-author']),
        'guests' => DB::table('guests')->insertGetId(['name' => 'ضيف', 'slug' => 'matrix-guest']),
        'sections' => DB::table('sections')->orderBy('id')->value('id'),
        'characters' => DB::table('characters')->insertGetId(['name_ar' => 'شخصية', 'slug' => 'matrix-character', 'role_ar' => 'دور', 'accent_color' => '#0B5FA5']),
        'videos' => insertYoutubeVideo('matrixvid01'),
        'playlists' => DB::table('playlists')->insertGetId(['name_ar' => 'قائمة', 'slug' => 'matrix-playlist']),
        'ad-campaigns' => insertCampaignForMatrix(),
        'services' => insertService(),
        'contact-messages' => DB::table('contact_messages')->insertGetId(['name' => 'زائر', 'email' => 'visitor@example.com', 'subject' => 'سؤال', 'message' => 'نص']),
        'newsletter-issues' => DB::table('newsletter_issues')->insertGetId(['week_start' => now('Asia/Hebron')->next(CarbonInterface::SATURDAY)->toDateString(), 'subject' => 'نشرة']),
        'bot-entries' => DB::table('bot_entries')->insertGetId(['question' => 'سؤال؟', 'answer' => 'جواب']),
        'faqs' => DB::table('faqs')->insertGetId(['question' => 'سؤال؟', 'answer' => 'جواب']),
        'synonyms' => matrixSynonyms(),
        'email-templates' => matrixEmailTemplate(),
        'audit-logs' => DB::table('audit_log')->insertGetId(['action' => 'update']),
        default => null,
    };
}

function insertCampaignForMatrix(): int
{
    $organization = DB::table('organizations')->insertGetId(['name' => 'معلن', 'slug' => 'matrix-advertiser-'.DB::table('organizations')->count()]);

    return DB::table('ad_campaigns')->insertGetId([
        'advertiser_id' => DB::table('advertisers')->insertGetId(['organization_id' => $organization]),
        'name' => 'حملة', 'target_url' => 'https://example.com', 'status' => 'active',
        'starts_at' => DB::raw("now() - interval '1 day'"), 'ends_at' => DB::raw("now() + interval '1 day'"),
    ]);
}

function matrixSynonyms(): int
{
    $group = DB::table('synonym_groups')->insertGetId([]);
    DB::table('synonym_terms')->insert([['term' => 'مصرف', 'group_id' => $group], ['term' => 'بنك', 'group_id' => $group]]);

    return $group;
}

function matrixEmailTemplate(): string
{
    EmailTemplates::ensure('admin_login_code');

    return 'admin_login_code';
}

/** The address of a route, with a row for its record. */
function matrixUrl(RouteItem $route): string
{
    $parameters = in_array('record', $route->parameterNames(), true) ? ['record' => matrixRecord($route->getName())] : [];

    return route($route->getName(), $parameters, false);
}

/** A staff account whose only role holds one permission (roles count only with `multi_admin` on). */
function matrixHolderOf(string $permission): User
{
    $role = DB::table('roles')->insertGetId(['code' => 'only_'.str_replace('.', '_', $permission), 'name_ar' => 'دور '.$permission]);
    DB::table('role_permissions')->insert(['role_id' => $role, 'permission_id' => DB::table('permissions')->where('code', $permission)->value('id')]);
    $user = User::factory()->bareStaff()->create();
    DB::table('user_roles')->insert(['user_id' => $user->id, 'role_id' => $role]);

    return $user;
}

function matrixRequest(TestCase $test, RouteItem $route, string $url, ?User $user): int
{
    Access::forget();
    auth()->forgetGuards();
    // A request refused inside a Livewire page leaves Livewire's own redirector in this long-lived test application
    // (PHP-FPM starts each request afresh): Laravel's goes back before the next one.
    if (SupportRedirects::$redirectorCacheStack !== []) {
        app()->instance('redirect', SupportRedirects::$redirectorCacheStack[0]);
        SupportRedirects::$redirectorCacheStack = [];
    }
    $method = in_array('GET', $route->methods(), true) ? 'get' : 'post';
    // The session dialog's status call carries the session's token, as the panel's script sends it.
    $client = ($user ? $test->actingAs($user) : $test)->withSession(['_token' => 'matrix-token'])->withHeaders(['X-CSRF-TOKEN' => 'matrix-token']);

    return $client->{$method}($url)->getStatusCode();
}

test('every route of the panel is a screen with a rule, a sign-in page, or one of the few open routes', function () {
    $without = [];
    foreach (matrixPanelRoutes() as $name => $route) {
        $screen = matrixScreen($route);
        $known = in_array($name, MATRIX_OPEN_ROUTES, true) || in_array($name, MATRIX_GUEST_ROUTES, true)
            || ($screen !== null && array_key_exists($screen, PanelPermissions::SCREENS));
        if (! $known) {
            $without[] = $name;
        }
    }

    expect($without)->toBe([])
        ->and(count(matrixPanelRoutes()))->toBeGreaterThan(80)
        ->and(array_filter(PanelPermissions::SCREENS, fn ($p) => $p !== null && ! PermissionCatalog::exists($p)))->toBe([]);
});

test('each screen opens for exactly those its rule names, on every route it has', function (string $screen) {
    DB::table('feature_flags')->where('key', 'multi_admin')->update(['is_enabled' => true]);
    Access::forget();
    $routes = array_filter(matrixPanelRoutes(), fn (RouteItem $route, string $name) => $screen === 'open routes'
        ? in_array($name, MATRIX_OPEN_ROUTES, true)
        : ! in_array($name, MATRIX_OPEN_ROUTES, true) && matrixScreen($route) === $screen, ARRAY_FILTER_USE_BOTH);
    $rule = $screen === 'open routes' ? null : PanelPermissions::SCREENS[$screen];
    expect($routes)->not->toBe([], "{$screen} has a rule and no route");

    $who = ['nobody' => null, 'admin' => User::factory()->staff()->create()];
    foreach (array_keys(PermissionCatalog::PERMISSIONS) as $permission) {
        $who[$permission] = matrixHolderOf($permission);
    }
    $who['stopped admin'] = User::factory()->staff()->create(['is_active' => false]);
    $who['staff without a role'] = User::factory()->bareStaff()->create();
    $who['customer'] = User::factory()->create();

    $wrong = [];
    foreach ($routes as $name => $route) {
        $url = matrixUrl($route);
        $answers = array_map(fn (?User $user) => matrixRequest($this, $route, $url, $user), $who);

        foreach ($answers as $holder => $status) {
            $expected = match (true) {
                $holder === 'nobody' => 'sign-in',
                in_array($holder, ['stopped admin', 'staff without a role', 'customer'], true) => 'refused',
                $holder === 'admin', $rule === null, $rule === $holder => 'open',
                default => 'refused',
            };
            $got = match (true) {
                $holder === 'nobody' && in_array($status, [302, 401], true) => 'sign-in',
                $status === 403 => 'refused',
                $status < 400 => 'open',
                default => "status {$status}",
            };
            if ($got !== $expected) {
                $wrong[] = "{$name} / {$holder}: {$got}, wanted {$expected}";
            }
        }
    }

    expect($wrong)->toBe([]);
})->with([...array_keys(PanelPermissions::SCREENS), 'open routes']);

test('a refused account changes nothing on the way: a message opened without the permission stays unread', function () {
    DB::table('feature_flags')->where('key', 'multi_admin')->update(['is_enabled' => true]);
    Access::forget();
    $message = DB::table('contact_messages')->insertGetId(['name' => 'زائر', 'email' => 'visitor@example.com', 'subject' => 'سؤال', 'message' => 'نص']);
    $url = route('filament.admin.resources.contact-messages.view', ['record' => $message], false);

    $this->actingAs(matrixHolderOf('posts.manage'))->get($url)->assertForbidden();
    expect(DB::table('contact_messages')->where('id', $message)->value('status'))->toBe('new');
});

/** A page with no rule in PanelPermissions, that tells whether its own mount ran. */
class MatrixUnlistedPage extends Page
{
    use PageNeedsPermission;

    public static bool $mounted = false;

    protected string $view = 'filament-panels::pages.dashboard';

    public function mount(): void
    {
        self::$mounted = true;
    }
}

test('a page without a rule is closed, before its own mount runs and in the menu', function () {
    $this->actingAs(User::factory()->staff()->create());
    MatrixUnlistedPage::$mounted = false;

    Livewire::test(MatrixUnlistedPage::class)->assertForbidden();
    expect(MatrixUnlistedPage::$mounted)->toBeFalse()
        ->and(MatrixUnlistedPage::canAccess())->toBeFalse()
        ->and(PanelPermissions::allows(MatrixUnlistedPage::class))->toBeFalse();
});

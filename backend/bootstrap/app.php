<?php

use App\Console\AdEndingAlertsCommand;
use App\Console\AdminCreateCommand;
use App\Console\AdminUnlockCommand;
use App\Console\BrevoSetupCommand;
use App\Console\CheckDiskCommand;
use App\Console\CheckVideosCommand;
use App\Console\CloudflareRangesCommand;
use App\Console\CurrencyFetchCommand;
use App\Console\DemoCommand;
use App\Console\FeatureSwitchCommand;
use App\Console\InstallCharactersCommand;
use App\Console\InstallChatbotCommand;
use App\Console\InstallCitiesCommand;
use App\Console\InstallEmailTemplatesCommand;
use App\Console\InstallHomeLayoutCommand;
use App\Console\InstallPagesCommand;
use App\Console\InstallPermissionsCommand;
use App\Console\InstallServicesCommand;
use App\Console\InstallSynonymsCommand;
use App\Console\NewsletterStatsCommand;
use App\Console\NewsletterWeeklyDraftCommand;
use App\Console\PanelTurnstileCommand;
use App\Console\PruneAuditLogCommand;
use App\Console\PruneDevicesCommand;
use App\Console\PruneEmailLogCommand;
use App\Console\PruneRetainedDataCommand;
use App\Console\PublishDuePostsCommand;
use App\Console\PurgeTrashedPostsCommand;
use App\Console\RaqamInstallCommand;
use App\Console\ReconcilePaymentsCommand;
use App\Console\SearchCreateKeyCommand;
use App\Console\SearchEvaluateCommand;
use App\Console\SearchReindexCommand;
use App\Console\SearchSetupCommand;
use App\Console\SearchSyncDueCommand;
use App\Console\StatsFlushCommand;
use App\Console\StatsPruneCommand;
use App\Console\SystemWatchCommand;
use App\Console\WatchSignInFailuresCommand;
use App\Console\WeatherFetchCommand;
use App\Console\WeeklyDigestCommand;
use App\Http\Controllers\CspReportController;
use App\Http\Controllers\HealthController;
use App\Http\Middleware\QueryReport;
use App\Http\Middleware\RedisOutage;
use App\Http\Middleware\RejectMalformedText;
use App\Http\Middleware\RequireFeature;
use App\Http\Middleware\SecurityHeaders;
use App\Http\Middleware\TrustedProxies;
use App\Panel\SystemWatch;
use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;
use Illuminate\Http\Exceptions\ThrottleRequestsException;
use Illuminate\Http\Middleware\TrustProxies;
use Illuminate\Routing\Middleware\SubstituteBindings;
use Illuminate\Routing\Middleware\ThrottleRequests;
use Illuminate\Routing\Middleware\ValidateSignature;
use Illuminate\Support\Facades\Route;
use Illuminate\Validation\ValidationException;
use Sentry\Laravel\Integration;
use Symfony\Component\HttpKernel\Exception\NotFoundHttpException;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        api: __DIR__.'/../routes/api.php',
        apiPrefix: 'api/v1',
        commands: __DIR__.'/../routes/console.php',
        // `/up` for the monitor outside the server (its token only): every part of the platform (QA-6). `/livez` for the
        // container's health check: PHP answers, nothing more. Both outside the web group: no session, which lives in
        // Redis, one of the parts `/up` looks at.
        then: function () {
            Route::get('/up', HealthController::class);
            Route::get('/livez', [HealthController::class, 'live']);
            // What the panel's content security policy blocked, from the browser (PanelContentPolicy). No session either.
            Route::post('/csp-report', CspReportController::class)->middleware('throttle:csp-report');
        },
    )
    ->withCommands([AdminCreateCommand::class, AdminUnlockCommand::class, PruneDevicesCommand::class, PublishDuePostsCommand::class, PurgeTrashedPostsCommand::class, InstallPagesCommand::class, CheckVideosCommand::class, InstallCharactersCommand::class,
        SearchSetupCommand::class, SearchReindexCommand::class, SearchSyncDueCommand::class, SearchCreateKeyCommand::class, InstallSynonymsCommand::class, SearchEvaluateCommand::class,
        CurrencyFetchCommand::class, WeatherFetchCommand::class, InstallCitiesCommand::class, InstallServicesCommand::class,
        InstallEmailTemplatesCommand::class, PruneEmailLogCommand::class, AdEndingAlertsCommand::class, CheckDiskCommand::class, WeeklyDigestCommand::class,
        NewsletterWeeklyDraftCommand::class, NewsletterStatsCommand::class, BrevoSetupCommand::class, InstallChatbotCommand::class,
        PruneRetainedDataCommand::class, StatsFlushCommand::class, StatsPruneCommand::class, PruneAuditLogCommand::class, InstallHomeLayoutCommand::class, InstallPermissionsCommand::class])
    ->withMiddleware(function (Middleware $middleware): void {
        // `php artisan down` must not make the container look dead: it would be restarted in the middle of the work.
        $middleware->preventRequestsDuringMaintenance(except: ['livez']);
        // Who the visitor is: only the local reverse proxy and Cloudflare's ranges may say, never `*` (24.2).
        $middleware->replace(TrustProxies::class, TrustedProxies::class);
        // Redis not answering: the API's reads go on from the database, the rest answers 503 (QA-6).
        $middleware->prepend(RedisOutage::class);
        // The QA environment's query count (off unless QUERY_REPORT is set; production refuses it). First, so it counts all.
        $middleware->prepend(QueryReport::class);
        // The security headers on every answer, those made before the application's own code too (a body larger than PHP
        // takes, the maintenance page, Redis down): the outermost middleware (QA-8).
        $middleware->prepend(SecurityHeaders::class);
        // Text that is not UTF-8 is refused before anything reads it (phase 10b security review).
        $middleware->api(prepend: [RejectMalformedText::class]);
        $middleware->alias(['feature' => RequireFeature::class]);
        // A switched-off system answers 404 before a request limit counts the request.
        $middleware->prependToPriorityList(ThrottleRequests::class, RequireFeature::class);
        // A signed link is checked before its record is looked up, so a made-up link answers 403 whether the record exists
        // or not (a draft's preview answered 404 or 403 and told which ids exist: QA-8).
        $middleware->prependToPriorityList(SubstituteBindings::class, ValidateSignature::class);
    })
    // Online payment (decision 16, switched off).
    ->withCommands([ReconcilePaymentsCommand::class])
    // The switches only the server turns on (phase 10 review N1).
    ->withCommands([FeatureSwitchCommand::class])
    // Cloudflare's address ranges (24.2): a weekly check that alerts, and the rewrite for a pull request.
    ->withCommands([CloudflareRangesCommand::class])
    // Many failed sign-ins in an hour alert the admins (24.15).
    ->withCommands([WatchSignInFailuresCommand::class])
    ->withCommands([PanelTurnstileCommand::class])
    // The scheduler's beat and the queue's watch (QA-6).
    ->withCommands([SystemWatchCommand::class])
    // Every install step in order, safe to repeat (phase 10b freeze).
    ->withCommands([RaqamInstallCommand::class])
    // Made-up content for building the website against; refuses to run in production.
    ->withCommands([DemoCommand::class])
    // Every listener is registered by hand in AppServiceProvider. With discovery on as well, a class in app/Listeners ran
    // twice for each event (two webhooks for every post change).
    ->withEvents(discover: false)
    ->withExceptions(function (Exceptions $exceptions): void {
        // Unhandled errors to Sentry (config/sentry.php): only with an EU DSN, cleaned by App\Support\ErrorReports.
        Integration::handles($exceptions);
        // The API always answers in the same JSON shape, whatever went wrong.
        $exceptions->shouldRenderJsonWhen(fn ($request, $e) => $request->is('api/*') || $request->expectsJson());
        $exceptions->render(function (ValidationException $e, $request) {
            return $request->is('api/*') ? response()->json(['error' => ['code' => 'invalid', 'message' => 'أحد المعطيات غير صحيح.', 'details' => $e->errors()]], 422) : null;
        });
        $exceptions->render(function (NotFoundHttpException $e, $request) {
            return $request->is('api/*') ? response()->json(['error' => ['code' => 'not_found', 'message' => 'غير موجود.']], 404) : null;
        });
        // Redis stopping halfway through a request (RedisOutage looks before it starts): 503 and the admins told, never a 500.
        $exceptions->render(function (RedisException $e, $request) {
            defer(fn () => SystemWatch::redisDown())->always();

            return $request->is('api/*') ? RedisOutage::unavailable() : response()->view('errors.503', [], 503);
        });
        $exceptions->render(function (ThrottleRequestsException $e, $request) {
            return $request->is('api/*') ? response()->json(['error' => ['code' => 'too_many_requests', 'message' => 'طلبات كثيرة، حاول بعد قليل.']], 429, $e->getHeaders()) : null;
        });
    })->create();

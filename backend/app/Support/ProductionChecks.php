<?php

namespace App\Support;

use App\Seo\IndexNow;
use RuntimeException;

/**
 * What must be true before the application serves anything in production. A failed check stops the
 * boot: a debug page, a mail "log" that swallows sign-in codes, a session cookie sent over plain HTTP
 * or a missing secret are not things to discover later. Messages name the setting, never its value.
 */
final class ProductionChecks
{
    /** Console commands that run while the image is built, before any secret exists. */
    private const BUILD_COMMANDS = [
        'package:discover', 'config:cache', 'config:clear', 'route:cache', 'view:cache', 'event:cache',
        'optimize', 'optimize:clear', 'key:generate', 'storage:link', 'filament:assets', 'about', 'list', 'help', 'env',
    ];

    /**
     * Secrets only web requests use: sign-in codes, the site's token, Turnstile, the health page, Brevo's webhook. The
     * worker, the scheduler and the deploy's migrations run without them (deploy/compose.yaml), so they are required only
     * where requests are served; a value that is set is still checked everywhere.
     */
    public const REQUEST_ONLY = ['ADMIN_CODE_KEY', 'API_SITE_TOKEN', 'HEALTH_TOKEN', 'TURNSTILE_SECRET_KEY', 'TURNSTILE_PANEL_SECRET', 'BREVO_WEBHOOK_TOKEN'];

    /** @return list<string> */
    public static function failures(bool $servesRequests = true): array
    {
        $failures = [];

        if (config('app.debug')) {
            $failures[] = 'APP_DEBUG must be false.';
        }

        if (in_array(config('mail.default'), ['log', 'array'], true)) {
            $failures[] = 'MAIL_MAILER must deliver real mail: "'.config('mail.default').'" would swallow the sign-in codes.';
        }

        if (config('session.secure') !== true) {
            $failures[] = 'The session cookie must be Secure (SESSION_SECURE_COOKIE=true).';
        }
        if (config('session.http_only') !== true) {
            $failures[] = 'The session cookie must be HttpOnly (SESSION_HTTP_ONLY=true).';
        }
        if (config('session.same_site') !== 'strict') {
            $failures[] = 'The session cookie must be SameSite=Strict (SESSION_SAME_SITE=strict).';
        }
        if (! str_starts_with((string) config('session.cookie'), '__Host-') || config('session.path') !== '/' || config('session.domain')) {
            $failures[] = 'The session cookie must use the __Host- prefix, path "/" and no domain.';
        }
        if ((int) config('session.lifetime') > (int) config('raqam.auth.idle_minutes')) {
            $failures[] = 'SESSION_LIFETIME must not exceed the '.config('raqam.auth.idle_minutes').'-minute idle limit.';
        }

        if (filled(config('raqam.auth.idle_seconds')) || (int) config('raqam.auth.warn_seconds') !== 120) {
            $failures[] = 'ADMIN_IDLE_SECONDS and ADMIN_WARN_SECONDS are for browser tests only and must not be set.';
        }

        if (filled(config('raqam.youtube.api_base')) || filled(config('raqam.youtube.image_base'))) {
            $failures[] = 'YOUTUBE_API_BASE and YOUTUBE_IMAGE_BASE are for browser tests only and must not be set.';
        }

        if (filled(config('raqam.weather.api_base'))) {
            $failures[] = 'OPENWEATHER_API_BASE is for browser tests only and must not be set.';
        }

        if (filled(config('raqam.currency.boi_base'))) {
            $failures[] = 'CURRENCY_BOI_BASE is for browser tests only and must not be set.';
        }

        if (filled(config('raqam.newsletter.brevo.api_base'))) {
            $failures[] = 'BREVO_API_BASE is for browser tests only and must not be set.';
        }
        // Brevo is optional (empty key = no connection); once it is on, everything it needs must be there.
        if (filled(config('raqam.newsletter.brevo.key'))) {
            if (! ctype_digit((string) config('raqam.newsletter.brevo.list_id'))) {
                $failures[] = 'BREVO_LIST_ID must be the number of the Brevo list.';
            }
            $token = (string) config('raqam.newsletter.brevo.webhook_token');
            if (($servesRequests || $token !== '') && strlen($token) < 32) {
                $failures[] = 'BREVO_WEBHOOK_TOKEN must be set (at least 32 characters).';
            }
        }
        // Every address the back end writes starts with it (AppServiceProvider::pinUrls).
        if (! str_starts_with((string) config('app.url'), 'https://')) {
            $failures[] = 'APP_URL must be the https:// address of the back end.';
        }
        if (! str_starts_with((string) config('raqam.site_url'), 'https://')) {
            $failures[] = 'SITE_URL must be the https:// address of the website.';
        }

        // Decision 24.6: the hashing driver lives in config/hashing.php, but HASH_DRIVER could still override it.
        if (config('hashing.driver') !== 'argon2id') {
            $failures[] = 'HASH_DRIVER must be argon2id (passwords are hashed with Argon2id).';
        }

        if (filled(config('raqam.indexnow.endpoint_override'))) {
            $failures[] = 'INDEXNOW_ENDPOINT is for browser tests only and must not be set.';
        }
        // IndexNow is optional (empty key = nothing is sent); a key that is set must be one the engines accept.
        if (filled(config('raqam.indexnow.key')) && preg_match(IndexNow::KEY_PATTERN, (string) config('raqam.indexnow.key')) !== 1) {
            $failures[] = 'INDEXNOW_KEY must be 8 to 128 letters, digits or dashes.';
        }

        if (config('raqam.qa.query_report') || filled(config('raqam.qa.query_log'))) {
            $failures[] = 'QUERY_REPORT and QUERY_REPORT_LOG are for the QA environment only and must not be set.';
        }

        if (filled(config('raqam.turnstile.verify_url'))) {
            $failures[] = 'TURNSTILE_VERIFY_URL is for browser tests only and must not be set.';
        }

        // The panel's sign-in has its own Turnstile widget (24.10, decision A), unless the break-glass switch is set; the
        // admins are then alerted every day (auth:panel-turnstile), so it is not refused here.
        if (! Turnstile::panelSwitchedOff()) {
            foreach (['TURNSTILE_PANEL_SITE_KEY' => 'site_key', 'TURNSTILE_PANEL_SECRET' => 'secret', 'TURNSTILE_PANEL_HOSTNAMES' => 'hostnames'] as $name => $key) {
                if (blank(config("raqam.turnstile.panel.{$key}")) && ($servesRequests || ! in_array($name, self::REQUEST_ONLY, true))) {
                    $failures[] = "{$name} is not set (or set TURNSTILE_PANEL_OFF=1 on purpose).";
                }
            }
        }
        if (filled(config('raqam.turnstile.panel.secret')) && config('raqam.turnstile.panel.secret') === config('raqam.turnstile.secret')) {
            $failures[] = 'TURNSTILE_PANEL_SECRET must be the secret of the panel\'s own widget, not the site\'s.';
        }
        // Cloudflare's published test keys pass (or fail) every visitor: never in production.
        foreach (['TURNSTILE_SECRET_KEY' => 'raqam.turnstile.secret', 'TURNSTILE_PANEL_SITE_KEY' => 'raqam.turnstile.panel.site_key', 'TURNSTILE_PANEL_SECRET' => 'raqam.turnstile.panel.secret'] as $name => $setting) {
            if (Turnstile::isTestKey((string) config($setting))) {
                $failures[] = "{$name} is one of Cloudflare's test keys.";
            }
        }

        // Search must run on the engine in production; PostgreSQL is only the fallback for when it is down (10.11).
        if (blank(config('raqam.search.key')) || preg_match('/^[a-z0-9_]{2,40}$/', (string) config('raqam.search.prefix')) !== 1) {
            $failures[] = 'MEILISEARCH_KEY (a scoped key from search:create-key) and MEILISEARCH_PREFIX must be set.';
        }

        // Secrets that guard the forms, the sign-in codes and the visitor HMACs must not be guessable (security review).
        foreach (['API_SITE_TOKEN' => 'raqam.api.site_token', 'ADMIN_CODE_KEY' => 'raqam.auth.code_key', 'TRACKING_HASH_KEY' => 'raqam.tracking_key', 'HEALTH_TOKEN' => 'raqam.health.token'] as $name => $setting) {
            if (filled(config($setting)) && strlen((string) config($setting)) < 32) {
                $failures[] = "{$name} must be at least 32 characters.";
            }
        }

        foreach ([
            'APP_KEY' => 'app.key',
            'ADMIN_CODE_KEY' => 'raqam.auth.code_key',
            'TRACKING_HASH_KEY' => 'raqam.tracking_key',
            'ADMIN_PATH' => 'raqam.admin_path',
            // The public forms are checked with Turnstile (24.10) and reach us only from the site's server (its token).
            'TURNSTILE_SECRET_KEY' => 'raqam.turnstile.secret',
            // A token solved on another site that uses the same widget key would pass without our hostnames (review F1).
            'TURNSTILE_HOSTNAMES' => 'raqam.turnstile.hostnames',
            'API_SITE_TOKEN' => 'raqam.api.site_token',
            // Without it nobody outside can read `/up`: the platform would stop unseen.
            'HEALTH_TOKEN' => 'raqam.health.token',
        ] as $name => $setting) {
            if (blank(config($setting)) && ($servesRequests || ! in_array($name, self::REQUEST_ONLY, true))) {
                $failures[] = "{$name} is not set.";
            }
        }

        // Who may name the visitor (24.2): never `*` or a range wider than a local network; Cloudflare's ranges present.
        array_push($failures, ...ProxyAddresses::settingProblems());

        // Error reports go to Sentry's EU region only (launch preparation): a DSN elsewhere is refused, not ignored quietly.
        $sentry = (string) config('raqam.sentry.dsn');
        if ($sentry !== '' && ! ErrorReports::isEu($sentry)) {
            $failures[] = 'SENTRY_DSN must be an https DSN in Sentry\'s EU region (*'.ErrorReports::EU_HOST.').';
        }

        return $failures;
    }

    public static function enforce(bool $servesRequests = true): void
    {
        if ($failures = self::failures($servesRequests)) {
            throw new RuntimeException("Refusing to start in production:\n - ".implode("\n - ", $failures));
        }
    }

    /**
     * Web requests, queue workers and the scheduler are checked; build-time console commands are not. A console command
     * (a worker, the scheduler, raqam:install) serves no request: the secrets only requests use are not asked of it.
     */
    public static function appliesTo(bool $console, ?string $command): bool
    {
        return ! $console || ! in_array($command, self::BUILD_COMMANDS, true);
    }
}

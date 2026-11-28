<?php

namespace App\Support;

use Illuminate\Support\Facades\Http;
use Illuminate\Support\Str;

/**
 * Cloudflare Turnstile, checked by our server (24.10): the browser's token is sent to siteverify with our secret and the
 * visitor's address, and passes only when Cloudflare says so for this form (the action) on one of our hosts. Any failure
 * to ask Cloudflare refuses the form (fails closed). Without a secret the check is skipped; production refuses to start
 * without one (ProductionChecks), so that is local development only.
 *
 * Two widgets, each with its own keys and hosts: the site's public forms, and the panel's sign-in (decision A). The panel's
 * can be switched off on purpose (TURNSTILE_PANEL_OFF, break glass): the admins hear about it every day while it is.
 */
final class Turnstile
{
    public const VERIFY_URL = 'https://challenges.cloudflare.com/turnstile/v0/siteverify';

    /** The origin of Cloudflare's widget script and frame, allowed on the sign-in page only (PanelContentPolicy). */
    public const ORIGIN = 'https://challenges.cloudflare.com';

    public const SCRIPT = self::ORIGIN.'/turnstile/v0/api.js?render=explicit';

    /** The panel's sign-in form, as the widget names it and siteverify must answer it. */
    public const PANEL_ACTION = 'admin-login';

    public static function enabled(): bool
    {
        return filled(config('raqam.turnstile.secret'));
    }

    /** The sign-in asks for the challenge: keys set and the break-glass switch not set. */
    public static function panelOn(): bool
    {
        return ! self::panelSwitchedOff() && filled(config('raqam.turnstile.panel.secret')) && filled(config('raqam.turnstile.panel.site_key'));
    }

    public static function panelSwitchedOff(): bool
    {
        return (bool) config('raqam.turnstile.panel.off');
    }

    public static function panelSiteKey(): string
    {
        return (string) config('raqam.turnstile.panel.site_key');
    }

    /** One of Cloudflare's published test keys (1x…, 2x…, 3x… followed by zeros): they answer the same for everyone. */
    public static function isTestKey(string $key): bool
    {
        return preg_match('/^[123]x0{20,}[A-Z]{2}$/', $key) === 1;
    }

    public static function passes(?string $token, ?string $ip, string $action): bool
    {
        if (! self::enabled()) {
            return true;
        }

        return self::verify((string) config('raqam.turnstile.secret'), (string) config('raqam.turnstile.hostnames'), $token, $ip, $action);
    }

    /** The sign-in's challenge; true when it is not asked for (see panelOn). */
    public static function panelPasses(?string $token, ?string $ip): bool
    {
        if (! self::panelOn()) {
            return true;
        }

        return self::verify((string) config('raqam.turnstile.panel.secret'), (string) config('raqam.turnstile.panel.hostnames'), $token, $ip, self::PANEL_ACTION);
    }

    private static function verify(#[\SensitiveParameter] string $secret, string $hostnames, ?string $token, ?string $ip, string $action): bool
    {
        if (! is_string($token) || $token === '' || strlen($token) > 2048) {
            return false;
        }

        try {
            $answer = Http::asForm()->timeout(5)->withoutRedirecting()->post(config('raqam.turnstile.verify_url') ?: self::VERIFY_URL, array_filter([
                'secret' => $secret,
                'response' => $token,
                'remoteip' => $ip,
                'idempotency_key' => (string) Str::uuid(),
            ]));
        } catch (\Throwable) {
            return false;
        }
        if (! $answer->successful() || $answer->json('success') !== true) {
            return false;
        }
        if ($answer->json('action') !== $action) {
            return false;   // a token solved for another form
        }
        $hosts = array_filter(array_map('trim', explode(',', $hostnames)));

        return $hosts === [] || in_array($answer->json('hostname'), $hosts, true);
    }
}

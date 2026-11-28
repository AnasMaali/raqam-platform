<?php

namespace App\Console;

use App\Audit\AuditLogger;
use App\Mail\TemplatedEmail;
use App\Panel\AdminAlerts;
use App\Support\Turnstile;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Log;

/**
 * The break-glass switch of the panel's Turnstile (TURNSTILE_PANEL_OFF, 24.10), looked at every hour: while it is set, the
 * admins get the bell and an e-mail once a day; when it is set or taken off, the audit log says so (the first run that
 * sees the change; the last state seen is kept in the cache). It never changes the setting.
 */
class PanelTurnstileCommand extends Command
{
    public const STATE_KEY = 'panel-turnstile:state';

    /** Once a day: an hourly run whose last alert is 23 hours old raises the next one. */
    public const ALERT_WINDOW_MINUTES = 23 * 60;

    protected $signature = 'auth:panel-turnstile';

    protected $description = 'Alert the admins every day while the panel sign-in\'s Turnstile is switched off';

    public function handle(): int
    {
        $state = Turnstile::panelSwitchedOff() ? 'off' : 'on';
        $before = Cache::get(self::STATE_KEY);

        if ($before !== $state && ($before !== null || $state === 'off')) {
            AuditLogger::record('settings', null, null, ['panel_turnstile' => [$before, $state]]);
        }
        Cache::forever(self::STATE_KEY, $state);

        if ($state === 'on') {
            $this->info('The panel sign-in asks for Turnstile.');

            return self::SUCCESS;
        }

        Log::warning('The panel sign-in\'s Turnstile is switched off (TURNSTILE_PANEL_OFF).');
        $this->warn('The panel sign-in\'s Turnstile is switched off (TURNSTILE_PANEL_OFF).');
        AdminAlerts::raise('security', 'panel-turnstile-off', 'حماية Turnstile على دخول اللوحة مطفأة',
            'الإعداد TURNSTILE_PANEL_OFF مفعّل: الدخول إلى اللوحة يعمل بدون التحقق. أعده كما كان حين تنتهي الحاجة إليه.', null,
            fn () => new TemplatedEmail('admin_panel_turnstile_off'), self::ALERT_WINDOW_MINUTES);

        return self::SUCCESS;
    }
}

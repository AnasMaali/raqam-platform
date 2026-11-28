<?php

namespace App\Filament\Pages\Auth;

use App\Auth\AdminSignIn;
use App\Auth\ChallengeFailed;
use App\Http\PanelContentPolicy;
use App\Support\Turnstile;
use Filament\Auth\Http\Responses\Contracts\LoginResponse;
use Filament\Auth\Pages\Login;
use Filament\Facades\Filament;
use Filament\Forms\Components\TextInput;
use Filament\Notifications\Notification;
use Filament\Schemas\Components\Component;
use Filament\Schemas\Components\View;
use Filament\Schemas\Schema;
use Illuminate\Contracts\Support\Htmlable;

/**
 * Step 1 of the admin sign-in: e-mail, password and the Turnstile challenge (24.10). Whatever the answer, the visitor
 * moves on to the code page with the same message (see AdminSignIn); only a failed challenge keeps them here.
 */
class AdminLogin extends Login
{
    public const PASSWORD_MAX_LENGTH = 128;

    /** The token Cloudflare's widget gives the browser; single use, so it is dropped after every try. */
    public ?string $turnstile = null;

    public function mount(): void
    {
        parent::mount();

        // Cloudflare's widget is allowed on this page only; the rest of the panel keeps frame-src 'none'.
        if (Turnstile::panelOn()) {
            request()->attributes->set(PanelContentPolicy::WITH_TURNSTILE, true);
        }

        if (request()->boolean('expired')) {
            Notification::make()->warning()->title('انتهت الجلسة، سجّل الدخول من جديد.')->send();
        }
    }

    public function authenticate(): ?LoginResponse
    {
        $data = $this->form->getState();
        $challenge = $this->turnstile;
        $this->turnstile = null;

        try {
            $wait = app(AdminSignIn::class)->begin($data['email'], $data['password'], $challenge);
        } catch (ChallengeFailed) {
            $this->dispatch('raqam-turnstile-reset');
            Notification::make()->danger()->title('تعذّر التحقق، حاول مرة ثانية.')->send();

            return null;
        }

        if ($wait !== null) {
            $this->dispatch('raqam-turnstile-reset');
            Notification::make()->danger()->title('محاولات كثيرة، حاول بعد '.ceil($wait / 60).' دقيقة.')->send();

            return null;
        }

        $this->redirect(route(Filament::getCurrentOrDefaultPanel()->generateRouteName('auth.login.code')), navigate: false);

        return null;
    }

    public function form(Schema $schema): Schema
    {
        return $schema->components(array_values(array_filter([
            $this->getEmailFormComponent(),
            $this->getPasswordFormComponent(),
            Turnstile::panelOn() ? View::make('filament.auth.turnstile')->viewData([
                'siteKey' => Turnstile::panelSiteKey(), 'action' => Turnstile::PANEL_ACTION, 'script' => Turnstile::SCRIPT,
            ]) : null,
        ])));
    }

    protected function getPasswordFormComponent(): Component
    {
        return parent::getPasswordFormComponent()
            ->maxLength(self::PASSWORD_MAX_LENGTH)
            ->validationMessages(['max' => 'كلمة المرور أطول من المسموح.']);
    }

    protected function getEmailFormComponent(): Component
    {
        return TextInput::make('email')
            ->label('البريد الإلكتروني')
            ->email()
            ->required()
            ->maxLength(254)
            ->autocomplete('username')
            ->autofocus();
    }

    /** The two steps, said before the first one, so the editor expects the code; nothing about any account. */
    public function getSubheading(): string|Htmlable|null
    {
        return 'بعد كلمة المرور يصلك رمز على بريدك الإلكتروني.';
    }
}

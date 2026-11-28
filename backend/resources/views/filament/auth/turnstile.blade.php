{{--
    Cloudflare Turnstile on the panel's sign-in (24.10): the widget gives the browser a token, the page keeps it in
    $wire.turnstile, and the server asks siteverify (AdminSignIn::begin). A token works once, so after every try the server
    asks for a new one (the raqam-turnstile-reset event). wire:ignore keeps Livewire from redrawing Cloudflare's frame.
--}}
<div
    wire:ignore
    class="raqam-turnstile"
    data-sitekey="{{ $siteKey }}"
    data-action="{{ $action }}"
    x-data
    x-init="
        const box = $el;
        const start = () => {
            const id = window.turnstile.render(box, {
                sitekey: box.dataset.sitekey,
                action: box.dataset.action,
                language: 'ar',
                size: 'flexible',
                callback: (token) => { $wire.turnstile = token },
                'expired-callback': () => { $wire.turnstile = null },
                'error-callback': () => { $wire.turnstile = null },
            });
            window.addEventListener('raqam-turnstile-reset', () => { $wire.turnstile = null; window.turnstile.reset(id) });
        };
        if (window.turnstile) { start() } else { document.querySelector('script[data-raqam-turnstile]').addEventListener('load', start, { once: true }) }
    "
    style="min-height: 65px"
></div>
<script src="{{ $script }}" async defer data-raqam-turnstile></script>

import { test, expect, panel } from '../support/fixtures';
import { ADMIN_EMAIL } from '../support/app';
import { CLOUDFLARE_TEST_TOKEN } from '../support/outside';

/*
 * Turnstile on the panel's sign-in (24.10), in a real browser with Cloudflare's real widget and its published test site
 * keys: "always passes" gives the dummy token, "always blocks" gives none. Our server asks the stand-in siteverify
 * (Cloudflare's own would answer the test token with no action, which our check refuses). The page's content security
 * policy is enforced, so the fixture fails the test if it blocked the widget.
 */
const PASS_SITE_KEY = '1x00000000000000000000AA';
const BLOCK_SITE_KEY = '2x00000000000000000000AB';

const panelWidget = (siteKey: string) => ({
    env: { TURNSTILE_PANEL_SITE_KEY: siteKey, TURNSTILE_PANEL_SECRET: 'e2e-panel-turnstile-secret', TURNSTILE_PANEL_HOSTNAMES: 'raqam.test' },
});

for (const width of [375, 1440]) {
    test.describe(`panel sign-in with Turnstile at ${width}px`, () => {
        test.use({ viewport: { width, height: 900 } });

        test.describe('a visitor the widget lets through', () => {
            test.use({ appOptions: panelWidget(PASS_SITE_KEY) });

            test('moves on to the code page; our server asked siteverify with the widget\'s token', async ({ page, app, outside, adminPassword }) => {
                await page.goto(app.url + panel('/login'));
                // Cloudflare draws its frame in a closed shadow root; the field it writes the token into is in the page.
                await expect(page.locator('.raqam-turnstile input[name="cf-turnstile-response"]')).toHaveValue(CLOUDFLARE_TEST_TOKEN, { timeout: 20_000 });
                const box = await page.locator('.raqam-turnstile').boundingBox();
                expect(box!.width).toBeLessThanOrEqual(width);

                await page.getByLabel('البريد الإلكتروني').fill(ADMIN_EMAIL);
                await page.locator('input[id="form.password"]').fill(adminPassword);
                // The widget solves itself with the test key; its token reaches the page before the form is sent.
                await expect.poll(() => page.evaluate(() => (window as unknown as { Livewire: { all(): { $wire: { turnstile?: string } }[] } })
                    .Livewire.all().some((c) => c.$wire.turnstile)), { timeout: 20_000 }).toBe(true);
                await page.getByRole('button', { name: 'تسجيل الدخول' }).click();

                await page.waitForURL(/login\/code/);
                expect(await app.lastCode()).toMatch(/^\d{6}$/);
                const asked = outside.requests.filter((r) => r.path === '/turnstile/siteverify').map((r) => new URLSearchParams(r.body));
                expect(asked).toHaveLength(1);
                expect(asked[0].get('response')).toBe(CLOUDFLARE_TEST_TOKEN);
                expect(asked[0].get('secret')).toBe('e2e-panel-turnstile-secret');
            });
        });

        test.describe('a visitor the widget blocks', () => {
            test.use({ appOptions: panelWidget(BLOCK_SITE_KEY) });

            test('stays on the page with a general message, recorded as a Turnstile refusal, and no code is sent', async ({ page, app, adminPassword }) => {
                await page.goto(app.url + panel('/login'));
                await expect(page.locator('.raqam-turnstile input[name="cf-turnstile-response"]')).toBeAttached({ timeout: 20_000 });
                await page.waitForTimeout(3000);   // the blocking test key never gives a token
                await expect(page.locator('.raqam-turnstile input[name="cf-turnstile-response"]')).toHaveValue('');

                await page.getByLabel('البريد الإلكتروني').fill(ADMIN_EMAIL);
                await page.locator('input[id="form.password"]').fill(adminPassword);
                await page.getByRole('button', { name: 'تسجيل الدخول' }).click();

                await expect(page.getByText('تعذّر التحقق، حاول مرة ثانية.')).toBeVisible();
                await expect(page).toHaveURL(/\/login$/);
                expect(app.sql("SELECT string_agg(failure_reason, ',') FROM login_attempts")).toBe('turnstile');
                await page.waitForTimeout(1000);
                expect(app.codesSent()).toBe(0);
            });
        });
    });
}

test.describe('the rest of the panel', () => {
    test.use({ appOptions: panelWidget(PASS_SITE_KEY) });

    test('keeps frame-src none: only the sign-in page allows Cloudflare', async ({ page, app }) => {
        const login = await page.request.get(app.url + panel('/login'));
        expect(login.headers()['content-security-policy']).toContain('frame-src https://challenges.cloudflare.com');
        const code = await page.request.get(app.url + panel('/login/code'), { maxRedirects: 0 });
        expect(code.headers()['content-security-policy']).toContain("frame-src 'none'");
        expect(code.headers()['content-security-policy']).not.toContain('challenges.cloudflare.com');
    });
});

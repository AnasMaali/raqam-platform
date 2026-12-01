import type { Page } from '@playwright/test';
import { test, expect, panel, signIn } from '../support/fixtures';
import { createPost, fillRequired, uploadImage } from '../support/panel';
import { PERSON_AGENT } from '../support/ads';

/*
 * The last day of a month, late in the evening (22:30 UTC): in Palestine it is already the first of the next month. A
 * date picker opens on its browser's own month, so a browser on UTC showed the old month and the first of the new one
 * was not there to click: the three tests that pick a time just ahead (an ad campaign's start, a manual rate's end,
 * scheduling an item) failed on CI for two hours at the end of every month. The browser tests now run in Palestine time,
 * as an editor's browser does (playwright.config.ts, timezoneId). Here each of those pickers is opened with the
 * browser's clock pinned at that moment, and must offer Palestine's day.
 *
 * Only the browser's clock is pinned: the server and the database keep the real time, and the full tests wait for real
 * minutes to pass, so they cannot run at a pinned moment. What failed was the picker's first step, and that is what runs
 * here, on the same three screens.
 */

/** 22:30 UTC on the last day of this month (UTC). */
function monthEnd(): Date {
    const now = new Date();
    return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() + 1, 0, 22, 30));
}

/** The day in Palestine at that moment: YYYY-MM-DD (the first of the next month). */
const hebronDay = (moment: Date) =>
    new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Hebron', year: 'numeric', month: '2-digit', day: '2-digit' }).format(moment);

/** Opens the picker of a field and checks Palestine's day is there to click, then clicks it. */
async function pickHebronDay(page: Page, field: string, picker: string, day: string) {
    await page.locator(field).first().click();
    const cell = page.locator(picker).locator(`[data-date="${day}"]`);
    await expect(cell, `the picker offers ${day}`).toBeVisible();
    await cell.click();
}

test.describe('at 22:30 UTC on the last day of a month (already the first in Palestine)', () => {
    test.use({ userAgent: PERSON_AGENT });

    test('scheduling an item: the picker offers Palestine\'s day', async ({ page, app }) => {
        const moment = monthEnd();
        expect(hebronDay(moment).endsWith('-01')).toBe(true);
        await signIn(page, app, process.env.E2E_ADMIN_PASSWORD!);
        await uploadImage(page, 'cover.png', 'صورة رئيسية');
        const id = await createPost(page, 'خبر', 'خبر آخر الشهر');
        await fillRequired(page);

        await page.clock.setFixedTime(moment);
        await page.goto(panel(`/posts/${id}/edit`));
        await page.getByRole('button', { name: 'جدولة…' }).click();
        const dialog = page.locator('.fi-modal-window:visible');
        await pickHebronDay(page, '.fi-modal-window:visible input[id$=".at"]', '.fi-modal-window:visible [id$=".at-panel"]', hebronDay(moment));
        await expect(dialog.locator('input[id$=".at"]')).toHaveValue(new RegExp(`^${hebronDay(moment)}`));
    });

    test('an ad campaign\'s start: the picker offers Palestine\'s day', async ({ page, app }) => {
        const moment = monthEnd();
        await signIn(page, app, process.env.E2E_ADMIN_PASSWORD!);

        await page.clock.setFixedTime(moment);
        await page.goto(panel('/ad-campaigns/create'));
        await pickHebronDay(page, '[id="form.starts_at"]', '[id="form.starts_at-panel"]', hebronDay(moment));
        await expect(page.locator('[id="form.starts_at"]').first()).toHaveValue(new RegExp(`^${hebronDay(moment)}`));
    });

    test('a manual rate\'s end: the picker offers Palestine\'s day', async ({ page, app }) => {
        const moment = monthEnd();
        await app.artisanAsync(['currency:fetch']);
        await signIn(page, app, process.env.E2E_ADMIN_PASSWORD!);

        await page.clock.setFixedTime(moment);
        await page.goto(panel('/currencies'));
        await page.locator('tr').filter({ hasText: 'دولار أمريكي' }).first().getByRole('button', { name: 'سعر يدوي' }).click();
        const until = '.fi-modal-window:visible [id="mountedActionSchema0.until"]';
        await pickHebronDay(page, until, '[id="mountedActionSchema0.until-panel"]', hebronDay(moment));
        await expect(page.locator(until).first()).toHaveValue(new RegExp(`^${hebronDay(moment)}`));
    });
});

/*
 * On purpose, a browser in another time zone (Los Angeles, ten hours behind): the panel's dates still follow
 * Asia/Hebron. A time typed in the picker is Palestine time, it is stored as Palestine time, and the list shows it as
 * Palestine time, whatever the browser's own clock says.
 */
test.describe('a browser in another time zone', () => {
    test.use({ timezoneId: 'America/Los_Angeles' });

    test('the time typed is stored and shown as Palestine time', async ({ page, app }) => {
        await signIn(page, app, process.env.E2E_ADMIN_PASSWORD!);
        expect(await page.evaluate(() => Intl.DateTimeFormat().resolvedOptions().timeZone)).toBe('America/Los_Angeles');
        await uploadImage(page, 'cover.png', 'صورة رئيسية');
        const id = await createPost(page, 'خبر', 'خبر من متصفح بعيد');
        await fillRequired(page);

        // Three days ahead in Palestine, at 10:00: chosen on the picker by its month and year, then its day.
        const ahead = new Date(Date.now() + 3 * 86_400_000);
        const [year, month, day] = hebronDay(ahead).split('-');
        await page.getByRole('button', { name: 'جدولة…' }).click();
        const dialog = page.locator('.fi-modal-window:visible');
        await dialog.locator('input[id$=".at"]').click();
        const picker = dialog.locator('[id$=".at-panel"]');
        await picker.locator('select').first().selectOption(String(Number(month) - 1));
        await picker.locator('input[type="number"]').first().fill(year);
        await picker.locator(`[data-date="${year}-${month}-${day}"]`).click();
        await picker.getByLabel('الساعة').fill('10');
        await picker.getByLabel('الدقيقة').fill('0');
        await picker.getByLabel('الدقيقة').blur();
        await page.waitForTimeout(800);
        await dialog.getByRole('heading').first().click();
        await dialog.getByRole('button', { name: 'جدولة', exact: true }).click();
        await expect(page.locator('.fi-modal-window:visible')).toHaveCount(0);

        expect(app.sql(`SELECT to_char(published_at AT TIME ZONE 'Asia/Hebron', 'YYYY-MM-DD HH24:MI') FROM posts WHERE id = ${id}`))
            .toBe(`${year}-${month}-${day} 10:00`);
        await page.goto(panel('/posts'));
        const listed = page.locator('tr').filter({ hasText: 'خبر من متصفح بعيد' }).first().locator('.raqam-date').first();
        await expect(listed).toHaveText(`${year}-${month}-${day} 10:00`);
    });
});

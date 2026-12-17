import { test, expect, signIn } from '../support/fixtures';
import { panel } from '../support/fixtures';

/*
 * Keyboard focus in the panel's sidebar (WCAG 2.4.7, 1.4.11): Filament hides the outline of its sidebar links and only
 * tints their background a shade of grey on focus, which the eye cannot find. The theme draws the panel's focus ring on
 * them instead: 2px of the brand blue (primary 600 on light, 400 on dark), 3:1 or more against what is behind it.
 */

for (const scheme of ['light', 'dark'] as const) {
    test(`every sidebar link reached with the keyboard shows the panel's focus ring (${scheme})`, async ({ page, app, adminPassword }) => {
        await page.emulateMedia({ colorScheme: scheme });
        await signIn(page, app, adminPassword);
        await page.goto(panel('/'));
        await page.waitForLoadState('networkidle');

        // The links of the open groups (a closed group's links are not drawn, so Tab passes them by).
        const links = await page.locator('.fi-sidebar .fi-sidebar-item-btn').locator('visible=true').count();
        expect(links).toBeGreaterThan(5);

        const seen: { label: string; style: string; width: number; ratio: number }[] = [];
        await page.locator('body').click({ position: { x: 1, y: 1 } });
        for (let i = 0; i < 80 && seen.length < links; i++) {
            await page.keyboard.press('Tab');
            const ring = await page.evaluate(async () => {
                const el = document.activeElement as HTMLElement | null;
                if (!el || !el.matches('.fi-sidebar .fi-sidebar-item-btn')) return null;
                // The button's colours move on focus (a short transition): what is measured is where they settle.
                await Promise.all(el.getAnimations().map((a) => a.finished.catch(() => undefined)));
                const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true })!;
                const rgba = (color: string): number[] => {
                    canvas.clearRect(0, 0, 1, 1);
                    canvas.fillStyle = '#000';
                    canvas.fillStyle = color;
                    canvas.fillRect(0, 0, 1, 1);
                    const [r, g, b, a] = canvas.getImageData(0, 0, 1, 1).data;
                    return [r, g, b, a / 255];
                };
                const over = (top: number[], below: number[]) => [0, 1, 2].map((i) => top[i] * top[3] + below[i] * (1 - top[3])).concat(1);
                // The ring sits just inside the link's edge: behind it is the link's own focus background over the sidebar.
                const backdrop = (from: Element | null): number[] => {
                    const layers: number[][] = [];
                    for (let n = from; n; n = n.parentElement) {
                        const c = rgba(getComputedStyle(n).backgroundColor);
                        if (c[3] > 0) layers.push(c);
                        if (c[3] === 1) break;
                    }
                    return layers.reduceRight((below, top) => over(top, below), [255, 255, 255, 1]);
                };
                const luminance = (c: number[]) => {
                    const [r, g, b] = c.slice(0, 3).map((v) => v / 255).map((v) => (v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
                    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
                };
                const style = getComputedStyle(el);
                const behind = backdrop(el);
                const [hi, lo] = [luminance(over(rgba(style.outlineColor), behind)), luminance(behind)].sort((x, y) => y - x);
                return {
                    label: el.textContent?.trim().replace(/\s+/g, ' ').slice(0, 40) ?? '',
                    style: style.outlineStyle,
                    width: parseFloat(style.outlineWidth),
                    ratio: Math.round(((hi + 0.05) / (lo + 0.05)) * 100) / 100,
                };
            });
            if (ring && !seen.some((s) => s.label === ring.label)) seen.push(ring);
        }

        expect(seen.length, 'sidebar links reached with Tab').toBe(links);
        for (const s of seen) {
            expect.soft(s.style, `${s.label}: outline style`).toBe('solid');
            expect.soft(s.width, `${s.label}: outline width`).toBeGreaterThanOrEqual(2);
            expect.soft(s.ratio, `${s.label}: ring against what is behind it`).toBeGreaterThanOrEqual(3);
        }
    });
}

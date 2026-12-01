import { defineConfig, devices } from '@playwright/test';

export default defineConfig({
    testDir: './tests',
    globalSetup: './support/global-setup.ts',
    globalTeardown: './support/global-teardown.ts',
    fullyParallel: true,
    workers: process.env.CI ? 2 : 4,
    retries: process.env.CI ? 1 : 0,
    timeout: 90_000,
    expect: { timeout: 10_000 },
    reporter: process.env.CI ? [['list'], ['html', { open: 'never' }]] : [['list']],
    use: {
        locale: 'ar',
        // An editor's browser is in Palestine: a date picker opens on its browser's month, and on the last day of a month
        // after 22:00 UTC a browser on UTC (CI) would show the month before Palestine's (tests/month-end.spec.ts).
        timezoneId: 'Asia/Hebron',
        trace: 'retain-on-failure',
        screenshot: 'only-on-failure',
    },
    projects: [
        { name: 'desktop', testIgnore: /\.mobile\.spec\.ts/, use: { ...devices['Desktop Chrome'], viewport: { width: 1280, height: 900 } } },
        { name: 'mobile', testMatch: /\.mobile\.spec\.ts/, use: { ...devices['Pixel 7'] } },
    ],
});

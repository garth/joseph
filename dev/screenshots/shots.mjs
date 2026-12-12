// Logs in to the isolated server and photographs each page as a PNG in
// RAW_DIR. run.sh sets the environment and turns the PNGs into WebP.
// With an argument, takes only the screenshot of that name.
import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { chromium } from 'playwright-core';

const here = fileURLToPath(new URL('.', import.meta.url));
const { BASE_URL, LOGIN_URL, PRICING_ID, RAW_DIR, FILES_DIR } = process.env;
const only = process.argv[2];

// CHROMIUM_PATH names the browser; otherwise the newest Chromium that
// `npx playwright install chromium` put in ~/.cache/ms-playwright.
function chromiumPath() {
  if (process.env.CHROMIUM_PATH) return process.env.CHROMIUM_PATH;
  const cache = join(homedir(), '.cache', 'ms-playwright');
  const found = existsSync(cache)
    ? readdirSync(cache)
        .filter(d => /^chromium-\d+$/.test(d))
        .sort((a, b) => Number(b.split('-')[1]) - Number(a.split('-')[1]))
        .map(d => join(cache, d, 'chrome-linux64', 'chrome'))
        .find(existsSync)
    : undefined;
  if (!found) throw new Error('No Chromium found: set CHROMIUM_PATH');
  return found;
}

const browser = await chromium.launch({ executablePath: chromiumPath() });

// The pricing page's draft, which Joseph shows in the conversation, is a
// fixture page drawn into the running task's files folder.
{
  const page = await browser.newPage({ viewport: { width: 1000, height: 560 } });
  await page.goto(pathToFileURL(join(here, 'fixtures', 'pricing-draft.html')).href);
  await page.screenshot({ path: join(FILES_DIR, PRICING_ID, 'pricing-draft.png') });
  await page.close();
}

// Log in with the one-time link and keep the cookie for every shot.
const login = await browser.newContext();
{
  const page = await login.newPage();
  await page.goto(LOGIN_URL);
  await page.locator('form button').first().click();
  await page.waitForURL(url => !url.pathname.startsWith('/login'));
}
const storageState = await login.storageState();
await login.close();

const phone = {
  viewport: { width: 390, height: 844 },
  dpr: 2,
  mobile: true,
  scheme: 'dark',
};

async function shot(name, path, opts = {}, act) {
  if (only && only !== name) return;
  const context = await browser.newContext({
    storageState,
    timezoneId: 'Europe/London',
    locale: 'en-GB',
    colorScheme: opts.scheme || 'light',
    viewport: opts.viewport || { width: 1440, height: 1000 },
    deviceScaleFactor: opts.dpr || 1,
    isMobile: !!opts.mobile,
    hasTouch: !!opts.mobile,
    userAgent: opts.mobile
      ? 'Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Mobile Safari/537.36'
      : undefined,
  });
  const page = await context.newPage();
  await page.goto(BASE_URL + path);
  await page.waitForTimeout(2500);
  if (act) await act(page);
  await page.screenshot({ path: join(RAW_DIR, `${name}.png`) });
  await context.close();
  console.log(`Took ${name}`);
}

await shot('dashboard', '/');
await shot('session', `/sessions/${PRICING_ID}`, {}, page => page.waitForTimeout(2000));
await shot('schedules', '/schedules');
await shot('memory', '/memory');
await shot('phone', '/', phone);
await shot('phone-tasks', '/', phone, async page => {
  await page.locator('#tasks-open').click();
  await page.waitForTimeout(1200);
});
await shot('phone-menu', '/', phone, async page => {
  await page.locator('#nav-menu').click();
  await page.waitForTimeout(800);
});

// The usage panel, opened from the header over the dashboard.
const openUsage = async page => {
  await page.locator('#nav-usage').click();
  await page.locator('#usage-panel').waitFor();
  await page.waitForTimeout(600);
};

await shot('usage', '/', {}, openUsage);
await shot('usage-dark', '/', { scheme: 'dark' }, openUsage);
await shot('phone-usage', '/', phone, openUsage);
await shot('phone-usage-light', '/', { ...phone, scheme: 'light' }, openUsage);

// The widgets overlay, opened from the header over the dashboard.
const openWidgets = async page => {
  await page.locator('#widgets-toggle').click();
  await page.locator('#widgets-panel').waitFor();
  await page.waitForTimeout(700);
};

await shot('widgets', '/', {}, openWidgets);
await shot('widgets-dark', '/', { scheme: 'dark' }, openWidgets);
await shot('phone-widgets', '/', phone, openWidgets);
await shot('phone-widgets-light', '/', { ...phone, scheme: 'light' }, openWidgets);

// The History page: the list of conversations and an earlier one, in both
// themes on a desktop and a phone.
await shot('history', '/history');
await shot('history-dark', '/history', { scheme: 'dark' });
await shot('history-conversation', '/history/1');
await shot('history-conversation-dark', '/history/1', { scheme: 'dark' });
await shot('phone-history', '/history', phone);
await shot('phone-history-light', '/history', { ...phone, scheme: 'light' });
await shot('phone-history-conversation', '/history/1', phone);
await shot('phone-history-conversation-light', '/history/1', { ...phone, scheme: 'light' });

// `shots.mjs bubbles` photographs the conversation with the user's bubbles
// before and after a change to the accent gradient: "before" puts the old
// top-left stop back with a style tag. Not part of the README.
if (only === 'bubbles') {
  const old = ':root{--glass-accent-from:light-dark(#7048d6,#cdbcfd) !important}';
  for (const [label, css] of [['before', old], ['after', '']]) {
    for (const scheme of ['light', 'dark']) {
      for (const [dev, o] of [['desktop', { viewport: { width: 1000, height: 700 } }], ['phone', { ...phone }]]) {
        const context = await browser.newContext({
          storageState, timezoneId: 'Europe/London', locale: 'en-GB', colorScheme: scheme,
          viewport: o.viewport, deviceScaleFactor: o.dpr || 1, isMobile: !!o.mobile, hasTouch: !!o.mobile,
        });
        const page = await context.newPage();
        await page.goto(BASE_URL + '/');
        if (css) await page.addStyleTag({ content: css });
        await page.waitForTimeout(2500);
        await page.screenshot({ path: join(RAW_DIR, `bubbles-${label}-${dev}-${scheme}.png`) });
        await context.close();
      }
    }
  }
}

// `shots.mjs headers` photographs the phone header alone, at the widths it
// has to fit, in both themes, for a check after a change to the header. The
// pictures are not part of the README: take them with SCREENSHOTS_KEEP=1 and
// read them from the kept folder's raw/ (run.sh turns them into WebP).
if (only === 'headers') {
  const sizes = [
    [280, 1],
    [320, 1],
    [360, 1],
    [430, 1],
    [320, 1.5],
  ];
  for (const scheme of ['light', 'dark']) {
    for (const [width, text] of sizes) {
      const context = await browser.newContext({
        storageState,
        timezoneId: 'Europe/London',
        colorScheme: scheme,
        viewport: { width, height: 400 },
        deviceScaleFactor: 2,
        isMobile: true,
        hasTouch: true,
      });
      for (const [page_name, path] of [['dashboard', '/'], ['settings', '/settings']]) {
        const page = await context.newPage();
        await page.goto(BASE_URL + path);
        if (text !== 1) await page.addStyleTag({ content: `html { font-size: ${text * 100}% }` });
        await page.waitForTimeout(2500);
        const bar = await page.locator('#app-bar').boundingBox();
        const overflow = await page.evaluate(() => {
          const bar = document.getElementById('app-bar');
          return bar.scrollWidth - bar.clientWidth;
        });
        console.log(`${page_name} ${width}px text ${text} ${scheme}: header overflow ${overflow}px`);
        await page.screenshot({
          path: join(RAW_DIR, `header-${page_name}-${width}${text !== 1 ? '-text' : ''}-${scheme}.png`),
          clip: { x: 0, y: 0, width, height: Math.ceil(bar.y + bar.height + 12) },
        });
        await page.close();
      }
      await context.close();
    }
  }
}

await browser.close();

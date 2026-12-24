// Photographs pages of an isolated development server, for a look at a
// change that run.sh has no picture of. Run it in the server's own
// environment (dev/isolated-env.sh), from the repository root:
//
//   LOGIN_URL=<link from bin/joseph login> \
//     node dev/screenshots/look.mjs [options] <out folder> <path>...
//
//   --phone         a 390 x 844 touch screen instead of 1440 x 1000
//   --dark          the dark theme
//   --act <file>    a module whose default export, an async function, gets
//                   the Playwright page before each picture
//
// The first run logs in and keeps the cookie in $ISOLATED_ROOT/browser.json,
// so later runs need no LOGIN_URL. What the page logs as an error is printed.
import { existsSync, mkdirSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { chromium } from 'playwright-core';

const { PORT, ISOLATED_ROOT, LOGIN_URL, CHROMIUM_PATH } = process.env;
const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    phone: { type: 'boolean' },
    dark: { type: 'boolean' },
    act: { type: 'string' },
  },
});
const [out, ...paths] = positionals;
if (!PORT || !ISOLATED_ROOT || !paths.length) {
  console.error('Set ISOLATED_ROOT, source dev/isolated-env.sh, and give an out folder and a path.');
  process.exit(2);
}

function chromiumPath() {
  if (CHROMIUM_PATH) return CHROMIUM_PATH;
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

const act = values.act && (await import(pathToFileURL(resolve(values.act)).href)).default;
const state = join(ISOLATED_ROOT, 'browser.json');
const browser = await chromium.launch({ executablePath: chromiumPath() });

try {
  if (LOGIN_URL) {
    const login = await browser.newContext();
    const page = await login.newPage();
    await page.goto(LOGIN_URL);
    await page.locator('form button').first().click();
    await page.waitForURL(url => !url.pathname.startsWith('/login'));
    await login.storageState({ path: state });
    await login.close();
  }
  if (!existsSync(state)) throw new Error('Not logged in yet: set LOGIN_URL');

  mkdirSync(out, { recursive: true });
  const context = await browser.newContext({
    storageState: state,
    colorScheme: values.dark ? 'dark' : 'light',
    viewport: values.phone ? { width: 390, height: 844 } : { width: 1440, height: 1000 },
    deviceScaleFactor: values.phone ? 2 : 1,
    isMobile: !!values.phone,
    hasTouch: !!values.phone,
  });

  for (const path of paths) {
    const page = await context.newPage();
    page.on('pageerror', error => console.error(`${path}: ${error}`));
    page.on('console', message => {
      if (message.type() === 'error') console.error(`${path}: ${message.text()} ${message.location().url}`);
    });
    await page.goto(`http://localhost:${PORT}${path}`);
    // A page is live once its socket has joined.
    await page.locator('.phx-connected').first().waitFor({ state: 'attached' });
    await page.waitForTimeout(1500);
    if (act) await act(page);
    const name = [
      path.replace(/[^a-z0-9]+/gi, '-').replace(/^-|-$/g, '') || 'home',
      values.phone && 'phone',
      values.dark && 'dark',
    ];
    const file = join(out, `${name.filter(Boolean).join('-')}.png`);
    await page.screenshot({ path: file });
    console.log(`Wrote ${file}`);
    await page.close();
  }
} finally {
  await browser.close();
}

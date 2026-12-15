// Checks that the conversation ends at its very end after new messages
// (run.sh scroll-end): short and tall messages from Joseph, Markdown with a
// code block, a picture that loads late, the user's own message, and two
// messages back to back, on a desktop and a phone. After each one settles
// it prints how far the list is from its end (scrollHeight - scrollTop -
// clientHeight), which should be 0, and records a video of each device into
// MOTION_OUT. It exits with an error when any gap is left.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { chromium, webkit } from 'playwright-core';

const { BASE_URL, LOGIN_URL, MOTION_OUT, CONTROL_NODE, CONTROL_COOKIE, COORDINATOR_ID, FILES_DIR } = process.env;
mkdirSync(MOTION_OUT, { recursive: true });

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

let calls = 0;
function rpc(code) {
  const name = `scroll${process.pid}x${++calls}@localhost`;
  return execFileSync(
    'elixir',
    ['--sname', name, '--cookie', CONTROL_COOKIE, '--erl', '-kernel inet_dist_use_interface {127,0,0,1}',
     '--rpc-eval', CONTROL_NODE, code],
    { encoding: 'utf8' },
  ).trim();
}

// Several messages from Joseph in one call, as close together as the
// server sends them.
function josephSays(...texts) {
  rpc(`coord = Joseph.Sessions.coordinator()
for text <- ${JSON.stringify(texts)} do
  {:ok, _} = Joseph.Tasks.notify_user(coord, text, nil, nil, nil)
end`);
}

// A picture in Joseph's files area, which a message can show in place.
const PNG = readFileSync(new URL('../../priv/static/icons/icon-512.png', import.meta.url));
mkdirSync(join(FILES_DIR, COORDINATOR_ID), { recursive: true });
writeFileSync(join(FILES_DIR, COORDINATOR_ID, 'chart.png'), PNG);

const tall = Array.from({ length: 14 }, (_, i) => `Line ${i + 1} of a long answer that wraps on a phone.`).join('\n\n');
const markdown = [
  'Here is the change, with the test:',
  '',
  '```elixir',
  ...Array.from({ length: 12 }, (_, i) => `  assert step(${i}) == :ok # line ${i + 1}`),
  '```',
  '',
  '- one',
  '- two',
  '- three',
].join('\n');
const picture = `The chart is ready:\n\n![chart](/files/${COORDINATOR_ID}/chart.png)\n\nIt shows the last week.`;

// MOTION_BROWSER=webkit runs it in Playwright's WebKit, the engine of
// every browser on an iPhone, in place of Chromium.
const browser =
  process.env.MOTION_BROWSER === 'webkit'
    ? await webkit.launch()
    : await chromium.launch({ executablePath: chromiumPath() });
const login = await browser.newContext();
{
  const page = await login.newPage();
  await page.goto(LOGIN_URL);
  await page.locator('form button').first().click();
  await page.waitForURL(url => !url.pathname.startsWith('/login'));
}
const storageState = await login.storageState();
await login.close();

const devices = {
  desktop: { viewport: { width: 1280, height: 800 }, scheme: 'light' },
  phone: { viewport: { width: 390, height: 844 }, dpr: 2, mobile: true, scheme: 'dark' },
};

const gap = page =>
  page.evaluate(() => {
    const l = document.getElementById('messages');
    return Math.round(l.scrollHeight - l.scrollTop - l.clientHeight);
  });

let failed = false;

async function run(device) {
  const o = devices[device];
  const context = await browser.newContext({
    storageState,
    colorScheme: o.scheme,
    viewport: o.viewport,
    deviceScaleFactor: o.dpr || 1,
    isMobile: !!o.mobile,
    hasTouch: !!o.mobile,
    recordVideo: { dir: MOTION_OUT, size: o.viewport },
  });
  const page = await context.newPage();
  // A picture that arrives after its message has grown in.
  await page.route('**/files/**/chart.png', async route => {
    await new Promise(r => setTimeout(r, 700));
    await route.continue();
  });
  for (let tries = 0; ; tries++) {
    await page.goto(BASE_URL + '/');
    const styled = await page
      .waitForFunction(() => getComputedStyle(document.getElementById('messages')).overflowY === 'auto', null, {
        timeout: 3000,
      })
      .then(() => true, () => false);
    if (styled) break;
    if (tries === 20) throw new Error('The page never had its CSS');
  }
  await page.waitForTimeout(1500);

  const steps = [
    ['short', () => josephSays('Done. The tag is pushed.')],
    ['tall', () => josephSays(tall)],
    ['markdown and code', () => josephSays(markdown)],
    ['picture loading late', () => josephSays(picture)],
    ['two back to back', () => josephSays('First of two: the build passed.', 'Second of two: the release notes are posted.')],
    ['user', async () => {
      await page.locator('#message-body').fill('Thanks, that is all for today.');
      await page.locator('#message-send').click();
    }],
  ];
  for (const [name, act] of steps) {
    const before = await gap(page);
    await act();
    await page.waitForTimeout(1800);
    const after = await gap(page);
    console.log(`${device} ${name}: gap before ${before}, after ${after}`);
    if (after !== 0) failed = true;
  }

  const recording = page.video();
  await context.close();
  const target = join(MOTION_OUT, `scroll-end-${device}.webm`);
  renameSync(await recording.path(), target);
  console.log(`Wrote ${target}`);
}

await run('desktop');
await run('phone');
await browser.close();
if (failed) {
  console.log('The conversation stopped short of its end.');
  process.exit(1);
}

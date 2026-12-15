// Records the motion of the task list and the conversation (run.sh
// motion): a task added, a task moving from Active to Finished and a task
// archived, then a message from Joseph, one the user sends and Joseph's
// answer, as WebM videos on a desktop and a phone, and PNG frames taken in
// the middle of each transition. MOTION_ONLY=tasks or messages records one
// of the two. The server is changed through `elixir --rpc-eval` on the node
// run.sh started it as, so the page sees each change as a live one.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, renameSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { chromium, webkit } from 'playwright-core';

const { BASE_URL, LOGIN_URL, MOTION_OUT, CONTROL_NODE, CONTROL_COOKIE, MOTION_ONLY } = process.env;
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

// Runs Elixir code on the server and gives back what it printed, the
// server's log lines included.
let calls = 0;
function rpc(code) {
  const name = `motion${process.pid}x${++calls}@localhost`;
  return execFileSync(
    'elixir',
    ['--sname', name, '--cookie', CONTROL_COOKIE, '--erl', '-kernel inet_dist_use_interface {127,0,0,1}',
     '--rpc-eval', CONTROL_NODE, code],
    { encoding: 'utf8' },
  ).trim();
}

const prelude = `
alias Joseph.{Repo, Sessions}
alias Joseph.Sessions.{Session, Event}
now = DateTime.utc_now()
`;

// A running task, as a worker's would be, with the event that tells every
// page it has come.
function addTask(name) {
  return rpc(`${prelude}
coord = Sessions.coordinator()
id = Ecto.UUID.generate()
Repo.insert!(%Session{id: id, kind: "worker", name: ${JSON.stringify(name)}, status: "running",
  harness: "claude-code", model: "claude-opus-5-5", started_at: now,
  parent_id: coord && coord.id, origin: coord && "session/" <> coord.id})
Sessions.broadcast(Repo.insert!(%Event{session_id: id, seq: 1, type: "session_created", inserted_at: now}))
IO.puts("motion-id=" <> id)`).match(/motion-id=([0-9a-f-]{36})/)[1];
}

function completeTask(id) {
  rpc(`${prelude}
Repo.get!(Session, ${JSON.stringify(id)})
|> Ecto.Changeset.change(status: "completed", ended_at: now)
|> Repo.update!()
Sessions.broadcast(Repo.insert!(%Event{session_id: ${JSON.stringify(id)}, seq: 2, type: "status_changed",
  payload: %{"from" => "running", "to" => "completed"}, inserted_at: now}))`);
}

// A message from Joseph, as its notify_user tool sends one.
function josephSays(text) {
  rpc(`${prelude}
{:ok, _} = Joseph.Tasks.notify_user(Sessions.coordinator(), ${JSON.stringify(text)}, nil, nil, nil)`);
}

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

// The development server builds its CSS as it starts, and a page loaded
// before that is drawn unstyled, so wait for a styled page first.
{
  const context = await browser.newContext({ storageState });
  const page = await context.newPage();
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
  await context.close();
}

const devices = {
  desktop: { viewport: { width: 1280, height: 800 }, scheme: 'light' },
  phone: { viewport: { width: 390, height: 844 }, dpr: 2, mobile: true, scheme: 'dark' },
};

async function open(device, { video, tasks = true } = {}) {
  const o = devices[device];
  const context = await browser.newContext({
    storageState,
    timezoneId: 'Europe/London',
    locale: 'en-GB',
    colorScheme: o.scheme,
    viewport: o.viewport,
    deviceScaleFactor: o.dpr || 1,
    isMobile: !!o.mobile,
    hasTouch: !!o.mobile,
    recordVideo: video ? { dir: MOTION_OUT, size: o.viewport } : undefined,
  });
  const page = await context.newPage();
  await page.goto(BASE_URL + '/');
  await page.waitForTimeout(2500);
  if (o.mobile && tasks) {
    await page.locator('#tasks-open').click();
    await page.waitForTimeout(1200);
  }
  return { context, page };
}

// Brings a task's card into the middle of the list, so the change shows.
async function reveal(page, id) {
  await page.locator(`#task-${id}`).evaluate(el => el.scrollIntoView({ block: 'center' }));
  await page.waitForTimeout(400);
}

// Waits for the list to start moving, then slows the list's animations
// (`task-enter` and `task-leave`, or the conversation's `message-enter`
// and `message-leave`) almost to a stop part way through for a picture,
// and lets them run on. They keep running, so the conversation still
// follows its end as it would.
async function frame(page, name, at = 0.45, kind = 'task-') {
  await page.waitForFunction(
    kind => document.getAnimations().some(a => a.id.startsWith(kind)),
    kind,
    { polling: 'raf', timeout: 5000 },
  );
  await page.evaluate(([at, kind]) => {
    for (const a of document.getAnimations()) {
      if (!a.id.startsWith(kind)) continue;
      a.playbackRate = 0.001;
      a.currentTime = a.effect.getTiming().duration * at;
    }
  }, [at, kind]);
  await page.waitForTimeout(150);
  await page.screenshot({ path: join(MOTION_OUT, `${name}.png`) });
  await page.evaluate(
    kind => document.getAnimations().forEach(a => a.id.startsWith(kind) && (a.playbackRate = 1)),
    kind,
  );
  console.log(`Took ${name}`);
}

async function scenario(device, { video, frames }) {
  const { context, page } = await open(device, { video });
  const label = video ? 'Video' : 'Frames';
  const pause = () => page.waitForTimeout(1600);

  const id = addTask(`Write the changelog for 2.4 (${device})`);
  if (frames) await frame(page, `motion-${device}-added`);
  await pause();

  await reveal(page, id);
  completeTask(id);
  if (frames) await frame(page, `motion-${device}-moved`);
  await pause();

  await reveal(page, id);
  await page.locator(`#task-${id}-archive`).click();
  if (frames) await frame(page, `motion-${device}-archived`);
  await pause();

  const recording = page.video();
  await context.close();
  if (recording) {
    const target = join(MOTION_OUT, `motion-${device}.webm`);
    renameSync(await recording.path(), target);
    console.log(`Wrote ${target}`);
  }
  console.log(`${label} done on ${device}`);
}

// The conversation, at its end: a message from Joseph grows in, then one
// the user types, then Joseph's answer, each with the list following.
async function conversation(device, { video, frames }) {
  const { context, page } = await open(device, { video, tasks: false });
  const label = video ? 'Video' : 'Frames';
  const pause = () => page.waitForTimeout(1600);
  const still = name => frames && page.screenshot({ path: join(MOTION_OUT, `${name}.png`) });

  await still(`messages-${device}-before`);
  josephSays('The changelog for 2.4 is written and the pull request is open. Shall I tag the release once it is merged?');
  if (frames) await frame(page, `messages-${device}-joseph`, 0.15, 'message-');
  await pause();
  await still(`messages-${device}-after`);

  await page.locator('#message-body').fill('Yes, tag it and post the notes in the channel.');
  await page.locator('#message-send').click();
  if (frames) await frame(page, `messages-${device}-user`, 0.15, 'message-');
  await pause();

  josephSays('Will do. I will tell you when the tag is pushed.');
  if (frames) await frame(page, `messages-${device}-answer`, 0.15, 'message-');
  await pause();

  const recording = page.video();
  await context.close();
  if (recording) {
    const target = join(MOTION_OUT, `messages-${device}.webm`);
    renameSync(await recording.path(), target);
    console.log(`Wrote ${target}`);
  }
  console.log(`${label} done on ${device}`);
}

if (MOTION_ONLY !== 'messages') {
  await scenario('desktop', { video: true });
  await scenario('phone', { video: true });
  await scenario('desktop', { frames: true });
  await scenario('phone', { frames: true });
}
if (MOTION_ONLY !== 'tasks') {
  await conversation('desktop', { video: true });
  await conversation('phone', { video: true });
  await conversation('desktop', { frames: true });
  await conversation('phone', { frames: true });
}
await browser.close();

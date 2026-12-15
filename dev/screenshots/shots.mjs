// Logs in to the isolated server and photographs each page as a PNG in
// RAW_DIR. run.sh sets the environment and turns the PNGs into WebP.
// With an argument, takes only the screenshot of that name.
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { chromium, firefox, webkit } from 'playwright-core';

const here = fileURLToPath(new URL('.', import.meta.url));
const { BASE_URL, LOGIN_URL, PRICING_ID, RAW_DIR, FILES_DIR } = process.env;
const only = process.argv[2];
// A widget card's DOM id, as JosephWeb.WidgetComponents.dom_id/1 makes it:
// the widget's id with _ for each -, which keeps ids from two widgets apart.
const dom = id => `widget-${id.replaceAll('-', '_')}`;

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
  // A family's name takes all its pictures: run.sh settings takes
  // phone-settings too.
  const family =
    (['paging', 'topics', 'pager', 'groups'].includes(only) && name.startsWith(`${only}-`)) ||
    (['settings', 'workspaces'].includes(only) && new RegExp(`(^|-)${only}(-|$)`).test(name));
  if (only && only !== name && !family) return;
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
await shot('schedules', '/?schedules=1&schedule=weekly-deps');
await shot('memory', '/?memory=1', {}, async page => {
  await page.locator('#memories-body button[id^="memories-entry-"]').first().click();
  await page.waitForTimeout(800);
});
// The grouped task list: the default view, a group closed and Archived
// opened, on a wide screen and a phone. Taken only when asked for
// (run.sh groups).
if (only === 'groups') {
  const wide = { viewport: { width: 1440, height: 1000 } };
  const open = async page => {
    await page.locator('#tasks-open').click();
    await page.waitForTimeout(1200);
  };
  const bottom = async page => {
    await page.locator('#tasks-scroll').evaluate(el => { el.scrollTop = el.scrollHeight; });
    await page.waitForTimeout(500);
  };
  const views = [
    ['default', '/'],
    ['finished-collapsed', '/?collapsed=finished'],
    ['archived-expanded', '/?expanded=archived'],
  ];
  for (const [name, path] of views) {
    await shot(`groups-desktop-${name}`, path, { ...wide, scheme: 'light' }, bottom);
    await shot(`groups-phone-${name}`, path, { ...phone, scheme: 'light' }, async page => {
      await open(page);
      if (name === 'archived-expanded') await bottom(page);
    });
  }
  await shot('groups-desktop-dark', '/?expanded=archived', { ...wide, scheme: 'dark' }, bottom);
}
// The task list on its first page while a task that waits for an answer is
// on a later one. Taken only when asked for (run.sh paging), which seeds
// enough tasks.
if (only === 'paging') {
  const wide = { viewport: { width: 1440, height: 1000 } };
  await shot('paging-desktop-light', '/', { ...wide }, async page => {
    await page.locator('#tasks-scroll').screenshot({ path: join(RAW_DIR, 'paging-list-desktop-light.png') });
  });
  await shot('paging-desktop-dark', '/', { ...wide, scheme: 'dark' });
  const open = async page => {
    await page.locator('#tasks-open').click();
    await page.waitForTimeout(1200);
  };
  await shot('paging-phone-dark', '/', phone, open);
  await shot('paging-phone-light', '/', { ...phone, scheme: 'light' }, open);
  // The list's header at the narrowest width, with the buttons' sizes
  // checked: every one must be at least 44 pixels square on a touch screen.
  for (const scheme of ['light', 'dark']) {
    await shot(`paging-header-320-${scheme}`, '/', { ...phone, viewport: { width: 320, height: 640 }, scheme }, async page => {
      await open(page);
      const sizes = await page.evaluate(() =>
        [...document.querySelectorAll('#tasks-panel header button, #tasks-panel header a, #tasks-close')]
          .map(el => ({ id: el.id, w: el.offsetWidth, h: el.offsetHeight })));
      console.log(JSON.stringify(sizes));
      const small = sizes.filter(b => b.id && (b.w < 44 || b.h < 44));
      if (small.length) throw new Error('Buttons under 44px: ' + JSON.stringify(small));
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth > innerWidth);
      if (overflow) throw new Error('The page is wider than 320px');
    });
  }
  // The list is always grouped: the default view, a group closed and
  // Archived opened, on a wide screen and a phone.
  const group = async page => {
    await page.locator('#tasks h3').first().waitFor({ timeout: 5000 });
    await page.waitForTimeout(500);
  };
  await shot('paging-grouped-desktop-light', '/', { ...wide }, group);
  await shot('paging-grouped-desktop-dark', '/', { ...wide, scheme: 'dark' }, group);
  await shot('paging-grouped-phone-dark', '/', phone, async page => {
    await open(page);
    await group(page);
  });
  await shot('paging-grouped-phone-light', '/', { ...phone, scheme: 'light' }, async page => {
    await open(page);
    await group(page);
  });
}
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

// The same sheets with the cards scrolled down, so that the fixed header
// shows above content that has moved under it.
const scrollWidgets = async page => {
  await openWidgets(page);
  await page.locator('#widgets-body').evaluate(el => {
    el.scrollTop = 220;
  });
  await page.waitForTimeout(300);
};
await shot('widgets-scrolled', '/', {}, scrollWidgets);
await shot('widgets-scrolled-dark', '/', { scheme: 'dark' }, scrollWidgets);
await shot('phone-widgets-scrolled', '/', phone, scrollWidgets);
await shot('phone-widgets-scrolled-light', '/', { ...phone, scheme: 'light' }, scrollWidgets);

// The ring and gauge, the daily totals and the stacked area alone in the
// overlay, light and dark, on a desktop and a phone. Taken only when asked
// for by name (run.sh charts), which seeds those widgets.
if (only === 'charts') {
  const keep = ['meals-today', 'meals-daily', 'sleep'];
  for (const [label, opts] of [
    ['desktop-light', {}],
    ['desktop-dark', { scheme: 'dark' }],
    ['phone-light', { ...phone, scheme: 'light' }],
    ['phone-dark', phone],
  ]) {
    const context = await browser.newContext({
      storageState,
      timezoneId: 'Europe/London',
      locale: 'en-GB',
      colorScheme: opts.scheme || 'light',
      viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1,
      isMobile: !!opts.mobile,
      hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2500);
    await page.locator('#widgets-toggle').click({ force: true });
    await page.locator('#widgets-panel').waitFor();
    await page.waitForTimeout(800);
    await page.evaluate(ids => {
      for (const el of document.querySelectorAll('#widgets-grid > *')) {
        if (!ids.includes(el.id.replace(/^widget-/, ''))) el.remove();
      }
    }, keep);
    await page.waitForTimeout(300);
    await page.screenshot({ path: join(RAW_DIR, `widgets-charts-${label}.png`) });
    await context.close();
    console.log(`Took widgets-charts-${label}`);
  }
}

// Widgets with pictures alone in the overlay, light and dark, on a desktop
// and a phone: a picture in its own shape with a caption, one in a square
// frame bound to a value, and a frame with no picture yet. Taken only when
// asked for by name (run.sh images), which seeds those widgets. Each
// picture must have loaded, with its alt text, and fit inside its card.
if (only === 'images') {
  const keep = ['garden-view', 'rain-radar', 'rain-later'];
  for (const [label, opts] of [
    ['desktop-light', {}],
    ['desktop-dark', { scheme: 'dark' }],
    ['phone-light', { ...phone, scheme: 'light' }],
    ['phone-dark', phone],
  ]) {
    const context = await browser.newContext({
      storageState,
      timezoneId: 'Europe/London',
      locale: 'en-GB',
      colorScheme: opts.scheme || 'light',
      viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1,
      isMobile: !!opts.mobile,
      hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2500);
    await page.locator('#widgets-toggle').click({ force: true });
    await page.locator('#widgets-panel').waitFor();
    await page.evaluate(ids => {
      for (const el of document.querySelectorAll('#widgets-grid > *')) {
        if (!ids.includes(el.id.replace(/^widget-/, ''))) el.remove();
      }
    }, keep);
    await page
      .waitForFunction(
        () => [...document.querySelectorAll('#widgets-grid img')].every(img => img.complete && img.naturalWidth > 0),
        null,
        { timeout: 10000 },
      )
      .catch(async error => {
        const states = await page.evaluate(async () =>
          Promise.all([...document.querySelectorAll('#widgets-grid img')].map(async img => ({
            src: img.src,
            complete: img.complete,
            natural: img.naturalWidth,
            status: (await fetch(img.src)).status,
          }))));
        console.log(JSON.stringify(states));
        throw error;
      });
    await page.waitForTimeout(400);
    const report = await page.evaluate(() =>
      [...document.querySelectorAll('#widgets-grid figure')].map(fig => {
        const img = fig.querySelector('img');
        const card = fig.closest('article').getBoundingClientRect();
        const box = fig.getBoundingClientRect();
        return {
          id: fig.id,
          alt: img ? img.alt : null,
          natural: img ? `${img.naturalWidth}x${img.naturalHeight}` : null,
          frame: `${Math.round(box.width)}x${Math.round(box.height)}`,
          inside: box.left >= card.left - 1 && box.right <= card.right + 1,
        };
      }));
    console.log(label, JSON.stringify(report));
    if (report.some(r => !r.inside)) throw new Error(`a picture overflows its card (${label})`);
    if (report.filter(r => r.natural).length !== 2) throw new Error(`two pictures should load (${label})`);
    await page.screenshot({ path: join(RAW_DIR, `widgets-images-${label}.png`) });
    await context.close();
    console.log(`Took widgets-images-${label}`);
  }
}

// Bars nodes alone in the overlay, light and dark, on a desktop and a
// phone: an empty list, two bars, five (one past the scale) and the five
// stood up, each card also on its own as widgets-bars-<label>-<id>. Taken
// only when asked for by name (run.sh bars), which seeds those widgets.
// Fails if a bar or a label runs past its card.
if (only === 'bars') {
  const keep = ['pace-none', 'pace-two', 'pace-five', 'pace-five-up'];
  for (const [label, opts] of [
    ['desktop-light', {}],
    ['desktop-dark', { scheme: 'dark' }],
    ['phone-light', { ...phone, scheme: 'light' }],
    ['phone-dark', phone],
  ]) {
    const context = await browser.newContext({
      storageState,
      timezoneId: 'Europe/London',
      locale: 'en-GB',
      colorScheme: opts.scheme || 'light',
      viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1,
      isMobile: !!opts.mobile,
      hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2500);
    await page.locator('#widgets-toggle').click({ force: true });
    await page.locator('#widgets-panel').waitFor();
    await page.evaluate(ids => {
      for (const el of document.querySelectorAll('#widgets-grid > *')) {
        if (!ids.includes(el.dataset.widget)) el.remove();
      }
    }, keep);
    await page.waitForTimeout(800);
    const report = await page.evaluate(() =>
      [...document.querySelectorAll('#widgets-grid .widget-bars')].map(fig => {
        const card = fig.closest('article').getBoundingClientRect();
        const parts = [...fig.querySelectorAll('.widget-bars-track, .widget-bars-name, .widget-bars-figure, .widget-bars-ref-label')];
        return {
          id: fig.id,
          bars: fig.querySelectorAll('.widget-bars-item').length,
          inside: parts.every(el => {
            const box = el.getBoundingClientRect();
            return box.left >= card.left - 1 && box.right <= card.right + 1;
          }),
        };
      }));
    console.log(label, JSON.stringify(report));
    if (report.some(r => !r.inside)) throw new Error(`a bar or label overflows its card (${label})`);
    await page.screenshot({ path: join(RAW_DIR, `widgets-bars-${label}.png`) });
    for (const id of keep) {
      const card = page.locator(`#widgets-grid [data-widget="${id}"]`);
      // Each card shown alone at the top of the overlay, unscrolled, and a
      // clip of the page: a scrolled sheet on a phone was drawn in the
      // picture without the blur behind it, which no reader sees.
      await page.evaluate(keepId => {
        for (const el of document.querySelectorAll('#widgets-grid > *')) {
          el.style.display = el.dataset.widget === keepId ? '' : 'none';
        }
        document.getElementById('widgets-body').scrollTop = 0;
      }, id);
      await page.waitForTimeout(800);
      const clip = await card.boundingBox();
      await page.screenshot({ path: join(RAW_DIR, `widgets-bars-${label}-${id}.png`), clip });
    }
    await context.close();
    console.log(`Took widgets-bars-${label}`);
  }
}

// A tabs node (run.sh tabs, which seeds pace-tabs and runs the server as
// a named node): the card alone in the overlay, light and dark, on a
// desktop and a phone, once with each tab chosen, as
// widgets-tabs-<label>-today and -week. Checks the keys, that the choice
// outlives a reload, and, last of all, that it outlives a change to the widget's
// data, which LiveView patches into the card while the second tab shows.
if (only === 'tabs') {
  const { CONTROL_NODE, CONTROL_COOKIE } = process.env;
  let calls = 0;
  const rpc = code => execFileSync(
    'elixir',
    ['--sname', `tabs${process.pid}x${++calls}@localhost`, '--cookie', CONTROL_COOKIE,
     '--erl', '-kernel inet_dist_use_interface {127,0,0,1}', '--rpc-eval', CONTROL_NODE, code],
    { encoding: 'utf8' },
  ).trim();

  const card = '#widgets-grid [data-widget="pace-tabs"]';
  const base = `#${dom('pace-tabs')}-body-0`;
  const state = page => page.evaluate(base => ({
    selected: [...document.querySelectorAll(`${base}-list > [role=tab]`)].map(t => t.getAttribute('aria-selected')),
    tabindex: [...document.querySelectorAll(`${base}-list > [role=tab]`)].map(t => t.tabIndex),
    hidden: [...document.querySelectorAll(`${base} > [role=tabpanel]`)].map(p => p.hidden),
    focus: document.activeElement && document.activeElement.id,
    weekBars: document.querySelectorAll(`${base}-panel-1 .widget-bars-item`).length,
  }), base);
  const expect = (what, got, want) => {
    if (JSON.stringify(got) !== JSON.stringify(want)) {
      throw new Error(`${what}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
    }
  };
  const open = async page => {
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2500);
    await page.locator('#widgets-toggle').click({ force: true });
    await page.locator('#widgets-panel').waitFor();
    await page.evaluate(() => {
      for (const el of document.querySelectorAll('#widgets-grid > *')) {
        if (el.dataset.widget !== 'pace-tabs') el.remove();
      }
      document.getElementById('widgets-body').scrollTop = 0;
    });
    await page.waitForTimeout(600);
  };
  const photo = async (page, name) => {
    const clip = await page.locator(card).boundingBox();
    await page.screenshot({ path: join(RAW_DIR, `${name}.png`), clip });
  };

  for (const [label, opts] of [
    ['desktop-light', {}],
    ['desktop-dark', { scheme: 'dark' }],
    ['phone-light', { ...phone, scheme: 'light' }],
    ['phone-dark', phone],
  ]) {
    const context = await browser.newContext({
      storageState,
      timezoneId: 'Europe/London',
      locale: 'en-GB',
      colorScheme: opts.scheme || 'light',
      viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1,
      isMobile: !!opts.mobile,
      hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await open(page);
    expect(`${label}: first`, (await state(page)).selected, ['true', 'false']);
    await photo(page, `widgets-tabs-${label}-today`);

    if (opts.mobile) await page.locator(`${base}-tab-1`).tap();
    else await page.locator(`${base}-tab-1`).click();
    await page.waitForTimeout(300);
    let now = await state(page);
    expect(`${label}: after a click`, [now.selected, now.tabindex, now.hidden],
      [['false', 'true'], [-1, 0], [true, false]]);
    // Take the focus ring off before the picture.
    await page.evaluate(() => document.activeElement && document.activeElement.blur());
    await photo(page, `widgets-tabs-${label}-week`);

    if (!opts.mobile) {
      await page.locator(`${base}-tab-1`).focus();
      await page.keyboard.press('ArrowRight');
      now = await state(page);
      expect(`${label}: ArrowRight wraps`, [now.selected, now.focus], [['true', 'false'], `${base.slice(1)}-tab-0`]);
      await page.keyboard.press('End');
      now = await state(page);
      expect(`${label}: End`, [now.selected, now.focus], [['false', 'true'], `${base.slice(1)}-tab-1`]);
      await page.keyboard.press('Tab');
      now = await state(page);
      expect(`${label}: Tab goes to the view`, now.focus, `${base.slice(1)}-panel-1`);
    }

    // The choice outlives a reload.
    await open(page);
    now = await state(page);
    expect(`${label}: after a reload`, [now.selected, now.hidden], [['false', 'true'], [true, false]]);

    // A change to the data while the second tab shows: the card is
    // patched, and the second tab stays chosen with the new bars in it.
    if (label === 'phone-dark') {
      const before = now.weekBars;
      rpc(`{:ok, _} = Joseph.Widgets.set_data("pace-tabs", %{"off_pace_week" => [
        %{"label" => "Fibre", "value" => 0.6, "tone" => "info"},
        %{"label" => "Iron", "value" => 0.5, "tone" => "info"},
        %{"label" => "Vitamin D", "value" => 0.35, "tone" => "info"},
        %{"label" => "Saturated fat", "value" => 1.34, "tone" => "warn"}]}, by: "Joseph")`);
      await page.waitForFunction(
        ([sel, n]) => document.querySelectorAll(sel).length === n,
        [`${base}-panel-1 .widget-bars-item`, before + 1],
      );
      now = await state(page);
      expect(`${label}: after a live change`, [now.selected, now.hidden, now.weekBars],
        [['false', 'true'], [true, false], before + 1]);
      console.log(`${label}: the tab stayed chosen through a live change (${before} -> ${now.weekBars} bars)`);
    }

    const report = await page.evaluate(card => {
      const box = document.querySelector(card).getBoundingClientRect();
      return [...document.querySelectorAll(`${card} [role=tab]`)].map(t => {
        const r = t.getBoundingClientRect();
        return { id: t.id, height: Math.round(r.height), inside: r.left >= box.left - 1 && r.right <= box.right + 1 };
      });
    }, card);
    console.log(label, JSON.stringify(report));
    if (report.some(r => !r.inside)) throw new Error(`a tab overflows its card (${label})`);
    if (opts.mobile && report.some(r => r.height < 44)) throw new Error(`a tab is under 44 pixels tall (${label})`);
    await context.close();
    console.log(`Took widgets-tabs-${label}`);
  }
}

// One full-width widget (stats and a line chart) alone in the overlay:
// the "Updated" footer must lie below the content, and the body must not
// scroll when everything fits. Prints the numbers and fails on a fault;
// the pictures are kept as widgets-single-*. SINGLE_SUFFIX names the
// pictures of a "before" run.
if (!only || only === 'layout') {
  const suffix = process.env.SINGLE_SUFFIX || '';
  const cases = [
    ['desktop', 'light', {}],
    ['desktop', 'dark', { scheme: 'dark' }],
    ['desktop-short', 'light', { viewport: { width: 1440, height: 520 } }],
    ['phone', 'light', { ...phone, scheme: 'light' }],
    ['phone', 'dark', phone],
  ];
  const problems = [];
  // Chromium, and WebKit and Firefox when their browsers are installed.
  const engines = [['chromium', browser]];
  for (const [name, type] of [['webkit', webkit], ['firefox', firefox]]) {
    if (process.env.LAYOUT_ENGINES?.includes(name)) engines.push([name, await type.launch()]);
  }
  for (const [engine, br] of engines)
  for (const [label, scheme, opts] of cases) {
    const context = await br.newContext({
      storageState,
      timezoneId: 'Europe/London',
      locale: 'en-GB',
      colorScheme: opts.scheme || 'light',
      viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1,
      isMobile: !!opts.mobile,
      hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2500);
    await page.locator('#widgets-toggle').click({ force: true });
    await page.locator('#widgets-panel').waitFor();
    await page.waitForTimeout(800);
    await page.evaluate(() => {
      for (const el of document.querySelectorAll('#widgets-grid > :not(#widget-fitness)')) el.remove();
    });
    await page.waitForTimeout(200);
    const m = await page.evaluate(() => {
      const body = document.getElementById('widgets-body') || document.getElementById('widgets-panel');
      const card = document.getElementById('widget-fitness');
      const foot = document.getElementById('widget-fitness-footer');
      const f = foot.getBoundingClientRect();
      // Everything in the card but the footer, text for screen readers
      // included: that is invisible, but its box must not spill over the
      // footer or lengthen the scrolling area either.
      let lowest = 0;
      for (const el of card.querySelectorAll('*')) {
        if (foot.contains(el) || (el.closest('svg') && el.tagName !== 'svg')) continue;
        // A box inside a clipped screen-reader wrapper shows nowhere, but
        // the wrapper itself (a pixel or so) counts like any other box.
        if (el.parentElement?.closest('.sr-only') && !el.classList.contains('sr-only')) continue;
        const r = el.getBoundingClientRect();
        if (r.height > 0 && r.width > 0 && !el.contains(foot)) lowest = Math.max(lowest, r.bottom);
      }
      const c = card.getBoundingClientRect();
      return {
        scrolls: body.scrollHeight - body.clientHeight,
        footTop: f.top, contentBottom: lowest, footBottom: f.bottom, cardBottom: c.bottom,
        panelBottom: document.getElementById('widgets-panel').getBoundingClientRect().bottom,
        vh: window.innerHeight,
      };
    });
    console.log(`${engine} ${label} ${scheme}`, JSON.stringify(m));
    const fits = m.cardBottom + 1 <= m.panelBottom;
    if (m.contentBottom > m.footTop + 0.5) problems.push(`${engine} ${label} ${scheme}: footer overlaps content by ${(m.contentBottom - m.footTop).toFixed(1)}px`);
    if (m.scrolls > 1 && label !== 'desktop-short') problems.push(`${engine} ${label} ${scheme}: scrolls by ${m.scrolls}px with everything fitting`);
    await page.screenshot({ path: join(RAW_DIR, `${engine !== 'chromium' ? engine + '-' : ''}${label === 'phone' ? 'phone-' : ''}widgets-single${suffix}-${label.replace('phone', 'p')}-${scheme}.png`.replace('-p-', '-')) });
    await context.close();
  }
  if (problems.length) {
    console.error(problems.join('\n'));
    process.exitCode = 1;
  }
}

// A tap on the button of an open panel must close it and leave it closed
// (the click away from the panel and the button's own click once ran one
// after the other and opened it again), and a click elsewhere still closes
// it. Checked for both header panels, with a mouse and with a touch.
if (!only || only === 'toggle') {
  const panels = [
    { name: 'widgets', button: '#widgets-toggle', panel: '#widgets-panel' },
    { name: 'usage', button: '#nav-usage', panel: '#usage-panel' },
  ];
  for (const [label, opts] of [['desktop', {}], ['phone', phone]]) {
    for (const { name, button, panel } of panels) {
      const context = await browser.newContext({
        storageState,
        viewport: opts.viewport || { width: 1440, height: 1000 },
        deviceScaleFactor: opts.dpr || 1,
        isMobile: !!opts.mobile,
        hasTouch: !!opts.mobile,
      });
      const page = await context.newPage();
      await page.goto(BASE_URL + '/');
      await page.waitForTimeout(2000);
      const press = sel => (opts.mobile ? page.locator(sel).tap() : page.locator(sel).click());
      const open = async () => (await page.locator(panel).count()) > 0;
      const expect = async (want, what) => {
        await page.waitForTimeout(900);
        if ((await open()) !== want) throw new Error(`${label} ${name}: ${what}`);
      };
      await press(button);
      await expect(true, 'the button did not open it');
      // On a phone the sheet covers the header's buttons, so only a tap
      // on the scrim above it closes it there.
      if (!opts.mobile) {
        await press(button);
        await expect(false, 'the button did not close it, or it came back');
        await press(button);
        await expect(true, 'the button did not open it again');
      }
      if (opts.mobile) await page.touchscreen.tap(195, 4);
      else await page.mouse.click(20, 500); // clear of the panel
      await expect(false, 'a click away did not close it');
      console.log(`Toggle ok: ${label} ${name}`);
      await context.close();
    }
  }
}

// `shots.mjs arrange` photographs the widgets overlay's Arrange mode in
// both themes on a desktop and a phone (widgets-arrange-*, and with the
// Hidden and Deleted lists open, widgets-arrange-folded-*), and checks it:
// the focus order from the keyboard, a move made with the keyboard (the
// focus stays on the button and the live region says where the card went),
// a drag with the mouse, and the contrast of the text in Arrange mode,
// measured from the screenshot's pixels, since axe cannot read colours
// on glass. It undoes what it changed. Not part of the README.
if (only === 'arrange') {
  const problems = [];
  const luminance = ([r, g, b]) => {
    const f = v => ((v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
  };
  // Each element's text colour, then the pixels under its text with every
  // colour in the panel made transparent: the 5th percentile of the ratios.
  async function contrast(page, selectors) {
    const items = await page.evaluate(sels => {
      const canvas = document.createElement('canvas');
      canvas.width = canvas.height = 1;
      const ctx = canvas.getContext('2d', { willReadFrequently: true });
      const rgba = colour => {
        ctx.clearRect(0, 0, 1, 1);
        ctx.fillStyle = colour;
        ctx.fillRect(0, 0, 1, 1);
        return [...ctx.getImageData(0, 0, 1, 1).data];
      };
      const out = [];
      for (const sel of sels) {
        for (const el of document.querySelectorAll(sel)) {
          const range = document.createRange();
          range.selectNodeContents(el);
          const r = range.getBoundingClientRect();
          if (!r.width || !r.height || !el.textContent.trim() || el.closest('.sr-only')) continue;
          // Only text on screen and on top: a card scrolled under the
          // header would be measured against the header.
          const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
          if (!hit || !(el.contains(hit) || hit.contains(el))) continue;
          out.push({
            sel,
            text: el.textContent.trim().replace(/\s+/g, ' ').slice(0, 40),
            colour: rgba(getComputedStyle(el).color),
            box: { x: r.x, y: r.y, w: r.width, h: r.height },
          });
        }
      }
      return out;
    }, selectors);
    await page.evaluate(() => document.activeElement?.blur());
    await page.mouse.move(0, 0);
    const style = await page.addStyleTag({
      content: '#widgets-panel, #widgets-panel * { color: transparent !important; text-shadow: none !important; caret-color: transparent !important; }',
    });
    await page.waitForTimeout(150);
    const png = (await page.screenshot()).toString('base64');
    await style.evaluate(node => node.remove());
    const dpr = await page.evaluate(() => devicePixelRatio);
    const samples = await page.evaluate(async ({ png, items, dpr }) => {
      const img = new Image();
      img.src = 'data:image/png;base64,' + png;
      await img.decode();
      const canvas = document.createElement('canvas');
      canvas.width = img.width;
      canvas.height = img.height;
      const ctx = canvas.getContext('2d', { willReadFrequently: true });
      ctx.drawImage(img, 0, 0);
      return items.map(item => {
        const { x, y, w, h } = item.box;
        const data = ctx.getImageData(Math.round(x * dpr), Math.round(y * dpr), Math.max(1, Math.round(w * dpr)), Math.max(1, Math.round(h * dpr))).data;
        const pixels = [];
        for (let i = 0; i < data.length; i += 16) pixels.push([data[i], data[i + 1], data[i + 2]]);
        return pixels;
      });
    }, { png, items, dpr });
    return items.map((item, i) => {
      const [fr, fg, fb, fa] = item.colour;
      const a = fa / 255;
      const ratios = samples[i].map(bg => {
        const text = [fr * a + bg[0] * (1 - a), fg * a + bg[1] * (1 - a), fb * a + bg[2] * (1 - a)];
        const [l1, l2] = [luminance(text), luminance(bg)].sort((p, q) => q - p);
        return (l1 + 0.05) / (l2 + 0.05);
      }).sort((p, q) => p - q);
      return { ...item, ratio: ratios[Math.floor(ratios.length * 0.05)] };
    });
  }
  const textSelectors = [
    '#widgets-arrange span', '#widgets-arrange-help', '.widget-confirm .glass-btn',
    '.widget-tools .glass-btn:not(.glass-btn-icon)', '[id$="-confirm-text"]',
    '.widgets-folded-toggle > span:not(.glass-chip)', '.widgets-folded-row .min-w-0',
    '.widgets-folded-row .glass-btn', '.widget-card h3',
  ];
  const variants = [
    ['desktop-light', { scheme: 'light' }],
    ['desktop-dark', { scheme: 'dark' }],
    ['phone-dark', phone],
    ['phone-light', { ...phone, scheme: 'light' }],
  ];
  for (const [label, opts] of variants) {
    const context = await browser.newContext({
      storageState, timezoneId: 'Europe/London', locale: 'en-GB',
      colorScheme: opts.scheme || 'light', viewport: opts.viewport || { width: 1440, height: 1000 },
      deviceScaleFactor: opts.dpr || 1, isMobile: !!opts.mobile, hasTouch: !!opts.mobile,
    });
    const page = await context.newPage();
    await page.goto(BASE_URL + '/');
    await page.waitForTimeout(2000);
    await page.locator('#widgets-toggle').click();
    await page.locator('#widgets-panel').waitFor();
    await page.locator('#widgets-arrange').click();
    await page.locator('#widgets-arrange-help').waitFor();
    await page.waitForTimeout(600);
    await page.evaluate(() => document.activeElement?.blur());
    await page.screenshot({ path: join(RAW_DIR, `widgets-arrange-${label}.png`) });

    // The confirmation of a delete, on the second card.
    const second = await page.locator('#widgets-grid > article').nth(1).getAttribute('data-widget');
    await page.locator(`#${dom(second)}-delete`).click();
    await page.locator(`#${dom(second)}-keep`).waitFor();
    await page.waitForTimeout(300);
    if (await page.evaluate(want => document.activeElement?.id !== want, `${dom(second)}-keep`))
      problems.push(`${label}: the focus did not go to Keep`);
    await page.locator(`#${dom(second)}-confirm`).scrollIntoViewIfNeeded();
    await page.screenshot({ path: join(RAW_DIR, `widgets-arrange-confirm-${label}.png`) });
    const topRatios = await contrast(page, textSelectors);
    await page.locator(`#${dom(second)}-keep`).click();
    await page.waitForTimeout(300);

    // Hide the third card and delete the last, then open both lists.
    const ids = await page.locator('#widgets-grid > article').evaluateAll(els => els.map(el => el.dataset.widget));
    const [hide, gone] = [ids[2], ids[ids.length - 1]];
    await page.locator(`#${dom(hide)}-hide`).click();
    await page.locator('#widgets-hidden-toggle').waitFor();
    await page.locator(`#${dom(gone)}-delete`).click();
    await page.locator(`#${dom(gone)}-confirm-delete`).click();
    await page.locator('#widgets-deleted-toggle').waitFor();
    await page.locator('#widgets-hidden-toggle').click();
    await page.locator('#widgets-deleted-toggle').click();
    await page.waitForTimeout(400);
    await page.locator('#widgets-body').evaluate(el => (el.scrollTop = el.scrollHeight));
    await page.waitForTimeout(400);
    await page.evaluate(() => document.activeElement?.blur());
    await page.screenshot({ path: join(RAW_DIR, `widgets-arrange-folded-${label}.png`) });
    const ratios = [...topRatios, ...(await contrast(page, textSelectors))];

    await page.locator('#widgets-body').evaluate(el => (el.scrollTop = 0));
    for (const r of ratios) {
      if (r.ratio < 4.5) problems.push(`${label}: ${r.sel} "${r.text}" is ${r.ratio.toFixed(2)} to 1`);
    }
    const lowest = ratios.reduce((m, r) => (r.ratio < m.ratio ? r : m), ratios[0]);
    console.log(`Contrast ${label}: ${ratios.length} texts, lowest ${lowest.ratio.toFixed(2)} to 1 (${lowest.sel} "${lowest.text}")`);

    // Undo: show and restore.
    await page.locator(`#${dom(hide)}-show`).click();
    await page.locator(`#${dom(hide)}-hide`).waitFor();
    await page.locator(`#${dom(gone)}-restore`).click();
    await page.locator(`#${dom(gone)}-hide`).waitFor();

    if (!opts.mobile) {
      // The focus order from the panel's title, with the keyboard alone.
      await page.locator('#widgets-title').focus();
      const order = [];
      for (let i = 0; i < 12; i++) {
        await page.keyboard.press('Tab');
        order.push(await page.evaluate(() => {
          const el = document.activeElement;
          return el.id || el.getAttribute('aria-label') || el.tagName;
        }));
      }
      console.log(`Focus order ${label}: ${order.join(' → ')}`);
      const first = ids[0];
      const want = ['widgets-arrange', 'widgets-close', `${dom(first)}-ask`, `${dom(first)}-up`, `${dom(first)}-down`, `${dom(first)}-width`, `${dom(first)}-hide`, `${dom(first)}-delete`];
      if (want.some((id, i) => order[i] !== id)) problems.push(`${label}: focus order ${order.slice(0, 8).join(', ')}`);

      // A move with the keyboard keeps the focus and is announced.
      const before = await page.locator('#widgets-grid > article').evaluateAll(els => els.map(el => el.dataset.widget));
      await page.locator(`#${dom(before[1])}-up`).focus();
      await page.keyboard.press('Enter');
      await page.waitForTimeout(600);
      const after = await page.locator('#widgets-grid > article').evaluateAll(els => els.map(el => el.dataset.widget));
      const focused = await page.evaluate(() => document.activeElement?.id);
      const said = (await page.locator('#widgets-status').textContent()).trim();
      console.log(`Keyboard move ${label}: ${before.join(',')} → ${after.join(',')}; focus ${focused}; said "${said}"`);
      if (after[0] !== before[1] || focused !== `${dom(before[1])}-up` || !/now 1 of/.test(said))
        problems.push(`${label}: the keyboard move did not keep the focus or say so`);
      await page.keyboard.press('Enter');
      await page.waitForTimeout(500);
      const again = (await page.locator('#widgets-status').textContent()).trim();
      if (!/already first/.test(again)) problems.push(`${label}: no word at the top: "${again}"`);
      await page.locator(`#${dom(before[1])}-down`).click();
      await page.waitForTimeout(500);

      // A drag by the grip, with the mouse.
      await page.dragAndDrop(`#${dom(before[0])} [data-drag-handle]`, `#${dom(before[2])}`, {
        targetPosition: { x: 40, y: 200 },
      });
      await page.waitForTimeout(700);
      const dragged = await page.locator('#widgets-grid > article').evaluateAll(els => els.map(el => el.dataset.widget));
      console.log(`Drag ${label}: ${before.join(',')} → ${dragged.join(',')}`);
      if (dragged.join() === before.join()) problems.push(`${label}: the drag moved nothing`);
      // Put it back.
      for (let i = 0; i < before.length; i++) {
        const now = await page.locator('#widgets-grid > article').evaluateAll(els => els.map(el => el.dataset.widget));
        const at = now.indexOf(before[i]);
        for (let k = at; k > i; k--) {
          await page.locator(`#${dom(before[i])}-up`).click();
          await page.waitForTimeout(250);
        }
      }
    }
    await context.close();
    console.log(`Took widgets-arrange-${label}`);
  }
  if (problems.length) {
    console.error(problems.join('\n'));
    process.exitCode = 1;
  } else {
    console.log('Arrange checks ok');
  }
}

// The History page: the list of conversations and an earlier one, in both
// themes on a desktop and a phone.
await shot('history', '/?history=1');
await shot('history-dark', '/?history=1', { scheme: 'dark' });
await shot('history-conversation', '/history/1');
await shot('history-conversation-dark', '/history/1', { scheme: 'dark' });
await shot('phone-history', '/?history=1', phone);
await shot('phone-history-light', '/?history=1', { ...phone, scheme: 'light' });
await shot('phone-history-conversation', '/history/1', phone);
await shot('phone-history-conversation-light', '/history/1', { ...phone, scheme: 'light' });

// The settings overlay, in both themes on a desktop and a phone, and on a
// phone scrolled to its end, where the logged-in browsers are.
const scrollSettings = async page => {
  await page.locator('#settings-body').evaluate(body => body.scrollTo(0, body.scrollHeight));
  await page.waitForTimeout(400);
};
await shot('settings', '/?settings=1');
await shot('settings-dark', '/?settings=1', { scheme: 'dark' });
await shot('phone-settings', '/?settings=1', phone);
await shot('phone-settings-light', '/?settings=1', { ...phone, scheme: 'light' });
await shot('phone-settings-end', '/?settings=1', phone, scrollSettings);

// The workspaces overlay, with the first repository's worktrees opened.
// Taken only when asked for (run.sh workspaces): the demo data has empty
// folders, so the sizes say little.
if (only === 'workspaces') {
  const openWorkspace = async page => {
    await page.waitForTimeout(1500);
    const toggle = page.locator('#workspaces-panel [id^="workspace-"][id$="-toggle"]').first();
    if (await toggle.count()) await toggle.click();
    await page.waitForTimeout(1500);
  };
  await shot('workspaces', '/?workspaces=1', {}, openWorkspace);
  await shot('workspaces-dark', '/?workspaces=1', { scheme: 'dark' }, openWorkspace);
  await shot('phone-workspaces', '/?workspaces=1', phone, openWorkspace);
  await shot('phone-workspaces-light', '/?workspaces=1', { ...phone, scheme: 'light' }, openWorkspace);
}

// `run.sh topic-colours` photographs the conversation and the task list
// coloured by topic, light and dark, on a desktop and a phone (with the
// task sheet open as well), as `topic-colours-*`. Not part of the README.
if (only === 'topic-colours') {
  const sheet = async page => {
    await page.locator('#tasks-open').click();
    await page.waitForTimeout(1200);
  };
  for (const scheme of ['light', 'dark']) {
    for (const [dev, o, act] of [
      ['desktop', { viewport: { width: 1440, height: 1000 } }, null],
      ['phone', { ...phone }, null],
      ['phone-tasks', { ...phone }, sheet],
    ]) {
      const context = await browser.newContext({
        storageState, timezoneId: 'Europe/London', locale: 'en-GB', colorScheme: scheme,
        viewport: o.viewport, deviceScaleFactor: o.dpr || 1, isMobile: !!o.mobile, hasTouch: !!o.mobile,
      });
      const page = await context.newPage();
      await page.goto(BASE_URL + '/');
      await page.waitForTimeout(2500);
      if (act) await act(page);
      await page.screenshot({ path: join(RAW_DIR, `topic-colours-${dev}-${scheme}.png`) });
      await context.close();
      console.log(`Took topic-colours-${dev}-${scheme}`);
    }
  }
}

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
      for (const [page_name, path] of [['dashboard', '/'], ['memory', '/memory']]) {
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

// Close-ups of the task list's pager on the middle page, with tasks that run
// or wait on both sides. Taken only when asked for (run.sh pager), which seeds
// them.
if (only === 'pager') {
  for (const scheme of ['light', 'dark']) {
    for (const [tag, opts] of [['desktop', { viewport: { width: 1440, height: 1000 } }], ['phone', phone]]) {
      await shot(`pager-${tag}-${scheme}`, '/?page=2', { ...opts, scheme }, async page => {
        if (tag === 'phone') {
          await page.locator('#tasks-open').screenshot({ path: join(RAW_DIR, `pager-toggle-${scheme}.png`) });
          await page.locator('#tasks-open').click();
        }
        await page.waitForTimeout(1200);
        await page.locator('#tasks-pager').screenshot({ path: join(RAW_DIR, `pager-close-${tag}-${scheme}.png`) });
      });
    }
  }
}

// The topic picker beside the Joseph icon, open, and the conversation
// filtered by one topic, in both themes on a desktop and a phone. Taken
// only when asked for (run.sh topics). Fails if an option is under 44
// pixels tall on a phone, if the list does not take the focus when it
// opens or give it back on Escape, or if the header overflows at 320
// pixels.
if (only === 'topics') {
  const wide = { viewport: { width: 1440, height: 1000 } };
  const openPicker = async page => {
    await page.locator('#topic-picker-toggle').click();
    await page.locator('#topic-picker-panel.flex').waitFor({ timeout: 5000 });
    await page.waitForTimeout(400);
    const chosen = await page.evaluate(() =>
      document.activeElement?.matches('#topic-picker [role=option][aria-selected=true]'));
    if (!chosen) throw new Error('The open list did not put the focus on the chosen option');
    await anchored(page);
  };
  // The list drops down under the button at every width: below it, its
  // left edge at the button's unless that would take it past the window's
  // right side, inside the window with a margin, and All topics first.
  const anchored = async page => {
    const box = await page.evaluate(() => {
      const button = document.querySelector('#topic-picker-toggle').getBoundingClientRect();
      const panel = document.querySelector('#topic-picker-panel').getBoundingClientRect();
      const first = document.querySelector('#topic-picker [role=option]');
      return {
        button: { left: button.left, bottom: button.bottom },
        panel: { top: panel.top, left: panel.left, right: panel.right, bottom: panel.bottom },
        width: document.documentElement.clientWidth,
        height: window.visualViewport.height,
        first: first?.id,
      };
    });
    const { button, panel, width, height } = box;
    const problems = [];
    if (panel.top < button.bottom || panel.top > button.bottom + 24) problems.push('not just under the button');
    if (panel.left < 7 || panel.right > width - 7) problems.push('outside the window\'s margins');
    if (Math.abs(panel.left - button.left) > 1 && panel.right < width - 9) problems.push('not left-aligned with the button');
    if (panel.bottom > height) problems.push('past the bottom of the window');
    if (box.first !== 'topic-option-all') problems.push('All topics is not first');
    if (problems.length) throw new Error(`Topic list ${problems.join(', ')}: ${JSON.stringify(box)}`);
  };
  // A click outside the list and the button closes it.
  const outside = async page => {
    await page.mouse.click(5, 400);
    await page.waitForTimeout(200);
    const open = await page.evaluate(() =>
      !document.querySelector('#topic-picker-panel').classList.contains('hidden'));
    if (open) throw new Error('A click outside did not close the topic list');
  };
  const choose = async page => {
    await openPicker(page);
    await page.locator('#topic-picker [role=option]', { hasText: 'Pricing page' }).click();
    await page.waitForURL(url => url.search.includes('topic='));
    await page.waitForTimeout(800);
  };
  const escape = async page => {
    await page.keyboard.press('Escape');
    await page.waitForTimeout(200);
    const focused = await page.evaluate(() => document.activeElement?.id);
    if (focused !== 'topic-picker-toggle') throw new Error(`Escape left the focus on ${focused}`);
  };
  const tall = async page => {
    const sizes = await page.evaluate(() =>
      [...document.querySelectorAll('#topic-picker [role=option]')].map(el => el.offsetHeight));
    if (sizes.some(h => h < 44)) throw new Error('Topic options under 44px: ' + JSON.stringify(sizes));
  };
  for (const scheme of ['light', 'dark']) {
    await shot(`topics-all-desktop-${scheme}`, '/', { ...wide, scheme }, async page => {
      const shown = await page.evaluate(() =>
        document.querySelector('#topic-picker-current').offsetWidth > 0);
      if (!shown) throw new Error('All topics is not shown as text on the topic button');
    });
    await shot(`topics-open-desktop-${scheme}`, '/', { ...wide, scheme }, openPicker);
    await shot(`topics-filtered-desktop-${scheme}`, '/', { ...wide, scheme }, async page => {
      await choose(page);
      await openPicker(page);
      await escape(page);
      await page.locator('#messages').focus();
    });
    await shot(`topics-open-phone-${scheme}`, '/', { ...phone, scheme }, async page => {
      await openPicker(page);
      await tall(page);
      await escape(page);
      await openPicker(page);
      await outside(page);
      await openPicker(page);
    });
    await shot(`topics-open-320-${scheme}`, '/', { ...phone, viewport: { width: 320, height: 640 }, scheme }, async page => {
      await openPicker(page);
      await tall(page);
    });
    // A phone on its side: little height, so the options scroll inside.
    await shot(`topics-open-landscape-${scheme}`, '/', { ...phone, viewport: { width: 844, height: 390 }, scheme }, openPicker);
    // Opened after the conversation has been scrolled back.
    await shot(`topics-open-scrolled-${scheme}`, '/', { ...phone, scheme }, async page => {
      await page.evaluate(() => { document.querySelector('#messages').scrollTop = 0; });
      await page.waitForTimeout(400);
      await openPicker(page);
    });
    await shot(`topics-filtered-phone-${scheme}`, '/', { ...phone, scheme }, choose);
    // The unseen dot: a message sent from another page in All topics
    // arrives with no topic while Pricing page is in view, so it stays
    // out of the view and puts a dot on the topic button.
    const unseen = async page => {
      await choose(page);
      const other = await page.context().newPage();
      await other.goto(new URL('/', page.url()).href);
      await other.locator('#message-body').fill('How is the recipes merge going?');
      await other.locator('#message-send').click();
      await other.waitForTimeout(800);
      await other.close();
      await page.locator('#topic-picker-unseen').waitFor({ timeout: 8000 });
      const label = await page.locator('#topic-picker-toggle').getAttribute('aria-label');
      if (!label.includes('new messages in other topics')) throw new Error(`The button says: ${label}`);
      await page.waitForTimeout(400);
    };
    await shot(`topics-unseen-desktop-${scheme}`, '/', { ...wide, scheme }, unseen);
    await shot(`topics-unseen-phone-${scheme}`, '/', { ...phone, scheme }, unseen);
    await shot(`topics-all-320-${scheme}`, '/', { ...phone, viewport: { width: 320, height: 640 }, scheme }, async page => {
      const overflow = await page.evaluate(() => {
        const bar = document.querySelector('#conversation-top header');
        return bar.scrollWidth - bar.clientWidth;
      });
      if (overflow > 0) throw new Error(`The header overflows by ${overflow}px at 320px`);
      // All topics shows as text beside the icon, and the model label
      // gives way before it is cut.
      const text = await page.evaluate(() => {
        const name = document.querySelector('#topic-picker-current');
        const label = document.querySelector('#coordinator-settings');
        return {
          shown: name.offsetWidth > 0 && name.textContent.trim() === 'All topics',
          cut: name.scrollWidth > name.clientWidth && !!label && label.clientWidth > 0
        };
      });
      if (!text.shown) throw new Error('All topics is not shown as text on the topic button');
      if (text.cut) throw new Error('All topics is cut while the model label still shows at 320px');
    });
    await shot(`topics-filtered-320-${scheme}`, '/', { ...phone, viewport: { width: 320, height: 640 }, scheme }, async page => {
      await choose(page);
      const overflow = await page.evaluate(() => {
        const bar = document.querySelector('#conversation-top header');
        return bar.scrollWidth - bar.clientWidth;
      });
      if (overflow > 0) throw new Error(`The header overflows by ${overflow}px at 320px`);
      // The model label gives way first: the topic's name may be cut
      // only once the label has no room left at all.
      const squeezed = await page.evaluate(() => {
        const name = document.querySelector('#topic-picker-current');
        const label = document.querySelector('#coordinator-settings');
        return name.scrollWidth > name.clientWidth && label && label.clientWidth > 0;
      });
      if (squeezed) throw new Error('The topic name is cut while the model label still shows at 320px');
    });
  }
}

await browser.close();

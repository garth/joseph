// Runs JavaScript in the page that a debug build of the Android app shows,
// over adb, and prints what it returns as JSON:
//
//   node dev/app-page.mjs 'return document.title'
//
// The code is the body of an async function, so it can await, and it needs
// a return to print anything. It reaches the test app only,
// io.github.garth.joseph.dev (joseph.debug.suffix=.dev), never the app in
// use. adb takes the device from ANDROID_SERIAL and its own server from
// ANDROID_ADB_SERVER_PORT.
import { execFileSync } from 'node:child_process';

const app = 'io.github.garth.joseph.dev';
const adb = (...args) => execFileSync('adb', args, { encoding: 'utf8' }).trim();
const body = process.argv[2];
if (!body) {
  console.error("Give the code to run, such as 'return location.href'");
  process.exit(2);
}

let pid;
try {
  pid = adb('shell', 'pidof', app);
} catch {
  console.error(`${app} is not running on the device`);
  process.exit(1);
}

let socket;
const port = adb('forward', 'tcp:0', `localabstract:webview_devtools_remote_${pid}`);
try {
  const pages = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
  const page = pages.find(p => p.type === 'page');
  if (!page) throw new Error('The app shows no page');
  socket = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    socket.onopen = resolve;
    socket.onerror = () => reject(new Error('The page refused the connection'));
  });
  const answer = new Promise((resolve, reject) => {
    socket.onmessage = event => resolve(JSON.parse(event.data));
    socket.onclose = () => reject(new Error('The page went away'));
    setTimeout(() => reject(new Error('No answer in 10 seconds: is the app in front?')), 10_000).unref();
  });
  socket.send(JSON.stringify({
    id: 1,
    method: 'Runtime.evaluate',
    params: { expression: `(async () => { ${body}\n})()`, awaitPromise: true, returnByValue: true },
  }));
  const { result, error } = await answer;
  if (error) throw new Error(error.message);
  if (result.exceptionDetails) {
    throw new Error(result.exceptionDetails.exception?.description || result.exceptionDetails.text);
  }
  console.log(JSON.stringify(result.result.value, null, 2));
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
} finally {
  if (socket) socket.onclose = null;
  socket?.close();
  adb('forward', '--remove', `tcp:${port}`);
}

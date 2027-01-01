/**
 * @file Tests of `updates.js` with a server on this machine and a stand-in for
 * Electron's `autoUpdater`: `node --test electron/updates.test.js`.
 */
const assert = require("node:assert");
const crypto = require("node:crypto");
const { EventEmitter } = require("node:events");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");
const updates = require("./updates.js");

const bytes = crypto.randomBytes(300_000);
const sha256 = crypto.createHash("sha256").update(bytes).digest("hex");

/**
 * An updater of build 15, and a site that sends `sent`.
 *
 * @param {import("node:test").TestContext} t
 * @param {{sent?: Buffer, bundle?: string, takes?: boolean}} [how] - `takes` is whether macOS accepts the build.
 */
async function setUp(t, { sent = bytes, bundle = "/Applications/Lunamux.app", takes = true } = {}) {
  const folder = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "lunamux-updates-")), "update");
  const site = http.createServer((_request, response) => response.end(sent));
  await new Promise((go) => site.listen(0, "127.0.0.1", go));
  const autoUpdater = new EventEmitter();
  autoUpdater.setFeedURL = ({ url }) => { autoUpdater.feed = url; };
  autoUpdater.checkForUpdates = async () => {
    const { url } = await (await fetch(autoUpdater.feed)).json();
    autoUpdater.got = Buffer.from(await (await fetch(url)).arrayBuffer());
    if (takes) autoUpdater.emit("update-downloaded");
    else autoUpdater.emit("error", new Error("not signed"));
  };
  const steps = [];
  const options = { autoUpdater, folder, own: 15, bundle, from: (url) => url.hostname === "127.0.0.1", changed: (s) => steps.push(s.step) };
  t.after(() => { site.close(); fs.rmSync(path.dirname(folder), { recursive: true, force: true }); });
  const build = { code: 16, url: `http://127.0.0.1:${site.address().port}/a.zip`, size: bytes.length, sha256 };
  return { up: updates(options), again: () => updates(options), build, folder, autoUpdater, steps };
}

test("a build is downloaded, checked, kept over a restart, and handed to macOS", async (t) => {
  const { up, again, build, autoUpdater, steps } = await setUp(t);
  await up.download(build);
  assert.equal(up.state().step, "ready");
  assert.equal(steps[0], "downloading");
  assert.equal(autoUpdater.feed, undefined, "macOS hears nothing before the restart is asked for");
  const next = again();
  assert.equal((await next.look(build)).step, "ready");
  assert.equal(await next.hand(), true);
  assert.deepEqual(autoUpdater.got, bytes);
  assert.equal(next.state().step, "restarting");
});

test("a server that would not stop leaves the build where it is, to be tried again", async (t) => {
  const { up, build } = await setUp(t);
  await up.download(build);
  await up.hand();
  up.back("server");
  assert.deepEqual([up.state().step, up.state().why], ["failed", "server"]);
  assert.equal(await up.hand(), true);
});

test("what is not what the website said is thrown away", async (t) => {
  const wrong = Buffer.from(bytes);
  wrong[7] ^= 1;
  for (const sent of [wrong, Buffer.concat([bytes, bytes]), bytes.subarray(1)]) {
    const { up, build, folder } = await setUp(t, { sent });
    await up.download(build);
    assert.equal(up.state().why, "damaged");
    assert.deepEqual(fs.readdirSync(folder), []);
  }
});

test("a build macOS refuses is thrown away, and one from elsewhere or no newer is never fetched", async (t) => {
  const { up, build, folder } = await setUp(t, { takes: false });
  await up.download(build);
  assert.equal(await up.hand(), false);
  assert.equal(up.state().why, "refused");
  assert.deepEqual(fs.readdirSync(folder), []);
  const { up: other } = await setUp(t);
  await other.download({ ...build, url: "https://example.com/a.zip" });
  await other.download({ ...build, code: 15 });
  assert.equal(other.state().step, "none");
});

test("an app that runs from its disk image says that it has to be moved", async (t) => {
  const { up, build } = await setUp(t, { bundle: "/Volumes/Lunamux/Lunamux.app" });
  await up.download(build);
  assert.equal(up.state().why, "place");
});

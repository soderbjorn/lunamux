/**
 * @file Lunamux — installs a new version of the Mac app from inside the app.
 *
 * The website's `versions.json` is the one thing that says there is a new
 * version (`NewsUpdatesBackingViewModel` in :client reads it). For the Mac it
 * also says where the .zip is, how large it is, and its checksum. This module
 * downloads that file when the person asks for it, checks it, and hands it to
 * Electron's own `autoUpdater` when they ask for the restart. macOS then checks
 * that it is signed by whoever signed the running app.
 *
 * Nothing goes to `autoUpdater` before the person asks for the restart: from
 * then on an ordinary quit would install it.
 *
 * Required from the Kotlin main process (`AppUpdates.kt` in :electron-main),
 * and copied from Omnivern's `updates.js`, so a fix there belongs here too.
 */
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const path = require("path");
const { Readable, Transform } = require("stream");
const { pipeline } = require("stream/promises");

/** No byte for this long, and the download has failed. */
const STALL = 60_000;
/** Larger is no app of ours. */
const LARGEST = 2_000_000_000;

/**
 * Creates the updater. Called once by `AppUpdates.kt` at startup.
 *
 * `step` in a state is one of `none`, `downloading`, `ready`, `restarting` and
 * `failed`; `why` (with `failed`) is one of `network`, `damaged`, `full`,
 * `refused`, `place` and `server`.
 *
 * @param {object} options
 * @param {Electron.AutoUpdater} options.autoUpdater - Electron's.
 * @param {string} options.folder - Where a download is kept, and nothing else is.
 * @param {number} options.own - This build's number.
 * @param {(url: URL) => boolean} options.from - Which addresses may be downloaded from.
 * @param {string} options.bundle - The path of the running app.
 * @param {(state: {step: string, code?: number, got?: number, size?: number, why?: string}) => void} options.changed -
 *   Told every new state.
 * @returns {{look: Function, download: Function, cancel: Function, hand: Function, back: Function, state: Function}}
 */
module.exports = function updates({ autoUpdater, folder, own, from, bundle, changed }) {
  let state = { step: "none" };
  let running = null;

  const say = (next) => { state = next; changed(state); };
  const fileOf = (one) => path.join(folder, `${one.code}.zip`);

  /** What the website said, or null for what is not to be followed. */
  function read(said) {
    try {
      const one = { code: Number(said.code), url: new URL(String(said.url)), size: Number(said.size), sha256: String(said.sha256).toLowerCase() };
      const good = Number.isSafeInteger(one.code) && one.code > own && Number.isSafeInteger(one.size) && one.size > 0 &&
        one.size <= LARGEST && /^[0-9a-f]{64}$/.test(one.sha256) && from(one.url);
      return good ? one : null;
    } catch { return null; }
  }

  /** Empties the folder, except for the file named `but`. */
  function clear(but) {
    let names = [];
    try { names = fs.readdirSync(folder); } catch { return; }
    for (const name of names) if (name !== but) fs.rmSync(path.join(folder, name), { recursive: true, force: true });
  }

  /** Whether the download of `one` is on disk and is exactly what the website said. */
  async function isWhole(one) {
    try {
      if (fs.statSync(fileOf(one)).size !== one.size) return false;
      const hash = crypto.createHash("sha256");
      await pipeline(fs.createReadStream(fileOf(one)), hash);
      return hash.digest("hex") === one.sha256;
    } catch { return false; }
  }

  let looked = null;
  /** What is newest now, or null. What was downloaded of it before is ready, and all else is thrown away. */
  async function look(said) {
    const one = said && read(said);
    const key = one ? `${one.code} ${one.sha256}` : "";
    if (looked === key || state.step === "restarting") return state;
    looked = key;
    if (running) running.abort("cancelled");
    clear(one && `${one.code}.zip`);
    const whole = one && await isWhole(one);
    if (looked === key) say(whole ? { step: "ready", code: one.code } : { step: "none" });
    return state;
  }

  /**
   * Downloads what the website said, checks its size and checksum, and says how far it has come.
   *
   * @param {{code: number, url: string, size: number, sha256: string}} said - From `versions.json`.
   */
  async function download(said) {
    const one = read(said);
    if (!one || running || state.step === "restarting") return;
    // An app that is run from its .dmg, or that macOS runs from a hidden copy because it was never moved, cannot be replaced.
    if (bundle.startsWith("/Volumes/") || bundle.includes("/AppTranslocation/")) return say({ step: "failed", code: one.code, why: "place" });
    const stop = new AbortController();
    running = stop;
    const progress = (got) => say({ step: "downloading", code: one.code, got, size: one.size });
    const part = `${fileOf(one)}.part`;
    let stalled;
    const alive = () => { clearTimeout(stalled); stalled = setTimeout(() => stop.abort("stalled"), STALL); };
    try {
      progress(0);
      clear(null);
      fs.mkdirSync(folder, { recursive: true });
      alive();
      const answer = await fetch(one.url, { signal: stop.signal, cache: "no-store" });
      // GitHub sends it on to where its files are. Never to a page that is not encrypted, and the checksum says the rest.
      if (one.url.protocol === "https:" && !answer.url.startsWith("https://")) throw new Error(`sent on to ${answer.url}`);
      if (!answer.ok) throw new Error(`the server answered ${answer.status}`);
      const hash = crypto.createHash("sha256");
      let got = 0, told = Date.now();
      const count = new Transform({
        transform(chunk, _encoding, done) {
          alive();
          got += chunk.length;
          hash.update(chunk);
          if (Date.now() - told > 200) { told = Date.now(); progress(got); }
          done(got > one.size ? Object.assign(new Error("more came than was said"), { damaged: true }) : null, chunk);
        },
      });
      await pipeline(Readable.fromWeb(answer.body), count, fs.createWriteStream(part), { signal: stop.signal });
      if (got !== one.size || hash.digest("hex") !== one.sha256) throw Object.assign(new Error("not what was said"), { damaged: true });
      fs.renameSync(part, fileOf(one));
      say({ step: "ready", code: one.code });
    } catch (trouble) {
      fs.rmSync(part, { force: true });
      if (stop.signal.reason === "cancelled") say({ step: "none" });
      else {
        console.log(`==> Update: not downloaded (${stop.signal.reason === "stalled" ? "nothing came for a minute" : trouble})`);
        say({ step: "failed", code: one.code, why: trouble.damaged ? "damaged" : trouble.code === "ENOSPC" ? "full" : "network" });
      }
    } finally {
      clearTimeout(stalled);
      running = null;
    }
  }

  /** Stops a download that is under way; what had come of it is thrown away. */
  const cancel = () => { if (running) running.abort("cancelled"); };

  /**
   * Gives the download to macOS, which unpacks it and checks who signed it. True when the app can now be replaced:
   * `autoUpdater.quitAndInstall()` does it, and so does any quit.
   */
  async function hand() {
    if (state.step !== "ready" && !(state.step === "failed" && state.why === "server")) return false;
    const code = state.code;
    say({ step: "restarting", code });
    // `autoUpdater` only takes an address, so the file is served to it, under a name that nobody else can guess.
    const secret = `/${crypto.randomBytes(24).toString("hex")}`;
    const server = http.createServer((request, response) => {
      if (request.url === secret) {
        response.setHeader("Content-Type", "application/json");
        return response.end(JSON.stringify({ url: `http://127.0.0.1:${server.address().port}${secret}.zip` }));
      }
      if (request.url !== `${secret}.zip`) return response.writeHead(404).end();
      const file = path.join(folder, `${code}.zip`);
      response.writeHead(200, { "Content-Type": "application/zip", "Content-Length": fs.statSync(file).size });
      fs.createReadStream(file).on("error", () => response.destroy()).pipe(response);
    });
    let settle;
    const heard = new Promise((resolve, reject) => { settle = { resolve, reject }; });
    const refused = (trouble) => settle.reject(trouble);
    const late = setTimeout(() => refused(new Error("macOS did not answer")), 300_000);
    try {
      await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
      autoUpdater.once("update-downloaded", settle.resolve);
      autoUpdater.on("error", refused);
      autoUpdater.setFeedURL({ url: `http://127.0.0.1:${server.address().port}${secret}` });
      autoUpdater.checkForUpdates();
      await heard;
      return true;
    } catch (trouble) {
      heard.catch(() => {});
      console.log(`==> Update: macOS did not take it (${trouble})`);
      clear(null);
      say({ step: "failed", code, why: "refused" });
      return false;
    } finally {
      clearTimeout(late);
      autoUpdater.removeListener("update-downloaded", settle.resolve);
      server.close();
      server.closeAllConnections();
      // Later trouble is only written down: an "error" that nobody listens for would end the app.
      autoUpdater.removeListener("error", refused);
      autoUpdater.on("error", (trouble) => console.log(`==> Update: ${trouble}`));
    }
  }

  /**
   * The restart was not carried through, because the background server would not
   * stop. The download is still good and macOS still has it, so it says why and
   * the person can try again.
   *
   * @param {string} why - What {@link changed} is told.
   */
  function back(why) {
    if (state.step === "restarting") say({ step: "failed", code: state.code, why });
  }

  return { look, download, cancel, hand, back, state: () => state };
};

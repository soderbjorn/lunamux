/**
 * The website and the storage for `scripts/try-update.sh`, on this Mac only: `versions.json`, `news.json`
 * and the new version, which comes whole, slowly, damaged or only in part.
 *
 * Usage: node scripts/try-update-site.mjs <port> <folder> <works|slow|breaks|damaged|unsigned>
 */
import { createHash } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";

const [port, folder, how] = process.argv.slice(2);
const at = `http://127.0.0.1:${port}`;
const bytes = fs.readFileSync(path.join(folder, how === "unsigned" ? "unsigned.zip" : "new.zip"));
const sha256 = createHash("sha256").update(bytes).digest("hex");

const versions = {
  schemaVersion: 1,
  platforms: {
    mac: {
      latestVersionCode: 2, latestVersionName: "0.2.0", url: "https://lunamux.dev/#/download", notes: "https://lunamux.dev/#/versions-macos",
      download: { url: `${at}/new.zip`, size: bytes.length, sha256 },
    },
  },
};

// Made up, to see how news looks: short and long, with a link and without, with a date and without.
const news = {
  schemaVersion: 1,
  items: [
    { id: "try-1", active: true, date: "2026-12-30", title: "Lunamux can update itself", body: "When there is a new version, a line at the top says so. You choose when to download it, and when to restart." },
    { id: "try-2", active: true, date: "2026-07-28", title: "Lunamux 1.10.0 for Mac is out", body: "You can now download the latest Lunamux release, which gives you a small UI facelift, new light-mode themes, and many mixed improvements and fixes.", url: "https://lunamux.dev/#/versions-macos" },
    { id: "try-3", active: true, title: "Thank you for trying Lunamux", body: "This one has no date and no link." },
  ],
};

/**
 * Sends the new version, in the way that was asked for.
 *
 * @param {http.ServerResponse} response where it goes.
 * @returns {Promise<void>} done when all of it is sent, or the connection was dropped on purpose.
 */
const give = async (response) => {
  response.writeHead(200, { "Content-Type": "application/zip", "Content-Length": bytes.length });
  const steps = how === "slow" ? 240 : how === "breaks" ? 40 : 20;
  const size = Math.ceil(bytes.length / steps);
  for (let n = 0; n < steps && !response.destroyed; n++) {
    if (how === "breaks" && n === steps / 2) return void response.destroy();
    const part = Buffer.from(bytes.subarray(n * size, (n + 1) * size));
    if (how === "damaged" && n === 3) part[0] ^= 0xff;
    response.write(part);
    await new Promise((go) => setTimeout(go, how === "slow" ? 250 : 100));
  }
  response.end();
};

http.createServer((request, response) => {
  if (request.url === "/new.zip") return void give(response);
  const said = { "/versions.json": versions, "/news.json": news }[request.url];
  response.writeHead(said ? 200 : 404, { "Content-Type": "application/json" }).end(said ? JSON.stringify(said) : "");
}).listen(Number(port), "127.0.0.1");

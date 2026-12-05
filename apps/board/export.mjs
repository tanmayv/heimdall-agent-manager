import { randomBytes } from "node:crypto";
import { chromium } from "playwright-core";
import { BoardError } from "./compact.mjs";

const lifetimeMs = 2 * 60 * 1000;
const maxFileBytes = 15 * 1024 * 1024;
const maxStoredBytes = 32 * 1024 * 1024;

// Each render owns an isolated browser, with no account session or access to user tabs.
export function createBoardExporter({ snapshot, origin }) {
  const files = new Map();
  let busy = false;

  function prune() {
    const now = Date.now();
    for (const [id, file] of files) if (file.expires <= now) files.delete(id);
  }

  async function exportPng(input) {
    if (Object.keys(input).some((key) => !["op", "frame", "format", "rev"].includes(key)) ||
        (input.format !== undefined && input.format !== "png")) {
      throw new BoardError(400, "Expected a PNG export with optional frame and revision");
    }
    const captured = snapshot(input);
    if (!captured.elements.length) throw new BoardError(404, "No visible elements to export");
    if (busy) throw new BoardError(429, "Another Board export is running");
    busy = true;
    let browser;
    let deadline;
    try {
      browser = await chromium.launch({
        headless: true,
        executablePath: process.env.BOARD_BROWSER_EXECUTABLE || undefined,
        timeout: 8000,
      });
      deadline = setTimeout(() => void browser.close().catch(() => {}), 20_000);
      const page = await browser.newPage({ viewport: { width: 1024, height: 768 } });
      const base = origin();
      // The renderer needs only its own assets and bundled fonts.
      await page.route("**/*", (route) => {
        const url = new URL(route.request().url());
        return url.origin === base ? route.continue() : route.abort();
      });
      await page.goto(base + "/export.html", { waitUntil: "load", timeout: 8000 });
      await page.waitForFunction(() => typeof window.renderBoardExport === "function", null, { timeout: 8000 });
      const rendered = await page.evaluate((value) => window.renderBoardExport(value), captured);
      const data = Buffer.from(rendered.data, "base64");
      if (data.length > maxFileBytes) throw new BoardError(413, "Board PNG is too large");
      prune();
      let storedBytes = [...files.values()].reduce((sum, file) => sum + file.data.length, 0);
      while (files.size >= 8 || storedBytes + data.length > maxStoredBytes) {
        const oldest = files.keys().next().value;
        storedBytes -= files.get(oldest).data.length;
        files.delete(oldest);
      }
      const id = randomBytes(24).toString("hex");
      const expires = Date.now() + lifetimeMs;
      files.set(id, { data, expires, rev: captured.rev });
      return { rev: captured.rev, ...(captured.frame ? { frame: captured.frame } : {}),
        width: rendered.width, height: rendered.height, file: `api/exports/${id}.png`, expires };
    } catch (error) {
      if (error instanceof BoardError) throw error;
      console.error("Board PNG renderer unavailable:", error.name);
      throw new BoardError(503, "PNG rendering unavailable. Check the Board browser installation and retry.");
    } finally {
      clearTimeout(deadline);
      if (browser) await browser.close().catch(() => {});
      busy = false;
    }
  }

  function get(id) {
    prune();
    return /^[a-f0-9]{48}$/.test(id) ? files.get(id) : undefined;
  }

  return { exportPng, get };
}

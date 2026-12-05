import { randomInt, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import express from "express";
import { WebSocket, WebSocketServer } from "ws";
import { BoardError, createCompactBoard } from "./compact.mjs";
import { createBoardExporter } from "./export.mjs";
import { createCheckpoint, deletionTimes, idleMs } from "./checkpoint.mjs";

const maxEditBytes = 1024 * 1024;
const maxSceneBytes = 4 * 1024 * 1024;
// A freshly connected peer may need one full snapshot plus queued deltas.
const maxBufferedBytes = maxSceneBytes + maxEditBytes;
const dir = resolve(process.env.BOARD_DATA ?? ".board-data");
const path = resolve(dir, "scene.json");
mkdirSync(dir, { recursive: true, mode: 0o700 });

let scene = { revision: 0, elements: [] };
try {
  scene = JSON.parse(readFileSync(path, "utf8"));
  if (!Number.isSafeInteger(scene.revision) || !Array.isArray(scene.elements)) {
    throw new Error("Invalid saved Board scene");
  }
} catch (error) {
  if (error.code !== "ENOENT") throw error;
}

scene.generation ??= 0;
if (!Number.isSafeInteger(scene.generation) || scene.generation < 0) throw new Error("Invalid Board generation");
scene.deletedAt = deletionTimes(scene.elements, scene.deletedAt);
const sceneView = () => ({ revision: scene.revision, generation: scene.generation, elements: scene.elements });
let lastEdit = Date.now();

const app = express();
app.disable("x-powered-by");
const server = createServer(app);
const sockets = new WebSocketServer({ noServer: true, maxPayload: maxEditBytes });
const waiting = new Set();
const focusWaiting = new Set();
const focusEpoch = randomUUID();
let focusSequence = 0;
let focus = null;
let focusTimer;
const focusCursor = () => `${focusEpoch}:${focusSequence}`;
const focusState = () => ({ cursor: focusCursor(), focus });
function publishFocus(value) {
  clearTimeout(focusTimer);
  focus = value;
  focusSequence++;
  const message = JSON.stringify({ type: "focus", ...focusState() });
  for (const peer of sockets.clients) send(peer, message);
  for (const notify of focusWaiting) notify();
  if (value) focusTimer = setTimeout(() => publishFocus(null), value.expires - Date.now());
}
function focusOperation(input) {
  const target = compact.resolveTarget(input);
  publishFocus({ source: "agent", kind: input.op, target, expires: Date.now() + 5000 });
  return { ok: true };
}
function userFocus(input) {
  if (Object.keys(input).some((key) => !["type", "ids"].includes(key)) ||
      !Array.isArray(input.ids) || input.ids.length > 8 ||
      input.ids.some((id) => typeof id !== "string" || !elementId.test(id)) ||
      new Set(input.ids).size !== input.ids.length) {
    throw new BoardError(400, "Expected up to eight distinct focus IDs");
  }
  const targets = input.ids.map((id) => compact.resolveTarget({ id }));
  publishFocus(targets.length ? {
    source: "user", kind: "circle", expires: Date.now() + 15000,
    ...(targets.length === 1 ? { target: targets[0] } : { choices: targets }),
  } : null);
}
const elementId = /^[A-Za-z0-9_-]{1,128}$/;
const unsupported = new Set(["image", "embeddable", "iframe"]);
const compact = createCompactBoard({ readScene: () => scene, editScene: (patches) => commit(patches, true, scene.generation) });
const exporter = createBoardExporter({
  origin: () => `http://127.0.0.1:${server.address().port}`,
  snapshot: (input) => {
    if (input.rev !== undefined && (!Number.isSafeInteger(input.rev) || input.rev < 0)) {
      throw new BoardError(400, "Invalid revision");
    }
    if (input.rev !== undefined && input.rev !== scene.revision) {
      throw new BoardError(409, "Board revision changed", { rev: scene.revision });
    }
    let elements = scene.elements.filter((element) => !element.isDeleted);
    if (input.frame !== undefined) {
      if (typeof input.frame !== "string" || !elementId.test(input.frame)) {
        throw new BoardError(400, "Export frame must be a stable ID");
      }
      const frame = elements.find((element) => element.id === input.frame &&
        ["frame", "magicframe"].includes(element.type));
      if (!frame) throw new BoardError(404, "Frame not found");
      if (frame.width <= 0 || frame.height <= 0 || frame.angle) {
        throw new BoardError(400, "Export requires an unrotated frame with positive dimensions");
      }
      const scoped = compact.operate({ op: "snapshot", frame: frame.id, format: "raw" });
      elements = [frame, ...scoped.elements];
    }
    if (elements.some((element) => ![element.x, element.y, element.width, element.height]
      .every((value) => Number.isFinite(value) && Math.abs(value) <= 10_000_000))) {
      throw new BoardError(400, "Drawing bounds exceed export limits");
    }
    // Freeze the revision before any asynchronous browser work.
    return JSON.parse(JSON.stringify({ rev: scene.revision, frame: input.frame, elements }));
  },
});

server.on("upgrade", (request, socket, head) => {
  if (request.url !== "/api/live") return socket.destroy();
  sockets.handleUpgrade(request, socket, head, (peer) => sockets.emit("connection", peer));
});

function send(peer, message) {
  if (peer.readyState !== WebSocket.OPEN) return;
  if (peer.bufferedAmount + Buffer.byteLength(message) > maxBufferedBytes) {
    peer.terminate();
    return;
  }
  peer.send(message);
}

function save(next) {
  const saved = JSON.stringify(next);
  if (Buffer.byteLength(saved) > maxSceneBytes) throw new Error("Board is full");
  writeFileSync(path + ".tmp", saved, { mode: 0o600 });
  renameSync(path + ".tmp", path);
}

function compactIfIdle() {
  if (Date.now() - lastEdit < idleMs) return;
  try {
    const checkpoint = createCheckpoint(scene);
    if (!checkpoint) return;
    save(checkpoint.next);
    scene = checkpoint.next;
    compact.resetHistory();
    const message = JSON.stringify({ type: "snapshot", checkpoint: true, ...sceneView() });
    for (const peer of sockets.clients) send(peer, message);
    for (const notify of waiting) notify();
    console.log(JSON.stringify({ event: "checkpoint", revision: scene.revision,
      generation: scene.generation, removed: checkpoint.removed, reclaimedBytes: checkpoint.reclaimedBytes }));
  } catch (error) {
    console.error("Board checkpoint failed:", error.message);
  }
}
// Also discovers tombstones that age out while nobody is editing.
setInterval(compactIfIdle, 30_000).unref();
setTimeout(compactIfIdle, idleMs).unref();

// `fits` maps element IDs to the "version:nonce" a browser text-size correction
// was measured from. Such a correction applies only on top of exactly that
// version, so it can never replace a newer or concurrent edit.
function commit(changes, fromAgent = false, generation, fits) {
  if ((generation !== undefined || scene.generation > 0) && generation !== scene.generation) {
    throw new BoardError(409, "Board checkpoint changed. Read the scene again before editing.",
      { reset: true, generation: scene.generation });
  }
  if (!Array.isArray(changes)) throw new Error("elements must be an array");
  if (fits !== undefined && (fits === null || typeof fits !== "object" || Array.isArray(fits) ||
      Object.values(fits).some((value) => typeof value !== "string" || value.length > 40))) {
    throw new Error("Expected text corrections as element versions");
  }
  const elements = new Map(scene.elements.map((element) => [element.id, element]));
  const applied = [];
  const deletedAt = new Map(Object.entries(scene.deletedAt));
  for (let element of changes) {
    if (!element || !elementId.test(element.id ?? "") ||
        typeof element.type !== "string" || unsupported.has(element.type)) {
      throw new Error("Expected supported Excalidraw elements with stable IDs");
    }
    const current = elements.get(element.id);
    if (!fromAgent && fits && Object.hasOwn(fits, element.id) &&
        fits[element.id] !== `${current?.version}:${current?.versionNonce}`) continue;
    if (fromAgent) {
      if (element.baseVersion !== (current?.version ?? 0) ||
          (current && element.baseNonce !== current.versionNonce)) {
        throw new Error("Scene changed. Read it again and retry with the latest baseVersion and baseNonce.");
      }
      const { baseVersion, baseNonce, ...patch } = element;
      element = {
        ...current,
        ...patch,
        version: baseVersion + 1,
        versionNonce: randomInt(1, 2 ** 31),
        updated: Date.now(),
      };
    }
    if (!Number.isSafeInteger(element.version) || element.version < 1 ||
        !Number.isSafeInteger(element.versionNonce) ||
        ![element.x, element.y, element.width, element.height].every(Number.isFinite)) {
      throw new Error("Expected a valid Excalidraw element");
    }
    if (current && (element.version < current.version ||
        (element.version === current.version && element.versionNonce >= current.versionNonce))) continue;
    if (element.isDeleted) {
      if (!current?.isDeleted) deletedAt.set(element.id, Date.now());
    } else deletedAt.delete(element.id);
    elements.set(element.id, element);
    applied.push(element);
  }
  if (applied.length === 0) return scene;

  const next = { revision: scene.revision + 1, generation: scene.generation,
    elements: [...elements.values()], deletedAt: Object.fromEntries(deletedAt) };
  save(next);
  lastEdit = Date.now();
  const previous = scene;
  scene = next;
  compact.remember(previous, next, applied);
  if (focus?.target && !scene.elements.some((element) =>
      element.id === focus.target.id && !element.isDeleted)) publishFocus(null);
  const message = JSON.stringify({ type: "change", revision: scene.revision, generation: scene.generation,
    ...(fromAgent ? { origin: "agent" } : {}), elements: applied });
  for (const peer of sockets.clients) send(peer, message);
  for (const notify of waiting) notify();
  return scene;
}

sockets.on("connection", (peer) => {
  peer.on("error", () => peer.terminate());
  send(peer, JSON.stringify({ type: "snapshot", ...sceneView() }));
  send(peer, JSON.stringify({ type: "focus", ...focusState() }));
  peer.on("message", (data, binary) => {
    if (binary) return peer.close(1003, "Expected JSON");
    try {
      const input = JSON.parse(data);
      if (input?.type === "focus") {
        try {
          userFocus(input);
        } catch (error) {
          publishFocus(null);
          throw error;
        }
        return;
      }
      const { elements, generation, fits } = input;
      commit(elements, false, generation, fits);
      // The sender also gets the authoritative form when its update loses a race.
      const ids = new Set(elements.map((element) => element.id));
      send(peer, JSON.stringify({
        type: "ack",
        revision: scene.revision,
        generation: scene.generation,
        elements: scene.elements.filter((element) => ids.has(element.id)),
      }));
    } catch (error) {
      send(peer, JSON.stringify({ type: "error", message: error.message, ...(error.details ?? {}) }));
      send(peer, JSON.stringify({ type: "snapshot", ...sceneView() }));
    }
  });
});

app.get("/healthz", (_request, response) => response.send("ok"));
app.use("/api", (_request, response, next) => {
  response.set("Cache-Control", "no-store");
  next();
});
function waitForChange(response, value, listeners = waiting) {
  const notify = () => {
    cleanup();
    response.json(value());
  };
  const cleanup = () => {
    clearTimeout(timer);
    listeners.delete(notify);
  };
  const timer = setTimeout(notify, 15_000);
  listeners.add(notify);
  response.once("close", cleanup);
}
app.get("/api/scene", (request, response) => {
  const after = Number(request.query.after ?? -1);
  if (after !== scene.revision) return response.json(sceneView());
  waitForChange(response, sceneView);
});
app.post("/api/board", express.json({ limit: 16 * 1024 }), async (request, response, next) => {
  try {
    if (request.body?.op === "export") return response.json(await exporter.exportPng(request.body));
    const input = request.body;
    if (input?.op === "point" || input?.op === "circle") {
      return response.json(focusOperation(input));
    }
    if (input?.op === "focus") {
      if (Object.keys(input).some((key) => !["op", "after"].includes(key)) ||
          (input.after !== undefined && (typeof input.after !== "string" || input.after.length > 80))) {
        throw new BoardError(400, "Expected focus with an optional cursor");
      }
      if (input.after !== focusCursor()) return response.json(focusState());
      return waitForChange(response, focusState, focusWaiting);
    }
    if (request.body?.op !== "watch") return response.json(compact.operate(request.body));
    const watch = compact.normalizeWatch(request.body);
    const changes = compact.getChanges(watch);
    if (watch.after === undefined || watch.after !== changes.rev || changes.reset) {
      return response.json(changes);
    }
    waitForChange(response, () => compact.getChanges(watch));
  } catch (error) {
    if (error instanceof BoardError) {
      return response.status(error.status).json({ error: error.message, ...error.details });
    }
    next(error);
  }
});
app.get("/api/exports/:file", (request, response) => {
  const match = /^([a-f0-9]{48})\.png$/.exec(request.params.file);
  const file = match && exporter.get(match[1]);
  if (!file) return response.status(404).json({ error: "Export not found or expired" });
  response.set({
    "Content-Type": "image/png",
    "Content-Disposition": `inline; filename="board-${file.rev}.png"`,
    "X-Content-Type-Options": "nosniff",
  });
  response.send(file.data);
});
app.post("/api/scene", express.json({ limit: maxEditBytes }), (request, response) => {
  try {
    commit(request.body?.elements, true, request.body?.generation);
    response.json(sceneView());
  } catch (error) {
    response.status(error.status ?? 400).json({ error: error.message, ...(error.details ?? {}) });
  }
});
app.use("/api/board", (error, _request, response, _next) => {
  if (error.type === "entity.too.large") return response.status(413).json({ error: "Board request is too large" });
  if (error.type === "entity.parse.failed") return response.status(400).json({ error: "Invalid JSON" });
  console.error("Board operation failed:", error);
  return response.status(500).json({ error: "Board operation failed" });
});
const fontDir = new URL("./node_modules/@excalidraw/excalidraw/dist/prod/fonts/", import.meta.url);
app.use("/excalidraw-assets/fonts", express.static(fileURLToPath(fontDir)));
app.use(express.static(fileURLToPath(new URL("./dist/", import.meta.url))));
server.listen(Number(process.env.PORT ?? 3333), "127.0.0.1");

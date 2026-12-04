import { randomInt } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import express from "express";
import { WebSocket, WebSocketServer } from "ws";

const maxBytes = 1024 * 1024;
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

const app = express();
app.disable("x-powered-by");
const server = createServer(app);
const sockets = new WebSocketServer({ noServer: true, maxPayload: maxBytes });
const waiting = new Set();
const elementId = /^[A-Za-z0-9_-]{1,128}$/;
const unsupported = new Set(["image", "embeddable", "iframe"]);

server.on("upgrade", (request, socket, head) => {
  if (request.url !== "/api/live") return socket.destroy();
  sockets.handleUpgrade(request, socket, head, (peer) => sockets.emit("connection", peer));
});

function send(peer, message) {
  if (peer.readyState !== WebSocket.OPEN) return;
  if (peer.bufferedAmount > maxBytes) {
    peer.terminate();
    return;
  }
  peer.send(message);
}

function commit(changes, fromAgent = false) {
  if (!Array.isArray(changes)) throw new Error("elements must be an array");
  const elements = new Map(scene.elements.map((element) => [element.id, element]));
  const applied = [];
  for (let element of changes) {
    if (!element || !elementId.test(element.id ?? "") ||
        typeof element.type !== "string" || unsupported.has(element.type)) {
      throw new Error("Expected supported Excalidraw elements with stable IDs");
    }
    const current = elements.get(element.id);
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
    elements.set(element.id, element);
    applied.push(element);
  }
  if (applied.length === 0) return scene;

  const next = { revision: scene.revision + 1, elements: [...elements.values()] };
  const saved = JSON.stringify(next);
  if (Buffer.byteLength(saved) > maxBytes) throw new Error("Board is full");
  writeFileSync(path + ".tmp", saved, { mode: 0o600 });
  renameSync(path + ".tmp", path);
  scene = next;
  const message = JSON.stringify({ type: "change", revision: scene.revision, elements: applied });
  for (const peer of sockets.clients) send(peer, message);
  for (const notify of waiting) notify();
  return scene;
}

sockets.on("connection", (peer) => {
  peer.on("error", () => peer.terminate());
  send(peer, JSON.stringify({ type: "snapshot", ...scene }));
  peer.on("message", (data, binary) => {
    if (binary) return peer.close(1003, "Expected JSON");
    try {
      const { elements } = JSON.parse(data);
      commit(elements);
      // The sender also gets the authoritative form when its update loses a race.
      const ids = new Set(elements.map((element) => element.id));
      send(peer, JSON.stringify({
        type: "ack",
        revision: scene.revision,
        elements: scene.elements.filter((element) => ids.has(element.id)),
      }));
    } catch (error) {
      send(peer, JSON.stringify({ type: "error", message: error.message }));
      send(peer, JSON.stringify({ type: "snapshot", ...scene }));
    }
  });
});

app.get("/healthz", (_request, response) => response.send("ok"));
app.use("/api", (_request, response, next) => {
  response.set("Cache-Control", "no-store");
  next();
});
app.get("/api/scene", (request, response) => {
  const after = Number(request.query.after ?? -1);
  if (after !== scene.revision) return response.json(scene);

  const notify = () => {
    cleanup();
    response.json(scene);
  };
  const cleanup = () => {
    clearTimeout(timer);
    waiting.delete(notify);
  };
  const timer = setTimeout(notify, 15_000);
  waiting.add(notify);
  response.once("close", cleanup);
});
app.post("/api/scene", express.json({ limit: maxBytes }), (request, response) => {
  try {
    response.json(commit(request.body?.elements, true));
  } catch (error) {
    response.status(400).json({ error: error.message });
  }
});
const fontDir = new URL("./node_modules/@excalidraw/excalidraw/dist/prod/fonts/", import.meta.url);
app.use("/excalidraw-assets/fonts", express.static(fileURLToPath(fontDir)));
app.use(express.static(fileURLToPath(new URL("./dist/", import.meta.url))));
server.listen(Number(process.env.PORT ?? 3333), "127.0.0.1");

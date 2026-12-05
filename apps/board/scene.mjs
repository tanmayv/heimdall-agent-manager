import { readFile, readdir } from "node:fs/promises";
import { join } from "node:path";

const service = process.env.NINJY_SVC_BOARD_URL;
if (!service) throw new Error("Run the scene script through Ninjy Apps");
const inputs = JSON.parse(await readFile(process.env.NINJY_INPUTS, "utf8"));
const action = inputs.action ?? "read";
const endpoint = new URL("/api/scene", service);

async function request(url, options, timeoutMs = 20_000) {
  const response = await fetch(url, { ...options, signal: AbortSignal.timeout(timeoutMs) });
  const result = await response.json();
  if (!response.ok) {
    const { error, ...details } = result;
    console.error(JSON.stringify({ error: error ?? `HTTP ${response.status}`, ...details }));
    process.exit(1);
  }
  return result;
}

async function inputDocument() {
  const dir = process.env.INPUT_EDIT;
  if (!dir) throw new Error("Pass a JSON file in the edit input");
  const files = await readdir(dir);
  if (files.length !== 1) throw new Error("Pass exactly one JSON file");
  return JSON.parse(await readFile(join(dir, files[0]), "utf8"));
}

function post(body) {
  return {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  };
}

if (action === "compact") {
  const body = await inputDocument();
  const board = new URL("/api/board", service);
  if (body.op !== "watch" && body.op !== "focus") {
    console.log(JSON.stringify(await request(board, post(body), body.op === "export" ? 35_000 : 20_000)));
  } else {
    const deadline = Date.now() + 60_000;
    let printedCursor = false;
    do {
      const result = await request(board, post(body));
      if (!printedCursor || result.reset || result.batches?.length || (body.op === "focus" && body.after !== result.cursor)) {
        console.log(JSON.stringify(result));
        printedCursor = true;
      }
      if (result.reset) break;
      body.after = body.op === "focus" ? result.cursor : result.rev;
      if (body.op !== "focus") body.generation = result.generation;
    } while (Date.now() < deadline);
  }
} else if (action === "edit") {
  console.log(JSON.stringify(await request(endpoint, post(await inputDocument()))));
} else if (action === "read" || action === "watch") {
  const deadline = Date.now() + 60_000;
  let revision = -1;
  do {
    const scene = await request(endpoint);
    if (scene.revision !== revision) console.log(JSON.stringify(scene));
    revision = scene.revision;
    endpoint.searchParams.set("after", revision);
  } while (action === "watch" && Date.now() < deadline);
} else {
  throw new Error("Expected read, edit, watch, or compact");
}

import { readFile, readdir } from "node:fs/promises";
import { join } from "node:path";

const service = process.env.NINJY_SVC_BOARD_URL;
if (!service) throw new Error("Run the scene script through Ninjy Apps");
const inputs = JSON.parse(await readFile(process.env.NINJY_INPUTS, "utf8"));
const action = inputs.action ?? "read";
const endpoint = new URL("/api/scene", service);

async function request(options) {
  const response = await fetch(endpoint, { ...options, signal: AbortSignal.timeout(20_000) });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error ?? `Board returned HTTP ${response.status}`);
  return result;
}

if (action === "edit") {
  const dir = process.env.INPUT_EDIT;
  if (!dir) throw new Error("Pass a JSON file in the edit input");
  const files = await readdir(dir);
  if (files.length !== 1) throw new Error("Pass exactly one JSON file");
  const edits = JSON.parse(await readFile(join(dir, files[0]), "utf8"));
  console.log(JSON.stringify(await request({
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(edits),
  })));
} else if (action === "read" || action === "watch") {
  const deadline = Date.now() + 60_000;
  let revision = -1;
  do {
    const scene = await request();
    if (scene.revision !== revision) console.log(JSON.stringify(scene));
    revision = scene.revision;
    endpoint.searchParams.set("after", revision);
  } while (action === "watch" && Date.now() < deadline);
} else {
  throw new Error("Expected read, edit, or watch");
}

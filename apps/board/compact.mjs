// Board API projections for agents. Browser synchronization keeps the original scene format.
export class BoardError extends Error {
  constructor(status, message, details) {
    super(message);
    this.status = status;
    this.details = details;
  }
}

const idPattern = /^[A-Za-z0-9_-]{1,128}$/;
const colorPattern = /^(?:#[0-9a-f]{3}|#[0-9a-f]{4}|#[0-9a-f]{6}|#[0-9a-f]{8}|transparent)$/i;
const isFrame = (element) => element?.type === "frame" || element?.type === "magicframe";
const rounded = (value) => Math.round(value * 100) / 100;
const geometry = ["x", "y", "width", "height"];
const fieldsByOp = {
  find: ["frame", "section", "type", "name", "bounds", "limit", "offset", "rev"],
  snapshot: ["frame", "section", "format", "rev"],
  set: ["frame", "section", "type", "name", "ids", "fill", "stroke", "label", "rev"],
  watch: ["frame", "section", "after"],
};

function validateFields(input, op) {
  const allowed = fieldsByOp[op];
  if (!allowed || !Array.isArray(allowed)) {
    throw new BoardError(400, "Expected find, snapshot, set, or watch");
  }
  const unexpected = Object.keys(input).find((key) => key !== "op" && key !== "generation" && !allowed.includes(key));
  if (unexpected) throw new BoardError(400, `Unknown ${op} field: ${unexpected}`);
}

function requireString(value, label, max = 128) {
  if (typeof value !== "string" || !value.trim() || value.length > max) {
    throw new BoardError(400, `${label} must be a non-empty string of up to ${max} characters`);
  }
  return value;
}

function integer(value, label, min, max = Number.MAX_SAFE_INTEGER) {
  if (!Number.isSafeInteger(value) || value < min || value > max) {
    throw new BoardError(400, `Invalid ${label}`);
  }
  return value;
}

function liveElements(scene) {
  return new Map(scene.elements.filter((element) => !element.isDeleted).map((element) => [element.id, element]));
}

function elementName(element, byId) {
  if (isFrame(element)) return typeof element.name === "string" ? element.name || undefined : undefined;
  if (typeof element.customData?.boardName === "string") return element.customData.boardName;
  if (element.type === "text") return typeof element.text === "string" ? element.text || undefined : undefined;
  const label = Array.isArray(element.boundElements)
    ? element.boundElements.find((item) => item?.type === "text") : undefined;
  const text = label && byId.get(label.id)?.text;
  return typeof text === "string" ? text || undefined : undefined;
}

function membersOf(element, byId) {
  const ids = new Set();
  for (let id = element.frameId; id && !ids.has(id); id = byId.get(id)?.frameId) {
    if (!isFrame(byId.get(id))) break;
    ids.add(id);
  }
  return ids;
}

function frameSelector(input, byId, required = false) {
  if (input.frame !== undefined && input.section !== undefined) {
    throw new BoardError(400, "Use frame or section, not both");
  }
  const selector = input.frame ?? input.section;
  if (selector === undefined && !required) return undefined;
  requireString(selector, "frame");
  // An explicit frame value can be an ID or a unique display name.
  const exact = input.section === undefined && byId.get(selector);
  if (isFrame(exact)) return exact;
  const candidates = [...byId.values()].filter((element) =>
    isFrame(element) && element.name === selector);
  if (candidates.length === 1) return candidates[0];
  if (!candidates.length) throw new BoardError(404, "Frame not found");
  throw new BoardError(409, "Frame name is ambiguous", { ids: candidates.slice(0, 8).map(({ id }) => id) });
}

function summary(element, byId, bounds = false) {
  const result = { id: element.id, type: element.type };
  if (element.frameId) result.frame = element.frameId;
  const name = elementName(element, byId);
  if (name !== undefined) result.name = name;
  if (bounds) {
    result.bounds = geometry.map((key) => rounded(element[key]));
    if (element.angle) result.angle = rounded(element.angle);
    if (element.strokeColor) result.stroke = element.strokeColor;
    if (element.backgroundColor && element.backgroundColor !== "transparent") {
      result.fill = element.backgroundColor;
    }
    if (element.type === "text" && element.text !== name) result.text = element.text;
  }
  return result;
}

export function createCompactBoard({ readScene, editScene }) {
  const history = [];
  const historyLimit = 256 * 1024;
  let historyBytes = 0;
  const types = new Set(["rectangle", "diamond", "ellipse", "arrow", "line", "freedraw",
    "text", "frame", "magicframe"]);

  function remember(previous, next, changed) {
    const before = liveElements(previous);
    const after = liveElements(next);
    const changes = changed.flatMap((element) => {
      const old = before.get(element.id);
      const current = after.get(element.id);
      if (!old && !current) return [];
      const affected = new Set([
        ...(old ? membersOf(old, before) : []),
        ...(current ? membersOf(current, after) : []),
      ]);
      if (isFrame(old) || isFrame(current)) affected.add(element.id);
      const beforeFrame = old?.frameId ?? null;
      const currentFrame = current?.frameId ?? null;
      const event = { id: element.id, op: !current ? "delete" : !old ? "add" :
        beforeFrame !== currentFrame ? "move" : "set" };
      if (current) {
        event.type = current.type;
        if (currentFrame) event.frame = currentFrame;
        const name = elementName(current, after);
        if (name !== undefined && (!old || name !== elementName(old, before))) {
          event.name = name.length > 80 ? name.slice(0, 79) + "…" : name;
        }
        if (!old || geometry.some((key) => current[key] !== old[key])) {
          event.bounds = geometry.map((key) => rounded(current[key]));
        }
      }
      if (event.op === "move") {
        event.from = beforeFrame;
        event.frame = currentFrame;
      }
      if (current && old && current.backgroundColor !== old.backgroundColor) {
        event.fill = current.backgroundColor;
      }
      if (current && old && current.strokeColor !== old.strokeColor) event.stroke = current.strokeColor;
      return [{ event, frames: [...affected] }];
    });
    const bytes = Buffer.byteLength(JSON.stringify(changes));
    history.push({ rev: next.revision, changes, bytes });
    historyBytes += bytes;
    while (history.length > 128 || historyBytes > historyLimit) {
      historyBytes -= history.shift().bytes;
    }
  }

  function getChanges(request) {
    const scene = readScene();
    const generation = scene.generation ?? 0;
    if (request.after === undefined) return { rev: scene.revision, generation };
    if ((request.generation !== undefined || generation > 0) && request.generation !== generation) {
      return { rev: scene.revision, generation, reset: true };
    }
    const after = integer(request.after, "cursor", 0);
    if (after > scene.revision ||
        (after < scene.revision && (history.length === 0 || history[0].rev > after + 1))) {
      return { rev: scene.revision, generation, reset: true };
    }
    const batches = history.filter(({ rev }) => rev > after).map(({ rev, changes }) => ({
      rev, changes: changes.filter(({ frames }) => !request.frame || frames.includes(request.frame))
        .map(({ event }) => event),
    })).filter(({ changes }) => changes.length);
    return { rev: scene.revision, generation, batches };
  }

  function normalizeWatch(input) {
    validateFields(input, "watch");
    const { id } = frameSelector(input, liveElements(readScene())) ?? {};
    if (input.after !== undefined) integer(input.after, "cursor", 0);
    if (input.generation !== undefined) integer(input.generation, "generation", 0);
    return { after: input.after, frame: id, generation: input.generation };
  }

  function operate(input) {
    if (!input || Array.isArray(input) || typeof input !== "object") {
      throw new BoardError(400, "Expected a Board operation object");
    }
    validateFields(input, input.op);
    const scene = readScene();
    if (input.generation !== undefined && integer(input.generation, "generation", 0) !== (scene.generation ?? 0)) {
      throw new BoardError(409, "Board checkpoint changed", { generation: scene.generation ?? 0, reset: true });
    }
    if (input.rev !== undefined && integer(input.rev, "revision", 0) !== scene.revision) {
      throw new BoardError(409, "Board revision changed", { rev: scene.revision });
    }
    const byId = liveElements(scene);
    const frame = frameSelector(input, byId, input.op === "snapshot");
    const inScope = (element) => !frame || membersOf(element, byId).has(frame.id);
    const requestedType = input.type === undefined ? undefined : requireString(input.type, "type");
    if (requestedType !== undefined && !types.has(requestedType)) {
      throw new BoardError(400, "Unknown element type");
    }
    const name = input.name === undefined ? undefined : requireString(input.name, "name", 256);
    const matches = (element) => inScope(element) &&
      (requestedType === undefined || element.type === requestedType) &&
      (name === undefined || elementName(element, byId) === name);
    const frameInfo = frame && { id: frame.id, name: frame.name ?? "" };

    if (input.op === "find") {
      const offset = input.offset === undefined ? 0 : integer(input.offset, "offset", 0);
      const limit = input.limit === undefined ? 25 : integer(input.limit, "limit", 1, 100);
      const items = [...byId.values()].filter(matches);
      const found = items.slice(offset, offset + limit).map((element) => summary(element, byId, input.bounds === true));
      return {
        rev: scene.revision, generation: scene.generation ?? 0, ...(frameInfo ? { frame: frameInfo } : {}), elements: found,
        ...(offset + limit < items.length ? { next: offset + limit } : {}),
      };
    }
    if (input.op === "snapshot") {
      if (input.format !== undefined && !["compact", "raw"].includes(input.format)) {
        throw new BoardError(400, "Expected snapshot format compact or raw");
      }
      const elements = [...byId.values()].filter(inScope);
      return input.format === "raw"
        ? { rev: scene.revision, generation: scene.generation ?? 0, frame, elements }
        : { rev: scene.revision, generation: scene.generation ?? 0, frame: summary(frame, byId, true), elements: elements.map((e) => summary(e, byId, true)) };
    }
    if (input.op !== "set") throw new BoardError(400, "Expected find, snapshot, or set");

    const values = {};
    for (const [field, target] of [["fill", "backgroundColor"], ["stroke", "strokeColor"]]) {
      if (!(field in input)) continue;
      if (typeof input[field] !== "string" || !colorPattern.test(input[field])) {
        throw new BoardError(400, `Invalid ${field} color`);
      }
      values[target] = input[field];
    }
    const rename = "label" in input ? requireString(input.label, "label", 80) : undefined;
    if (Object.keys(values).length === 0 && rename === undefined) {
      throw new BoardError(400, "Set requires fill, stroke, or label");
    }

    let targets;
    if (input.ids !== undefined) {
      if (!Array.isArray(input.ids) || input.ids.length < 1 || input.ids.length > 64 ||
          input.ids.some((id) => typeof id !== "string" || !idPattern.test(id)) ||
          new Set(input.ids).size !== input.ids.length) {
        throw new BoardError(400, "Set requires 1–64 distinct valid IDs");
      }
      if (requestedType !== undefined || name !== undefined) {
        throw new BoardError(400, "Use IDs or a selector, not both");
      }
      targets = input.ids.map((id) => {
        const element = byId.get(id);
        if (!element) throw new BoardError(404, "Element not found", { id });
        if (!inScope(element)) throw new BoardError(409, "Element is outside the requested frame", { id });
        return element;
      });
    } else {
      if (!frame && requestedType === undefined) {
        throw new BoardError(400, "Set requires IDs, a frame, or an explicit type");
      }
      targets = [...byId.values()].filter(matches);
      if (targets.length > 64) throw new BoardError(400, "Selector found more than 64 elements");
      if (!targets.length) throw new BoardError(404, "No matching elements");
      if (name !== undefined && targets.length > 1) {
        throw new BoardError(409, "Element name is ambiguous", { ids: targets.slice(0, 8).map(({ id }) => id) });
      }
    }

    const patches = targets.flatMap((element) => {
      const fields = Object.fromEntries(Object.entries(values).filter(([key, value]) => element[key] !== value));
      if (rename !== undefined && elementName(element, byId) !== rename) {
        if (isFrame(element)) fields.name = rename;
        else fields.customData = { ...element.customData, boardName: rename };
      }
      if (!Object.keys(fields).length) return [];
      return [{ id: element.id, type: element.type, baseVersion: element.version,
        baseNonce: element.versionNonce, ...fields }];
    });
    const next = patches.length ? editScene(patches) : scene;
    return { updated: patches.length, rev: next.revision, generation: next.generation ?? 0 };
  }

  function resolveTarget(input) {
    const allowed = ["op", "id", "name", "frame", "section"];
    const unexpected = Object.keys(input).find((key) => !allowed.includes(key));
    if (unexpected) throw new BoardError(400, `Unknown focus field: ${unexpected}`);
    const byId = liveElements(readScene());
    const frame = frameSelector(input, byId);
    let target;
    if (input.id !== undefined) {
      requireString(input.id, "id");
      if (!idPattern.test(input.id) || input.name !== undefined) {
        throw new BoardError(400, "Use a valid ID or name, not both");
      }
      target = byId.get(input.id);
      if (!target) throw new BoardError(404, "Element not found");
      if (frame && target.id !== frame.id && !membersOf(target, byId).has(frame.id)) {
        throw new BoardError(409, "Element is outside the requested frame");
      }
    } else if (input.name !== undefined) {
      const name = requireString(input.name, "name", 256);
      const candidates = [...byId.values()].filter((element) =>
        (!frame || membersOf(element, byId).has(frame.id)) && elementName(element, byId) === name);
      if (!candidates.length) throw new BoardError(404, "Element not found");
      if (candidates.length > 1) throw new BoardError(409, "Element name is ambiguous",
        { ids: candidates.slice(0, 8).map(({ id }) => id) });
      [target] = candidates;
    } else {
      target = frame;
      if (!target) throw new BoardError(400, "Focus requires an ID, name, or frame");
    }
    const result = summary(target, byId);
    if (result.name?.length > 80) result.name = result.name.slice(0, 79) + "…";
    return result;
  }

  return { operate, remember, normalizeWatch, getChanges, resolveTarget,
    resetHistory: () => { history.length = 0; historyBytes = 0; } };
}

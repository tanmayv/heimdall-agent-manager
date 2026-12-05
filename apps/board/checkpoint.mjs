// Server-owned deletion times survive restarts; legacy tombstones use their saved update time.
export const retentionMs = 10 * 60 * 1000;
export const idleMs = 5000;

export function deletionTimes(elements, previous = {}, now = Date.now()) {
  const times = new Map(Object.entries(previous));
  return Object.fromEntries(elements.filter((element) => element.isDeleted).map((element) => {
    const prior = times.get(element.id);
    const legacy = element.updated;
    const time = Number.isFinite(prior) && prior >= 0 && prior <= now ? prior
      : Number.isFinite(legacy) && legacy >= 0 && legacy <= now ? legacy : now;
    return [element.id, time];
  }));
}

export function createCheckpoint(scene, now = Date.now()) {
  const expired = new Set(scene.elements.filter((element) => element.isDeleted &&
    scene.deletedAt[element.id] <= now - retentionMs).map((element) => element.id));
  const expiredElements = scene.elements.filter((element) => expired.has(element.id));
  const expiredBytes = Buffer.byteLength(JSON.stringify(expiredElements));
  const beforeBytes = Buffer.byteLength(JSON.stringify(scene));
  if (expired.size === 0 || (expiredBytes < 256 * 1024 &&
      !(beforeBytes >= 3 * 1024 * 1024 && expiredBytes >= 64 * 1024))) return null;
  const elements = scene.elements.filter((element) => !expired.has(element.id));
  const next = {
    revision: scene.revision + 1,
    generation: scene.generation + 1,
    elements,
    deletedAt: Object.fromEntries(Object.entries(scene.deletedAt).filter(([id]) => !expired.has(id))),
  };
  if (!Number.isSafeInteger(next.generation) || !Number.isSafeInteger(next.revision)) {
    throw new Error("Board checkpoint counter exhausted");
  }
  return { next, removed: expired.size, reclaimedBytes: beforeBytes - Buffer.byteLength(JSON.stringify(next)) };
}

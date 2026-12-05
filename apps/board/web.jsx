import React, { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { Excalidraw, MainMenu, CaptureUpdateAction, getCommonBounds } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";
import "./board.css";
import { fitText, fontsReady, isText } from "./text.mjs";

const supported = (element) => !["image", "iframe", "embeddable"].includes(element.type);
const clock = (element) => `${element.version}:${element.versionNonce}`;
const newer = (a, b) => !b || a.version > b.version ||
  (a.version === b.version && a.versionNonce < b.versionNonce);

// The overlay receives only completed gestures. It never creates Excalidraw elements.
function Annotation({ api, onComplete }) {
  const [drag, setDrag] = useState(null);
  const start = useRef(null);
  function position(event) {
    const rect = event.currentTarget.getBoundingClientRect();
    return { x: event.clientX - rect.left, y: event.clientY - rect.top };
  }
  function finish(event) {
    if (!event.isPrimary || !start.current) return;
    const end = position(event);
    const first = start.current;
    start.current = null;
    setDrag(null);
    const rx = Math.abs(end.x - first.x) / 2;
    const ry = Math.abs(end.y - first.y) / 2;
    const cx = (end.x + first.x) / 2;
    const cy = (end.y + first.y) / 2;
    const state = api.getAppState();
    const rect = event.currentTarget.getBoundingClientRect();
    const inside = (x, y) => {
      const px = (x + state.scrollX) * state.zoom.value + state.offsetLeft - rect.left;
      const py = (y + state.scrollY) * state.zoom.value + state.offsetTop - rect.top;
      return ((px - cx) / rx) ** 2 + ((py - cy) / ry) ** 2 <= 1;
    };
    let candidates = rx < 6 || ry < 6 ? [] : api.getSceneElements().filter((element) => {
      if (element.isDeleted || !supported(element)) return false;
      const [x1, y1, x2, y2] = getCommonBounds([element]);
      return inside(x1, y1) && inside(x1, y2) && inside(x2, y1) && inside(x2, y2);
    });
    // A fully enclosed frame represents its members; bound text represents its shape.
    const enclosed = new Map(candidates.map((element) => [element.id, element]));
    candidates = candidates.filter((element) => {
      if (element.containerId && enclosed.has(element.containerId)) return false;
      const seen = new Set();
      for (let id = element.frameId; id && !seen.has(id); id = enclosed.get(id)?.frameId) {
        if (enclosed.has(id)) return false;
        seen.add(id);
      }
      return true;
    });
    onComplete(candidates.length > 8 ? [] : candidates.map(({ id }) => id), candidates.length);
  }
  return <svg className="annotation" data-debug-id="board-annotation"
    aria-label="Drag a circle around a shape or frame to share focus"
    onPointerDown={(event) => {
      if (!event.isPrimary || event.button !== 0) return;
      event.preventDefault();
      event.currentTarget.setPointerCapture(event.pointerId);
      start.current = position(event);
      setDrag({ first: start.current, end: start.current });
    }}
    onPointerMove={(event) => {
      if (event.isPrimary && start.current) setDrag({ first: start.current, end: position(event) });
    }}
    onPointerUp={finish}
    onPointerCancel={(event) => { if (event.isPrimary) { start.current = null; setDrag(null); } }}>
    {drag && <ellipse cx={(drag.first.x + drag.end.x) / 2} cy={(drag.first.y + drag.end.y) / 2}
      rx={Math.abs(drag.end.x - drag.first.x) / 2} ry={Math.abs(drag.end.y - drag.first.y) / 2} />}
  </svg>;
}

function Board() {
  const [api, setApi] = useState(null);
  const [canvasEpoch, setCanvasEpoch] = useState(0);
  const [status, setStatus] = useState("Connecting…");
  const [ready, setReady] = useState(false);
  const [notice, setNotice] = useState("");
  const [focus, setFocus] = useState(null);
  const [annotating, setAnnotating] = useState(false);
  const [marker, setMarker] = useState(null);
  const canvas = useRef(null);
  const socket = useRef(null);
  const observed = useRef(new Map());
  const hydrated = useRef(false);
  const generation = useRef(null);
  // Persisted text corrections awaiting send: ID -> { clock, base }.
  const fitBases = useRef(new Map());
  // Corrections this viewer sent: ID -> clock. The server may refuse one that lost
  // a race, so an incoming same-version edit must replace it.
  const sentFits = useRef(new Map());

  useEffect(() => {
    if (!api) return;
    let stopped = false;
    let retry;
    const render = (elements) => {
      const ordered = [...elements].sort((a, b) => a.index && b.index
        ? (a.index < b.index ? -1 : a.index > b.index ? 1 : 0)
        : Number(Boolean(a.index)) - Number(Boolean(b.index)));
      observed.current = new Map(ordered.map((element) => [element.id, clock(element)]));
      api.updateScene({ elements: ordered, captureUpdate: CaptureUpdateAction.NEVER });
    };
    // Fits incoming text to Excalidraw's measured bounds once its fonts are usable.
    // Display-only corrections keep the element's version, so they are never sent.
    // Agent-authored text is corrected once per version with a normal versioned
    // edit, which the server accepts only if nothing newer has landed.
    const persisted = new Set();
    function scheduleFit(ids, persist, peer, attempt = 0) {
      const byId = new Map(api.getSceneElementsIncludingDeleted().map((element) => [element.id, element]));
      const texts = ids.map((id) => byId.get(id)).filter(isText);
      if (!texts.length) return;
      const clocks = new Map(texts.map((element) => [element.id, clock(element)]));
      const expected = generation.current;
      fontsReady(texts).then((usable) => {
        if (stopped || socket.current !== peer || generation.current !== expected) return;
        if (!usable) {
          if (attempt < 3) setTimeout(() => scheduleFit(ids, persist, peer, attempt + 1), 500 * (attempt + 1));
          return;
        }
        const scene = new Map(api.getSceneElementsIncludingDeleted().map((element) => [element.id, element]));
        // Discard work for text that was edited, moved or deleted while fonts loaded.
        const current = [...clocks.keys()].map((id) => scene.get(id))
          .filter((element) => isText(element) && clocks.get(element.id) === clock(element));
        const { corrections, overflowing } = fitText(current, scene);
        if (overflowing.length) {
          setNotice(`${overflowing.length === 1 ? "A label is" : `${overflowing.length} labels are`} taller than ${overflowing.length === 1 ? "its shape" : "their shapes"}. Resize the shape to show all text.`);
        }
        if (!corrections.length) return;
        const fixed = corrections.map((element) => {
          const key = `${element.id}:${clock(element)}`;
          if (!persist || !hydrated.current || persisted.has(key)) return element;
          persisted.add(key);
          const saved = { ...element, version: element.version + 1,
            versionNonce: Math.floor(Math.random() * 2 ** 31), updated: Date.now() };
          fitBases.current.set(element.id, { clock: clock(saved), base: clock(element) });
          return saved;
        });
        for (const element of fixed) scene.set(element.id, element);
        // Display-only copies keep their clock in `observed`; persisted ones differ
        // from it, so the normal change handler sends exactly those.
        api.updateScene({ elements: [...scene.values()], captureUpdate: CaptureUpdateAction.NEVER });
      });
    }
    function connect() {
      const url = new URL("api/live", window.location.href);
      url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
      const peer = new WebSocket(url);
      socket.current = peer;
      peer.onmessage = ({ data }) => {
        if (stopped) return;
        const message = JSON.parse(data);
        if (message.type === "error") {
          setNotice(message.message);
          return;
        }
        if (message.type === "focus") {
          setMarker(null);
          setFocus(message.focus);
          if (!message.focus) setNotice((value) =>
            value.startsWith("Focus shared:") || value.startsWith("Several targets enclosed.")
              ? "Focus cleared." : value);
          if (message.focus?.source === "user") {
            setNotice(message.focus.choices
              ? "Several targets enclosed. Circle one shape or frame."
              : `Focus shared: ${message.focus.target.name ?? message.focus.target.id}`);
          }
          return;
        }
        if (message.type === "snapshot") {
          hydrated.current = false;
          const nextGeneration = message.generation ?? 0;
          if (generation.current !== null && generation.current !== nextGeneration) {
            generation.current = nextGeneration;
            setReady(false);
            setApi(null);
            setCanvasEpoch((value) => value + 1);
            setNotice("Board cleanup checkpoint: undo history and active gestures have been reset.");
            peer.close();
            return;
          }
          generation.current = nextGeneration;
          api.history.clear();
          render(message.elements);
          api.history.clear();
          scheduleFit(message.elements.filter(isText).map(({ id }) => id), false, peer);
          hydrated.current = true;
          setReady(true);
          setStatus("Live");
          return;
        }
        if (message.type !== "change" && message.type !== "ack") return;
        if ((message.generation ?? 0) !== generation.current) {
          hydrated.current = false;
          peer.close();
          return;
        }
        const elements = new Map(api.getSceneElementsIncludingDeleted()
          .filter(supported).map((element) => [element.id, element]));
        let changed = false;
        for (const element of message.elements) {
          const local = elements.get(element.id);
          const lostRace = local && sentFits.current.get(element.id) === clock(local) &&
            element.version >= local.version && clock(element) !== clock(local);
          if (lostRace) sentFits.current.delete(element.id);
          if (lostRace || newer(element, local)) {
            elements.set(element.id, element);
            changed = true;
          }
        }
        if (changed) {
          render(elements.values());
          scheduleFit(message.elements.filter(isText).map(({ id }) => id),
            message.origin === "agent", peer);
        }
      };
      peer.onclose = () => {
        if (stopped) return;
        hydrated.current = false;
        setFocus(null);
        setAnnotating(false);
        setReady(false);
        setStatus("Disconnected · reconnecting…");
        retry = setTimeout(connect, 1000);
      };
    }
    connect();
    return () => {
      stopped = true;
      hydrated.current = false;
      clearTimeout(retry);
      socket.current?.close();
    };
  }, [api]);

  function updateMarker() {
    const target = focus?.target && api?.getSceneElements().find((element) =>
      element.id === focus.target.id && !element.isDeleted);
    if (!target || !canvas.current || focus.expires <= Date.now()) {
      setMarker((value) => value === null ? value : null);
      return;
    }
    const [x1, y1, x2, y2] = getCommonBounds([target]);
    const state = api.getAppState();
    const rect = canvas.current.getBoundingClientRect();
    const value = {
      x: (x1 + state.scrollX) * state.zoom.value + state.offsetLeft - rect.left,
      y: (y1 + state.scrollY) * state.zoom.value + state.offsetTop - rect.top,
      width: (x2 - x1) * state.zoom.value, height: (y2 - y1) * state.zoom.value,
    };
    setMarker((old) => old && Object.keys(value).every((key) => value[key] === old[key]) ? old : value);
  }
  useEffect(() => {
    updateMarker();
    if (!focus) return;
    const timer = setTimeout(() => setFocus(null), Math.max(0, focus.expires - Date.now()));
    const observer = new ResizeObserver(updateMarker);
    if (canvas.current) observer.observe(canvas.current);
    return () => { clearTimeout(timer); observer.disconnect(); };
  }, [focus, api]);

  function shareFocus(ids, count) {
    if (socket.current?.readyState === WebSocket.OPEN) {
      socket.current.send(JSON.stringify({ type: "focus", ids }));
    }
    setAnnotating(false);
    if (!count) setNotice("No target fully enclosed. Focus cleared.");
    else if (count > 8) setNotice("Too many targets. Focus cleared; circle a smaller area.");
  }

  function publish(elements) {
    updateMarker();
    const peer = socket.current;
    if (!hydrated.current || peer?.readyState !== WebSocket.OPEN) return;
    const rejected = elements.some((element) => !element.isDeleted && !supported(element));
    if (rejected) setNotice("Images and embeds aren’t shared in this prototype.");
    const edited = elements.filter((element) => supported(element) &&
      clock(element) !== observed.current.get(element.id));
    if (!edited.length) return;
    const fits = {};
    for (const element of edited) {
      observed.current.set(element.id, clock(element));
      const fit = fitBases.current.get(element.id);
      fitBases.current.delete(element.id);
      if (fit?.clock === clock(element)) {
        fits[element.id] = fit.base;
        sentFits.current.set(element.id, fit.clock);
      }
    }
    peer.send(JSON.stringify({ elements: edited, generation: generation.current,
      ...(Object.keys(fits).length ? { fits } : {}) }));
  }

  return (
    <main className="board" onKeyDownCapture={(event) => {
      if (event.key === "Escape") { setAnnotating(false); setNotice(""); }
    }}>
      <header className="board-bar">
        <div className="board-name">Board <span>Shared canvas</span></div>
        <button type="button" data-debug-id="board-annotate" disabled={!ready}
          aria-pressed={annotating} onClick={() => {
            setAnnotating(!annotating);
            setNotice(annotating ? "" : "Drag a circle around one shape or frame. Escape cancels.");
          }}>Annotate</button>
        <div role="status" className={ready ? "status live" : "status"}>{status}</div>
      </header>
      {notice && <div role="status" className="notice">{notice}</div>}
      <section className="canvas" ref={canvas} aria-label="Shared Excalidraw canvas">
        <Excalidraw
          key={canvasEpoch}
          excalidrawAPI={setApi}
          onChange={publish}
          viewModeEnabled={!ready}
          isCollaborating={ready}
          UIOptions={{ tools: { image: false }, canvasActions: { loadScene: false, saveToActiveFile: false, clearCanvas: false } }}
        >
          <MainMenu>
            <MainMenu.DefaultItems.Export />
            <MainMenu.DefaultItems.SaveAsImage />
            <MainMenu.DefaultItems.ToggleTheme />
            <MainMenu.DefaultItems.ChangeCanvasBackground />
          </MainMenu>
        </Excalidraw>
        {focus && marker && <div aria-hidden="true" className={`focus-marker ${focus.kind}`}
          data-debug-id="board-focus-marker" style={{
            left: marker.x - (focus.kind === "circle" ? marker.width * .21 : 0) - 10,
            top: marker.y - (focus.kind === "circle" ? marker.height * .21 : 0) - 10,
            width: marker.width * 1.42 + 20, height: marker.height * 1.42 + 20,
          }} />}
        {annotating && <Annotation api={api} onComplete={shareFocus} />}
      </section>
    </main>
  );
}

window.EXCALIDRAW_ASSET_PATH = new URL("excalidraw-assets/", window.location.href).href;
createRoot(document.getElementById("root")).render(<Board />);

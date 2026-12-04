import React, { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { Excalidraw, MainMenu, CaptureUpdateAction } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";
import "./board.css";

const supported = (element) => !["image", "iframe", "embeddable"].includes(element.type);
const clock = (element) => `${element.version}:${element.versionNonce}`;
const newer = (a, b) => !b || a.version > b.version ||
  (a.version === b.version && a.versionNonce < b.versionNonce);

function Board() {
  const [api, setApi] = useState(null);
  const [status, setStatus] = useState("Connecting…");
  const [ready, setReady] = useState(false);
  const [notice, setNotice] = useState("");
  const socket = useRef(null);
  const observed = useRef(new Map());
  const hydrated = useRef(false);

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
        if (message.type === "snapshot") {
          render(message.elements);
          hydrated.current = true;
          setReady(true);
          setStatus("Live");
          return;
        }
        if (message.type !== "change" && message.type !== "ack") return;
        const elements = new Map(api.getSceneElementsIncludingDeleted()
          .filter(supported).map((element) => [element.id, element]));
        let changed = false;
        for (const element of message.elements) {
          if (newer(element, elements.get(element.id))) {
            elements.set(element.id, element);
            changed = true;
          }
        }
        if (changed) render(elements.values());
      };
      peer.onclose = () => {
        if (stopped) return;
        hydrated.current = false;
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

  function publish(elements) {
    const peer = socket.current;
    if (!hydrated.current || peer?.readyState !== WebSocket.OPEN) return;
    const rejected = elements.some((element) => !element.isDeleted && !supported(element));
    if (rejected) setNotice("Images and embeds aren’t shared in this prototype.");
    const edited = elements.filter((element) => supported(element) &&
      clock(element) !== observed.current.get(element.id));
    if (!edited.length) return;
    for (const element of edited) observed.current.set(element.id, clock(element));
    peer.send(JSON.stringify({ elements: edited }));
  }

  return (
    <main className="board">
      <header className="board-bar">
        <div className="board-name">Board <span>Shared canvas</span></div>
        <div role="status" className={ready ? "status live" : "status"}>{status}</div>
      </header>
      {notice && <div role="status" className="notice">{notice}</div>}
      <section className="canvas" aria-label="Shared Excalidraw canvas">
        <Excalidraw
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
      </section>
    </main>
  );
}

window.EXCALIDRAW_ASSET_PATH = new URL("excalidraw-assets/", window.location.href).href;
createRoot(document.getElementById("root")).render(<Board />);

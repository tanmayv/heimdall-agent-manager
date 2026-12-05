import { exportToCanvas, restoreElements } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";

window.EXCALIDRAW_ASSET_PATH = new URL("excalidraw-assets/", window.location.href).href;
window.renderBoardExport = async (snapshot) => {
  const elements = restoreElements(snapshot.elements, null);
  const frame = snapshot.frame && elements.find((element) => element.id === snapshot.frame);
  const canvas = await exportToCanvas({
    elements,
    files: {},
    appState: { exportBackground: true, viewBackgroundColor: "#ffffff", exportWithDarkMode: false },
    exportingFrame: frame,
    exportPadding: frame ? 0 : 10,
    maxWidthOrHeight: 4096,
  });
  if (!canvas.width || !canvas.height || canvas.width > 4096 || canvas.height > 4096) {
    throw new Error("Invalid PNG dimensions");
  }
  return { width: canvas.width, height: canvas.height, data: canvas.toDataURL("image/png").split(",")[1] };
};

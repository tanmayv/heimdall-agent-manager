import { defineConfig } from "vite";
import { fileURLToPath } from "node:url";

export default defineConfig({
  build: {
    rollupOptions: {
      input: {
        board: fileURLToPath(new URL("./index.html", import.meta.url)),
        export: fileURLToPath(new URL("./export.html", import.meta.url)),
      },
    },
  },
});

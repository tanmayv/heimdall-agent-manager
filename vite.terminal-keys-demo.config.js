/**
 * Builds ONLY the dev-only touch key bar demo (terminal-keys-demo.html) as a static page with
 * relative asset URLs, so it works under a Heimdall preview path prefix:
 *   npx vite build --config vite.terminal-keys-demo.config.js
 *     -> dist-terminal-keys-demo/index.html (git-ignored via dist-*)
 * The production config (vite.config.js) is not involved beyond its plugins and aliases, and
 * its build never emits this page.
 */
import { fileURLToPath, URL } from 'node:url';
import base from './vite.config.js';

const page = 'terminal-keys-demo.html';

export default {
  plugins: [
    ...base.plugins,
    {
      name: 'terminal-keys-demo-as-index',
      enforce: 'post',
      generateBundle(_options, bundle) {
        if (bundle[page]) bundle[page].fileName = 'index.html';
      },
    },
  ],
  base: './',
  define: base.define,
  resolve: base.resolve,
  // The app's icons and manifest in public/ are not part of this page.
  publicDir: false,
  build: {
    outDir: 'dist-terminal-keys-demo',
    emptyOutDir: true,
    rollupOptions: { input: fileURLToPath(new URL(`./${page}`, import.meta.url)) },
  },
};

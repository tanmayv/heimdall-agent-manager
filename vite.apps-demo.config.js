/**
 * Builds ONLY the dev-only Apps & Scripts mock (apps-demo.html) as a static page with
 * relative asset URLs, so it works under a preview path prefix:
 *   npm run build:apps-demo   -> dist-apps-demo/index.html (git-ignored)
 * The production config (vite.config.js) is not involved beyond its plugins and aliases.
 */
import { fileURLToPath, URL } from 'node:url';
import base from './vite.config.js';

// Lets tailwind.config.js scan the mock's files for this build.
process.env.HEIMDALL_APPS_DEMO = '1';

const page = 'apps-demo.html';

export default {
  plugins: [
    ...base.plugins,
    {
      name: 'apps-demo-as-index',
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
    outDir: 'dist-apps-demo',
    emptyOutDir: true,
    rollupOptions: { input: fileURLToPath(new URL(`./${page}`, import.meta.url)) },
  },
};

import { createHash } from 'node:crypto';
import { SPEAKER_MODEL, SPEAKER_MODEL_SHA256 } from './src/ui/services/voice/speakerModelConfig';
import { fileURLToPath, URL } from 'node:url';
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { readFileSync } from 'node:fs';
import { createDevAutoPairHandler } from './scripts/lib/dev-auto-pair.mjs';

// `app_version` for analytics (src/ui/analytics): VITE_APP_VERSION wins, else package.json.
const APP_VERSION = process.env.VITE_APP_VERSION
  || JSON.parse(readFileSync(new URL('./package.json', import.meta.url), 'utf8')).version;

// Users authenticate only with OIDC. In dev the renderer runs at the Vite
// dev-server origin (the hub's --ui-origin), so relative `/api/v1` requests —
// including the sign-in flow (/api/v1/auth/login -> mock provider ->
// /api/v1/auth/callback) — resolve to Vite and are forwarded to `ham-dev-proxy`,
// which passes the hub session cookie through unchanged and adds the dev user
// selected with `/_dev/login?user=<name>` as the provider login_hint. Locally the
// provider is tools/mock-oidc (see tools/mock-oidc/README.md). Nothing here
// fakes identity: the dev UI talks to a hub signed into via that mock.
//
// Override the upstream proxy with HEIMDALL_DEV_PROXY_URL if your
// ham-dev-proxy listens elsewhere.
const DEV_PROXY_URL = process.env.HEIMDALL_DEV_PROXY_URL || 'http://127.0.0.1:8080';
const LONG_PROXY_TIMEOUT_MS = 16 * 60 * 1000;

// Silero locates model/WASM/AudioWorklet assets by basename at runtime.
const speakerAsset = SPEAKER_MODEL + '.onnx';
const voiceAssets = {
  'silero_vad_v5.onnx': '@ricky0123/vad-web',
  [speakerAsset]: null,
  'CAMPLUS-LICENSE.txt': null,
  'vad.worklet.bundle.min.js': '@ricky0123/vad-web',
  'ort-wasm-simd-threaded.mjs': 'onnxruntime-web',
  'ort-wasm-simd-threaded.wasm': 'onnxruntime-web',
};
function assetBytes(name, pkg) {
  const path = pkg ? './node_modules/' + pkg + '/dist/' : './assets/voice/';
  const bytes = readFileSync(new URL(path + name, import.meta.url));
  if (name === speakerAsset && createHash('sha256').update(bytes).digest('hex') !== SPEAKER_MODEL_SHA256) {
    throw new Error('CAM++ ONNX asset checksum mismatch');
  }
  return bytes;
}
// DEV ONLY: POST /_dev/auto-pair, when scripts/local-hub.sh starts this server with
// HEIMDALL_LOCAL_AUTO_PAIR_HUB_DIR (scripts/lib/dev-auto-pair.mjs).
function localDevAutoPair() {
  return {
    name: 'local-dev-auto-pair',
    apply: 'serve',
    configureServer(server) {
      const handler = createDevAutoPairHandler({ log: (line) => server.config.logger.info(line) });
      if (handler) server.middlewares.use(handler);
    },
  };
}

function localVoiceAssets() {
  return {
    name: 'local-voice-assets',
    configureServer(server) {
      server.middlewares.use('/voice-assets', (request, response, next) => {
        const name = (request.url || '').slice(1).split('?')[0];
        if (!Object.hasOwn(voiceAssets, name)) return next();
        response.setHeader('Content-Type', name.endsWith('.wasm') ? 'application/wasm' :
          /\.m?js$/.test(name) ? 'text/javascript' : 'application/octet-stream');
        response.end(assetBytes(name, voiceAssets[name]));
      });
    },
    generateBundle() {
      for (const [name, pkg] of Object.entries(voiceAssets)) {
        this.emitFile({ type: 'asset', fileName: 'voice-assets/' + name, source: assetBytes(name, pkg) });
      }
    },
  };
}

export default defineConfig({
  plugins: [react(), localVoiceAssets(), localDevAutoPair()],
  base: './',
  // Discovered only when the speaker worker starts. Prebundle it in dev so
  // Vite doesn't reload the settings page during the first enrollment.
  optimizeDeps: { include: ['onnxruntime-web/wasm'] },
  define: {
    'import.meta.env.VITE_APP_VERSION': JSON.stringify(APP_VERSION),
    // DEV ONLY (src/ui/services/localAutoPair.ts): false in every normal build, so
    // the auto-pair code path is dropped from the bundle.
    __HEIMDALL_LOCAL_AUTO_PAIR__: JSON.stringify(process.env.VITE_HEIMDALL_LOCAL_AUTO_PAIR === '1'),
    // DEV ONLY (src/ui/components/settings/addBridgeInstall.ts): the local hub's API
    // URL (scripts/local-hub.sh exports it for Vite), so the bridge install command
    // names the hub rather than the Vite origin. Empty in every normal build.
    __HEIMDALL_DEV_HUB_URL__: JSON.stringify(process.env.HEIMDALL_HUB_API_URL || ''),
  },
  resolve: {
    alias: [
      {
        // Avoid an esbuild 0.21 miscompile of xterm 6.0.0's ESM requestMode enum.
        find: /^@xterm\/xterm$/,
        replacement: fileURLToPath(new URL('./node_modules/@xterm/xterm/lib/xterm.js', import.meta.url)),
      },
      {
        // `@ui/*` -> the shared component library (src/ui/components/ui/*).
        // Mirrors the tsconfig.renderer.json path alias so imports resolve at
        // typecheck, dev, and build.
        find: '@ui',
        replacement: fileURLToPath(new URL('./src/ui/components/ui', import.meta.url)),
      },
    ],
  },
  build: {
    // AudioWorklet loads a same-origin JavaScript module, not an inlined data URL.
    assetsInlineLimit: file => /\/(?:voice-test-capture|echoCapture)\.js$/.test(file) ? false : undefined,
    rollupOptions: {
      output: {
        // React and Redux change far less often than the app, so a separate chunk
        // stays cached in the browser across most releases.
        manualChunks(id) {
          if (/[\\/]node_modules[\\/](react|react-dom|scheduler|react-redux|@reduxjs[\\/]toolkit|redux|immer|reselect|use-sync-external-store)[\\/]/.test(id)) {
            return 'vendor-react';
          }
        },
      },
    },
  },
  server: {
    // Route the Hub API (and its OIDC sign-in routes) through ham-dev-proxy in dev.
    proxy: {
      // Dev-user selection (sets ham_dev_user, used as the sign-in login_hint).
      // Kept on the renderer origin so the cookie reaches the proxy on
      // /api/v1/auth/login.
      '/_dev/login': { target: DEV_PROXY_URL, changeOrigin: true },
      '/_dev/logout': { target: DEV_PROXY_URL, changeOrigin: true },
      '/api/v1': {
        target: DEV_PROXY_URL,
        changeOrigin: true,
        cookieDomainRewrite: '',
        ws: true,
        timeout: LONG_PROXY_TIMEOUT_MS,
        proxyTimeout: LONG_PROXY_TIMEOUT_MS,
        bypass: (req) => {
          if (req.url && req.url.startsWith('/api/v1/preview')) {
            return req.url;
          }
        },
      },
    },
  },
});

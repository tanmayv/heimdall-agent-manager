// app-relay.mjs — serve a local dev UI on the port a Ninjy app process is given.
//
//   node scripts/lib/app-relay.mjs --port <PORT> --target http://127.0.0.1:<ui-port> [--public-origin <app origin>]
//
// The Ninjy app gateway tunnels https://<label>-app.<domain>/ to one exposed process
// on its assigned $PORT (docs/app-gateway.md). The local UI is a Vite dev server on
// its own fixed port, whose origin the local hub's CSRF check and the dev proxy
// expect. This relay forwards every request and WebSocket (Vite HMR included) to
// it, with the Host the dev server expects. A request whose Origin is exactly the
// app's origin is vouched for like a preview relay does (preview-origin.mjs): it is
// forwarded with the UI's loopback origin, so the dev proxy's brokered sign-in
// works; any other Origin passes unchanged and gets no session.

import http from 'node:http';
import net from 'node:net';
import { originOf, rewritePreviewOrigin } from './preview-origin.mjs';

function arg(name, fallback = '') {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}

const port = Number(arg('port', process.env.PORT || ''));
const target = new URL(arg('target'));
const publicOrigin = originOf(arg('public-origin'));
if (!Number.isInteger(port) || port <= 0 || !target.port) {
  console.error('usage: app-relay.mjs --port <PORT> --target http://127.0.0.1:<ui-port> [--public-origin <origin>]');
  process.exit(2);
}
const relayOrigin = target.origin;

function forwardHeaders(headers) {
  const out = { ...headers, host: target.host };
  if (publicOrigin) Object.assign(out, rewritePreviewOrigin(out, publicOrigin, relayOrigin));
  return out;
}

const server = http.createServer((req, res) => {
  const upstream = http.request({
    host: target.hostname, port: target.port, method: req.method, path: req.url, headers: forwardHeaders(req.headers),
  }, (up) => {
    res.writeHead(up.statusCode || 502, up.headers);
    up.pipe(res);
  });
  upstream.on('error', (err) => {
    if (!res.headersSent) res.writeHead(502, { 'Content-Type': 'text/plain' });
    res.end(`local dev UI unavailable: ${err.message}`);
  });
  req.pipe(upstream);
});

// WebSockets (Vite HMR, the hub's live streams through the dev proxy): splice the
// raw sockets after replaying the upgrade request with the rewritten headers.
server.on('upgrade', (req, socket, head) => {
  const up = net.connect(Number(target.port), target.hostname, () => {
    const headers = forwardHeaders(req.headers);
    let raw = `${req.method} ${req.url} HTTP/1.1\r\n`;
    for (const [k, v] of Object.entries(headers)) {
      for (const value of Array.isArray(v) ? v : [v]) raw += `${k}: ${value}\r\n`;
    }
    up.write(raw + '\r\n');
    if (head?.length) up.write(head);
    up.pipe(socket);
    socket.pipe(up);
  });
  const close = () => { socket.destroy(); up.destroy(); };
  up.on('error', close);
  socket.on('error', close);
});

server.listen(port, '127.0.0.1', () => {
  console.log(`[app-relay] 127.0.0.1:${port} -> ${target.origin}${publicOrigin ? ` (vouching for ${publicOrigin})` : ''}`);
});
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => server.close(() => process.exit(0)));

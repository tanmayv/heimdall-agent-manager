// F1: the bridge spawns a language server only from a seal made on this device. The
// browser asks the Hub which server serves the file (the same resolver the "start"
// frame runs), seals {cmd, args, cwd, file_path, root_markers} under the vault key,
// and sends that seal with "start". The bridge runs only what the seal carries, and
// only when its cmd is an allowlisted language server.
import { cookieJsonFetch } from '../api/cookieFetch';
import { sealBridgeOp } from '../api/sealedOp';

export type LspSealedServer = { cmd: string; args: string; root_markers: string; dir_prefix: string };

/**
 * The server's working directory, as the Hub picks it (lsp_working_dir in
 * lsp_session_handlers.odin): the config's dir_prefix, else the workspace root,
 * else the file's directory.
 */
export function lspWorkingDir(cfg: Pick<LspSealedServer, 'dir_prefix'>, filePath: string, rootPath: string): string {
  if ((cfg.dir_prefix || '').trim()) return cfg.dir_prefix;
  if ((rootPath || '').trim()) return rootPath;
  const slash = filePath.lastIndexOf('/');
  return slash <= 0 ? '' : filePath.slice(0, slash);
}

export async function resolveLspServer(bridgeId: string, language: string, filePath: string): Promise<LspSealedServer> {
  const data: any = await cookieJsonFetch(
    `/bridges/${encodeURIComponent(bridgeId)}/lsp-servers/resolve` +
    `?language=${encodeURIComponent(language)}&path=${encodeURIComponent(filePath)}`,
  );
  const cfg = data?.config;
  if (!cfg || !String(cfg.cmd || '').trim()) throw new Error('no lsp server is configured for this language and path');
  return { cmd: String(cfg.cmd), args: String(cfg.args || ''), root_markers: String(cfg.root_markers || ''), dir_prefix: String(cfg.dir_prefix || '') };
}

/** Seals the lsp_start parameters for bridgeId; throws when the device is locked. */
export async function sealLspStart(
  opts: { bridgeId: string; language: string; filePath: string; rootPath: string },
  resolve: typeof resolveLspServer = resolveLspServer,
  seal: typeof sealBridgeOp = sealBridgeOp,
): Promise<string> {
  const server = await resolve(opts.bridgeId, opts.language, opts.filePath);
  return seal(opts.bridgeId, 'lsp_start', opts.bridgeId, {
    cmd: server.cmd,
    args: server.args,
    cwd: lspWorkingDir(server, opts.filePath, opts.rootPath),
    file_path: opts.filePath,
    root_markers: server.root_markers,
  });
}

import { execFile } from "node:child_process";
import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export interface TrovePreferences {
  troveCliPath?: string;
  libraryPath?: string;
  stateDir?: string;
  defaultViewMode?: "grid" | "list";
}

export interface RuntimeDiscovery {
  pid?: number;
  host: string;
  port: number;
  socketPath?: string;
  libraryPath?: string;
  authRequired?: boolean;
  token?: string;
}

export interface LoopbackHealth {
  ok: boolean;
  engine?: string;
  version?: string;
  host: string;
  port: number;
  authenticated?: boolean;
  libraryName?: string;
  library?: {
    id?: string;
    libraryId?: string;
    name?: string;
    path?: string;
    libraryKind?: string;
    aliveCount?: number;
    write?: {
      enabled?: boolean;
      canWrite?: boolean;
      blockedByEagle?: boolean;
    };
  } | null;
}

export interface TroveFolder {
  id: string;
  name: string;
  parentId?: string | null;
  path?: string;
}

export interface TroveAssetItem {
  id: string;
  name: string;
  ext: string;
  size?: number;
  width?: number;
  height?: number;
  star?: number;
  triage?: number;
  tags: string[];
  folders: string[];
  url?: string;
  annotation?: string;
  btime?: number;
  mtime?: number;
  isDeleted?: boolean;
  path?: string | null;
  score?: number;
  libraryId?: string;
  sha256?: string;
  canonicalUri?: string;
}

export interface SearchResultBundle {
  items: TroveAssetItem[];
  total: number;
  mode: "keyword" | "semantic_ane" | "lexical_fallback";
  libraryId?: string;
  vaultProtected: boolean;
  cliPath: string;
  fallbackReason?: string;
}

export type CaptureMode = "selection" | "window" | "screen" | "clipboard";

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);
const MAX_LOOPBACK_RESPONSE_BYTES = 8 * 1024 * 1024;
const HEX_PREFIX_RE = /^[0-9a-f]{8,64}$/i;

export const IMAGE_PREVIEW_EXTENSIONS = new Set([
  "png",
  "jpg",
  "jpeg",
  "webp",
  "gif",
  "heic",
  "heif",
  "avif",
  "tif",
  "tiff",
  "bmp",
  "ico",
  "svg",
]);

export function expandHome(raw?: string): string {
  const trimmed = (raw ?? "").trim();
  if (!trimmed) return "";
  if (trimmed === "~") return os.homedir();
  if (trimmed.startsWith("~/")) return path.join(os.homedir(), trimmed.slice(2));
  return trimmed;
}

export function resolveStateDir(prefs?: TrovePreferences): string {
  const fromPref = expandHome(prefs?.stateDir);
  if (fromPref) return fromPref;
  const fromEnv = expandHome(process.env.TROVE_STATE_DIR);
  if (fromEnv) return fromEnv;
  return path.join(os.homedir(), "Library", "Application Support", "Trove");
}

function isExecutableFile(candidate: string): boolean {
  try {
    const st = fs.statSync(candidate);
    if (!st.isFile()) return false;
    fs.accessSync(candidate, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * Auto-discovers the bundled thin `trove` CLI (< 5 ms startup) without relying on shell PATH alone.
 */
export function resolveTroveCli(prefs?: TrovePreferences): string | null {
  const candidates: string[] = [];
  const custom = expandHome(prefs?.troveCliPath);
  if (custom) candidates.push(custom);

  const home = os.homedir();
  candidates.push(
    "/Applications/Trove.app/Contents/MacOS/trove",
    path.join(home, "Applications", "Trove.app", "Contents", "MacOS", "trove"),
    path.join(home, ".local", "bin", "trove"),
    "/opt/homebrew/bin/trove",
    "/usr/local/bin/trove",
  );

  const envPath = process.env.PATH ?? "";
  for (const dir of envPath.split(path.delimiter)) {
    const clean = dir.trim();
    if (clean) candidates.push(path.join(clean, "trove"));
  }

  const seen = new Set<string>();
  for (const cand of candidates) {
    if (!cand || seen.has(cand)) continue;
    seen.add(cand);
    if (isExecutableFile(cand)) return cand;
  }
  return null;
}

/**
 * Validates that a remote URL is strictly `http://` or `https://` with a non-empty hostname.
 */
export function validateHttpUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed || /[\r\n]/.test(trimmed)) return null;
  try {
    const parsed = new URL(trimmed);
    const scheme = parsed.protocol.toLowerCase();
    if ((scheme !== "http:" && scheme !== "https:") || !parsed.hostname) {
      return null;
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

export function readRuntimeDiscovery(stateDir: string): RuntimeDiscovery | null {
  const discPath = path.join(stateDir, "ingest-runtime.json");
  try {
    const raw = fs.readFileSync(discPath, "utf8");
    const parsed = JSON.parse(raw) as Partial<RuntimeDiscovery>;
    const rawHost = (parsed.host ?? "127.0.0.1").trim().toLowerCase();
    // Enforce strict local loopback allowlist (never dial remote hosts from discovery file).
    if (!LOOPBACK_HOSTS.has(rawHost)) return null;
    const port = typeof parsed.port === "number" ? Math.trunc(parsed.port) : 0;
    if (port < 1 || port > 65535) return null;
    const connectHost = rawHost === "localhost" ? "127.0.0.1" : rawHost === "[::1]" ? "::1" : rawHost;
    return {
      pid: typeof parsed.pid === "number" ? parsed.pid : undefined,
      host: connectHost,
      port,
      socketPath: typeof parsed.socketPath === "string" ? parsed.socketPath : undefined,
      libraryPath: typeof parsed.libraryPath === "string" ? parsed.libraryPath : undefined,
      authRequired: Boolean(parsed.authRequired),
      token: typeof parsed.token === "string" && parsed.token.trim() ? parsed.token.trim() : undefined,
    };
  } catch {
    return null;
  }
}

export async function loopbackRequest<T = Record<string, unknown>>(
  stateDir: string,
  method: "GET" | "POST",
  apiPath: string,
  body?: unknown,
  timeoutMs = 4000,
): Promise<{ status: number; ok: boolean; data?: T; code?: string; message?: string; endpoint?: string }> {
  const disc = readRuntimeDiscovery(stateDir);
  if (!disc) {
    return { status: 0, ok: false, message: "Trove GUI loopback endpoint unavailable (ingest-runtime.json not found)" };
  }

  const hostHeader = disc.host === "::1" ? `[::1]:${disc.port}` : `${disc.host}:${disc.port}`;
  const payload = body !== undefined ? Buffer.from(JSON.stringify(body), "utf8") : null;
  const headers: Record<string, string | number> = {
    Host: hostHeader,
    Accept: "application/json",
    Connection: "close",
  };
  if (disc.token) {
    const cleanTok = disc.token.replace(/[\r\n]/g, "");
    if (cleanTok) headers["X-Trove-Token"] = cleanTok;
  }
  if (payload) {
    headers["Content-Type"] = "application/json";
    headers["Content-Length"] = payload.byteLength;
  }

  return new Promise((resolve) => {
    const req = http.request(
      {
        hostname: disc.host,
        port: disc.port,
        path: apiPath,
        method,
        headers,
        timeout: timeoutMs,
      },
      (res) => {
        const chunks: Buffer[] = [];
        let totalLen = 0;
        let overflow = false;

        res.on("data", (chunk: Buffer) => {
          totalLen += chunk.byteLength;
          if (totalLen > MAX_LOOPBACK_RESPONSE_BYTES) {
            overflow = true;
            req.destroy();
            return;
          }
          chunks.push(chunk);
        });

        res.on("end", () => {
          if (overflow) {
            resolve({ status: 502, ok: false, message: "Loopback response exceeded 8 MiB safety limit" });
            return;
          }
          const code = res.statusCode ?? 500;
          const rawStr = Buffer.concat(chunks).toString("utf8");
          try {
            const parsed = JSON.parse(rawStr) as { status?: string; data?: T; code?: string; message?: string; error?: string };
            const isOk = code >= 200 && code < 300 && parsed.status !== "error";
            resolve({
              status: code,
              ok: isOk,
              data: parsed.data !== undefined ? parsed.data : (parsed as unknown as T),
              code: parsed.code,
              message: parsed.message ?? parsed.error,
              endpoint: `http://${hostHeader}${apiPath}`,
            });
          } catch {
            resolve({
              status: code,
              ok: false,
              message: `Invalid JSON from Trove loopback HTTP ${code}`,
              endpoint: `http://${hostHeader}${apiPath}`,
            });
          }
        });
      },
    );

    req.on("timeout", () => {
      req.destroy();
      resolve({ status: 0, ok: false, message: "Trove loopback request timed out" });
    });

    req.on("error", (err) => {
      resolve({ status: 0, ok: false, message: `Trove loopback unreachable: ${err.message}` });
    });

    if (payload) req.write(payload);
    req.end();
  });
}

export async function fetchLoopbackHealth(stateDir: string): Promise<LoopbackHealth | null> {
  const res = await loopbackRequest<LoopbackHealth>(stateDir, "GET", "/api/health", undefined, 2000);
  if (!res.ok || !res.data || !res.data.ok) return null;
  return res.data;
}

export async function fetchVisibleFolders(stateDir: string): Promise<TroveFolder[] | null> {
  const res = await loopbackRequest<{ flat?: Array<{ id?: string; name?: string; parentId?: string | null; path?: string }> }>(
    stateDir,
    "GET",
    "/api/folders",
    undefined,
    2500,
  );
  if (!res.ok || !res.data || !Array.isArray(res.data.flat)) return null;
  return res.data.flat
    .filter((f): f is { id: string; name: string; parentId?: string | null; path?: string } => typeof f.id === "string" && typeof f.name === "string")
    .map((f) => ({
      id: f.id,
      name: f.name,
      parentId: f.parentId ?? null,
      path: f.path,
    }));
}

function normalizeCliAsset(raw: Record<string, unknown>, fallbackLibraryId?: string): TroveAssetItem {
  const id = String(raw.id ?? "").trim();
  const libraryId =
    (typeof raw.libraryId === "string" && raw.libraryId.trim()) ||
    (typeof raw.library_id === "string" && raw.library_id.trim()) ||
    fallbackLibraryId ||
    undefined;
  const rawSha =
    (typeof raw.sha256 === "string" && raw.sha256.trim()) ||
    (typeof raw.contentSha256 === "string" && raw.contentSha256.trim()) ||
    (typeof raw.content_sha256 === "string" && raw.content_sha256.trim()) ||
    undefined;
  const sha256 = rawSha && HEX_PREFIX_RE.test(rawSha) ? rawSha.toLowerCase() : undefined;
  const rawCanonical =
    (typeof raw.canonicalUri === "string" && raw.canonicalUri.trim()) ||
    (typeof raw.canonical_uri === "string" && raw.canonical_uri.trim()) ||
    undefined;

  return {
    id,
    name: String(raw.name ?? raw.id ?? "Untitled"),
    ext: String(raw.ext ?? "").toLowerCase(),
    size: typeof raw.size === "number" ? raw.size : undefined,
    width: typeof raw.width === "number" ? raw.width : undefined,
    height: typeof raw.height === "number" ? raw.height : undefined,
    star: typeof raw.star === "number" ? raw.star : undefined,
    triage: typeof raw.triage === "number" ? raw.triage : undefined,
    tags: Array.isArray(raw.tags) ? raw.tags.map(String) : [],
    folders: Array.isArray(raw.folders) ? raw.folders.map(String) : [],
    url: typeof raw.url === "string" && raw.url.trim() ? raw.url.trim() : undefined,
    annotation: typeof raw.annotation === "string" && raw.annotation.trim() ? raw.annotation.trim() : undefined,
    btime: typeof raw.btime === "number" ? raw.btime : undefined,
    mtime: typeof raw.mtime === "number" ? raw.mtime : undefined,
    isDeleted: Boolean(raw.isDeleted),
    path: typeof raw.path === "string" && raw.path.trim() ? raw.path : null,
    score: typeof raw.score === "number" ? raw.score : undefined,
    libraryId,
    sha256,
    canonicalUri: rawCanonical ?? buildCanonicalAssetUri({ id, libraryId, sha256 }),
  };
}

function extractCliError(err: unknown): string {
  if (err && typeof err === "object") {
    const rec = err as { code?: number | string; stdout?: string; stderr?: string; message?: string };
    if (typeof rec.stdout === "string" && rec.stdout.trim()) {
      try {
        const parsed = JSON.parse(rec.stdout) as { error?: string; message?: string };
        if (parsed.error) return parsed.error;
        if (parsed.message) return parsed.message;
      } catch {
        // ignore non-JSON stdout
      }
    }
    if (rec.code === 4) {
      return "Privacy or capability policy blocked this query (exit 4).";
    }
    if (rec.code === 3) {
      return "Trove library is read-only or locked by a sync conflict (exit 3).";
    }
    if (typeof rec.stderr === "string" && rec.stderr.trim()) {
      return rec.stderr.trim().split(/\r?\n/)[0];
    }
    if (typeof rec.message === "string" && rec.message.trim()) {
      return rec.message;
    }
  }
  return String(err);
}

/**
 * Searches non-private assets strictly via the bundled thin `trove --privacy-safe --json` CLI.
 * Zero direct SQLite bypass: Private Vault & `NO_MCP` isolation are enforced fail-closed inside
 * the Rust Trove engine (SSoT) with zero shell interpolation (`execFile` argument array).
 */
export async function searchTroveAssets(opts: {
  query: string;
  mode: "keyword" | "semantic";
  limit?: number;
  prefs?: TrovePreferences;
}): Promise<SearchResultBundle> {
  const cliPath = resolveTroveCli(opts.prefs);
  if (!cliPath) {
    throw new Error(
      "Could not locate `trove` CLI. Install Trove.app, install the CLI from Trove Settings → General → System Integration & CLI, or set Trove CLI Path in extension preferences.",
    );
  }

  const stateDir = resolveStateDir(opts.prefs);
  const limit = Math.max(1, Math.min(opts.limit ?? 60, 200));
  const trimmedQ = opts.query.trim();

  const args: string[] = ["--privacy-safe"];
  const runSemantic = opts.mode === "semantic" && trimmedQ.length > 0;
  if (runSemantic) {
    args.push("semantic", trimmedQ, "--limit", String(limit), "--state-dir", stateDir, "--json");
  } else {
    args.push("search", "--limit", String(limit), "--sort", "btime_desc", "--state-dir", stateDir, "--json");
    if (trimmedQ) args.push("--q", trimmedQ);
  }
  const explicitLib = expandHome(opts.prefs?.libraryPath);
  if (explicitLib) {
    args.push("--lib", explicitLib);
  }

  let stdout = "";
  try {
    const cliRes = await execFileAsync(cliPath, args, {
      timeout: 15000,
      maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env, TROVE_STATE_DIR: stateDir, TROVE_PRIVACY_SAFE: "1" },
    });
    stdout = cliRes.stdout;
  } catch (err) {
    throw new Error(extractCliError(err));
  }

  const parsed = JSON.parse(stdout) as {
    schemaVersion?: number;
    ok?: boolean;
    error?: string;
    mode?: string;
    fallbackReason?: string;
    libraryId?: string;
    library_id?: string;
    total?: number;
    items?: Array<Record<string, unknown>>;
  };
  if (parsed.ok === false) {
    throw new Error(parsed.error || "trove CLI returned an error");
  }

  const libraryId =
    (typeof parsed.libraryId === "string" && parsed.libraryId.trim()) ||
    (typeof parsed.library_id === "string" && parsed.library_id.trim()) ||
    undefined;

  const items = Array.isArray(parsed.items)
    ? parsed.items.map((raw) => normalizeCliAsset(raw, libraryId)).filter((it) => Boolean(it.id) && !it.isDeleted)
    : [];

  const resolvedMode: SearchResultBundle["mode"] =
    parsed.mode === "semantic_ane"
      ? "semantic_ane"
      : parsed.mode === "lexical_fallback"
        ? "lexical_fallback"
        : "keyword";

  return {
    items,
    total: Math.max(items.length, typeof parsed.total === "number" ? parsed.total : items.length),
    mode: resolvedMode,
    libraryId,
    vaultProtected: true,
    cliPath,
    fallbackReason: typeof parsed.fallbackReason === "string" ? parsed.fallbackReason : undefined,
  };
}

async function postCapture<T>(stateDir: string, path: string, payload: unknown, timeoutMs: number) {
  const receipt = await loopbackRequest<T>(stateDir, "POST", path, payload, timeoutMs);
  // The write already succeeded. A CLI or deep-link fallback would create a duplicate.
  if (receipt.code === "committed_refresh_failed") {
    throw new Error(receipt.message || "Saved. Refresh Trove to see the capture. Do not submit it again.");
  }
  return receipt;
}

export async function collectUrlViaTrove(opts: {
  url: string;
  bookmark?: boolean;
  title?: string;
  folderId?: string;
  tags?: string[];
  note?: string;
  prefs?: TrovePreferences;
}): Promise<{ mode: "loopback" | "cli" | "deeplink"; message: string }> {
  const validUrl = validateHttpUrl(opts.url);
  if (!validUrl) {
    throw new Error("Only valid http:// or https:// URLs can be collected.");
  }

  const stateDir = resolveStateDir(opts.prefs);
  const cleanTags = (opts.tags ?? []).map((t) => t.trim()).filter(Boolean);
  const cleanTitle = opts.title?.trim() || undefined;
  const cleanFolder = opts.folderId?.trim() || undefined;
  const cleanNote = opts.note?.trim() || undefined;

  // 1) Prefer running Trove.app local loopback endpoint (127.0.0.1)
  if (opts.bookmark) {
    const res = await postCapture<{ id?: string }>(
      stateDir,
      "/api/collect/asset",
      {
        kind: "web_bookmark",
        title: cleanTitle ?? validUrl,
        url: validUrl,
        annotation: cleanNote,
        folderId: cleanFolder,
        tags: cleanTags,
      },
      10000,
    );
    if (res.ok) {
      return { mode: "loopback", message: "Saved web bookmark via Trove loopback" };
    }
  } else {
    const res = await postCapture<{ imported?: number; ids?: string[] }>(
      stateDir,
      "/api/collect",
      {
        items: [
          {
            url: validUrl,
            title: cleanTitle,
            tags: cleanTags,
            annotation: cleanNote,
          },
        ],
        folderId: cleanFolder,
        tags: cleanTags,
      },
      15000,
    );
    if (res.ok) {
      const count = res.data?.imported ?? res.data?.ids?.length ?? 1;
      return { mode: "loopback", message: `Collected ${count} asset(s) via Trove loopback` };
    }
  }

  // 2) Fallback to `trove --privacy-safe collect` CLI (supports offline `--bookmark` write)
  const cliPath = resolveTroveCli(opts.prefs);
  if (cliPath && opts.bookmark) {
    const args = ["--privacy-safe", "collect", validUrl, "--bookmark", "--state-dir", stateDir, "--json"];
    if (cleanTitle) args.push("--name", cleanTitle);
    if (cleanFolder) args.push("--folder", cleanFolder);
    if (cleanTags.length > 0) args.push("--tags", cleanTags.join(","));
    if (cleanNote) args.push("--note", cleanNote);
    const explicitLib = expandHome(opts.prefs?.libraryPath);
    if (explicitLib) args.push("--lib", explicitLib);

    const { stdout } = await execFileAsync(cliPath, args, {
      timeout: 12000,
      env: { ...process.env, TROVE_STATE_DIR: stateDir, TROVE_PRIVACY_SAFE: "1" },
    });
    const parsed = JSON.parse(stdout) as { ok?: boolean; error?: string };
    if (parsed.ok) {
      return { mode: "cli", message: "Saved offline web bookmark via trove CLI" };
    }
    throw new Error(parsed.error || "trove collect --bookmark failed");
  }

  // 3) Fallback to `trove://collect` deep link (launches Trove if not running)
  await openTroveDeepLink(buildCollectDeepLink(validUrl, cleanTags, cleanFolder));
  return { mode: "deeplink", message: "Sent URL to Trove via trove://collect" };
}

export async function clipTextViaTrove(opts: {
  text: string;
  title?: string;
  tags?: string[];
  folderId?: string;
  sourceUrl?: string;
  prefs?: TrovePreferences;
}): Promise<{ mode: "loopback" | "deeplink"; id?: string }> {
  const trimmed = opts.text.trim();
  if (!trimmed) {
    throw new Error("Clip text cannot be empty.");
  }
  if (Buffer.byteLength(trimmed, "utf8") > 262_144) {
    throw new Error("Clip text exceeds Trove's 256 KB limit.");
  }
  const fields = {
    text: trimmed,
    title: opts.title?.trim() || undefined,
    tags: (opts.tags ?? []).map((t) => t.trim()).filter(Boolean),
    folderId: opts.folderId?.trim() || undefined,
    sourceUrl: opts.sourceUrl ? validateHttpUrl(opts.sourceUrl) ?? undefined : undefined,
  };
  const stateDir = resolveStateDir(opts.prefs);
  const runtime = readRuntimeDiscovery(stateDir);
  if (runtime) {
    const receipt = await postCapture<{ id?: string; assetId?: string; itemId?: string; ids?: string[] }>(
      stateDir, "/api/collect/asset",
      { kind: "markdown_note", bodyText: trimmed, title: fields.title ?? trimmed.split(/\r?\n/)[0].slice(0, 80),
        tags: fields.tags, folderId: fields.folderId, url: fields.sourceUrl }, 10000,
    );
    const id = receipt.data?.id ?? receipt.data?.itemId ?? receipt.data?.assetId ?? receipt.data?.ids?.[0];
    if (receipt.ok && id?.trim()) return { mode: "loopback", id };
    // An ambiguous POST may already have saved the note. Don't duplicate it via a deep link.
    if (receipt.status !== 404 && receipt.status !== 405 &&
        !(receipt.status === 0 && receipt.message?.includes("ECONNREFUSED"))) {
      throw new Error(receipt.message ?? "No asset ID received. Check Trove before retrying.");
    }
  }
  await openTroveDeepLink(buildClipDeepLink(fields));
  return { mode: "deeplink" };
}

// MARK: - Canonical URI v1.0 & `trove://` Deep-Link Builders (aligned with TroveURLSchemeRouter)

export function buildCanonicalAssetUri(
  item: Pick<TroveAssetItem, "id" | "libraryId" | "sha256" | "canonicalUri">,
  fallbackLibraryId?: string,
): string {
  if (item.canonicalUri && item.canonicalUri.startsWith("trove://")) {
    return item.canonicalUri;
  }
  const libId = (item.libraryId ?? fallbackLibraryId ?? "").trim();
  const assetId = item.id.trim();
  if (!assetId) return "";
  const sha = item.sha256?.trim() ?? "";
  const hex16 = HEX_PREFIX_RE.test(sha) ? sha.toLowerCase().slice(0, 16) : "";
  if (libId) {
    const base = `trove://a/${encodeURIComponent(libId)}/${encodeURIComponent(assetId)}`;
    return hex16 ? `${base}?sha256=${hex16}` : base;
  }
  const fallback = `trove://item/${encodeURIComponent(assetId)}`;
  return hex16 ? `${fallback}?sha256=${hex16}` : fallback;
}

export function buildMarkdownTransclusion(item: TroveAssetItem, fallbackLibraryId?: string): string {
  const uri = buildCanonicalAssetUri(item, fallbackLibraryId);
  const safeName = item.name.replace(/\[/g, "\\[").replace(/\]/g, "\\]");
  return `[${safeName}](${uri})`;
}

export function buildItemDeepLink(itemId: string): string {
  return `trove://item/${encodeURIComponent(itemId)}`;
}

export function buildSearchDeepLink(query: string, mode?: "text" | "semantic"): string {
  const params = new URLSearchParams();
  if (query.trim()) params.set("q", query.trim());
  if (mode) params.set("mode", mode);
  const qs = params.toString();
  return qs ? `trove://search?${qs}` : "trove://search";
}

export function buildCollectDeepLink(url: string, tags?: string[], folderId?: string): string {
  const params = new URLSearchParams();
  params.set("url", url);
  if (tags && tags.length > 0) params.set("tags", tags.join(","));
  if (folderId) params.set("folder", folderId);
  return `trove://collect?${params.toString()}`;
}

export function buildClipDeepLink(opts: {
  text: string;
  title?: string;
  tags?: string[];
  folderId?: string;
  sourceUrl?: string;
}): string {
  const params = new URLSearchParams();
  params.set("text", opts.text);
  if (opts.title) params.set("title", opts.title);
  if (opts.tags && opts.tags.length > 0) params.set("tags", opts.tags.join(","));
  if (opts.folderId) params.set("folder", opts.folderId);
  if (opts.sourceUrl) params.set("url", opts.sourceUrl);
  return `trove://clip?${params.toString()}`;
}

export function buildCaptureDeepLink(mode: CaptureMode, folderId?: string): string {
  const params = new URLSearchParams();
  params.set("mode", mode);
  if (folderId) params.set("folder", folderId);
  return `trove://capture?${params.toString()}`;
}

export function buildScopeDeepLink(scope: string): string {
  return `trove://scope/${encodeURIComponent(scope)}`;
}

export function buildSettingsDeepLink(tab?: string): string {
  return tab ? `trove://settings/${encodeURIComponent(tab)}` : "trove://settings";
}

export async function openTroveDeepLink(deepLink: string): Promise<void> {
  if (!deepLink.startsWith("trove://")) {
    throw new Error(`Refusing non-trove deep link: ${deepLink}`);
  }
  await execFileAsync("/usr/bin/open", [deepLink], { timeout: 5000 });
}

export function hasLocalImageThumbnail(item: TroveAssetItem): item is TroveAssetItem & { path: string } {
  if (!item.path) return false;
  if (!IMAGE_PREVIEW_EXTENSIONS.has(item.ext.toLowerCase())) return false;
  try {
    return fs.existsSync(item.path);
  } catch {
    return false;
  }
}

export function formatBytes(bytes?: number): string {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

export function formatAssetSubtitle(item: TroveAssetItem): string {
  const parts: string[] = [];
  if (item.ext) parts.push(item.ext.toUpperCase());
  if (item.width && item.height) parts.push(`${Math.round(item.width)}×${Math.round(item.height)}`);
  if (item.star && item.star > 0) parts.push("★".repeat(Math.min(5, item.star)));
  if (typeof item.score === "number" && item.score > 0) parts.push(`${Math.round(item.score * 100)}%`);
  const sz = formatBytes(item.size);
  if (sz && parts.length < 3) parts.push(sz);
  return parts.join(" · ");
}

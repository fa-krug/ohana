// Outgoing requests on behalf of a family: to their AI endpoint, to a search API and to web
// pages the assistant reads. Every URL comes from a user or a model, so private, loopback and
// link-local addresses are refused (also after redirects and, where the runtime can resolve
// names, after DNS), and responses are size- and time-limited.

import { lookup } from "node:dns/promises";
import { HttpError } from "@/lib/api/http";

export type Fetch = typeof fetch;

export interface NetOptions {
  fetch: Fetch;
  /** Local development and tests may reach localhost (a local model, a mock). */
  allowPrivate?: boolean;
  /** Resolves a host name to addresses; default: the system resolver (node:dns). */
  resolve?: (host: string) => Promise<string[]>;
}

const MAX_REDIRECTS = 3;
/** How the server names itself to web pages. */
export const USER_AGENT = "Mozilla/5.0 (compatible; Ohana/1.0; +https://ohana.fa-krug.de)";
const IMAGE_TIMEOUT_MS = 20_000;
const MAX_IMAGE_BYTES = 10_000_000;
const MAX_IMAGE_PAGE_BYTES = 3_000_000;

function ipv4Private(ip: string): boolean {
  const p = ip.split(".").map(Number);
  if (p.length !== 4 || p.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return true;
  const [a, b] = p;
  return a === 0 || a === 10 || a === 127 || (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) ||
    (a === 100 && b >= 64 && b <= 127) || // carrier-grade NAT
    (a === 192 && b === 0) || (a === 198 && (b === 18 || b === 19)) || a >= 224;
}

function ipv6Private(ip: string): boolean {
  const s = ip.toLowerCase().replace(/^\[|\]$/g, "");
  if (s === "::" || s === "::1") return true;
  const v4 = /::ffff:(\d+\.\d+\.\d+\.\d+)$/.exec(s);
  if (v4) return ipv4Private(v4[1]);
  return /^(fc|fd|fe8|fe9|fea|feb|ff)/.test(s) || s.startsWith("64:ff9b:") ||
    s.startsWith("2001:db8");
}

/** Whether an address (or a host name that is one) is private, loopback, link-local … */
export function isPrivateAddress(host: string): boolean {
  const h = host.toLowerCase().replace(/\.$/, "");
  if (/^\d+\.\d+\.\d+\.\d+$/.test(h)) return ipv4Private(h);
  if (h.includes(":")) return ipv6Private(h);
  // Numeric forms browsers accept (2130706433, 0x7f.1) are refused outright.
  if (/^[\d.x]+$/i.test(h)) return true;
  return h === "localhost" || h.endsWith(".localhost") || h.endsWith(".local") ||
    h.endsWith(".internal") || h.endsWith(".lan") || h === "metadata.google.internal" ||
    !h.includes(".");
}

async function defaultResolve(host: string): Promise<string[]> {
  const found = await lookup(host, { all: true, verbatim: true });
  return found.map((a) => a.address);
}

/** Throws unless the URL is http(s) to a public host. */
export async function checkUrl(raw: string, opts: NetOptions): Promise<URL> {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    throw new HttpError(400, `Not a valid URL: ${raw.slice(0, 200)}`);
  }
  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw new HttpError(400, "Only http and https URLs are allowed");
  }
  if (url.username || url.password) {
    throw new HttpError(400, "URLs with credentials aren't allowed");
  }
  if (opts.allowPrivate) return url;
  const host = url.hostname.replace(/^\[|\]$/g, "");
  if (isPrivateAddress(host)) throw new HttpError(400, `Private addresses aren't allowed: ${host}`);
  if (!/^[\d.:]+$/.test(host)) {
    let addresses: string[] = [];
    try {
      addresses = await (opts.resolve ?? defaultResolve)(host);
    } catch {
      // A name that can't be resolved fails at fetch time anyway.
    }
    if (addresses.some(isPrivateAddress)) {
      throw new HttpError(400, `${host} points to a private address`);
    }
  }
  return url;
}

/** fetch() with the URL check on every hop, a timeout and the caller's abort signal. */
export async function safeFetch(
  raw: string,
  init: RequestInit & { timeoutMs?: number },
  opts: NetOptions,
): Promise<Response> {
  const timeout = AbortSignal.timeout(init.timeoutMs ?? 15000);
  const signal = init.signal ? AbortSignal.any([init.signal, timeout]) : timeout;
  let url = (await checkUrl(raw, opts)).href;
  for (let hop = 0;; hop++) {
    const res = await opts.fetch(url, { ...init, signal, redirect: "manual" });
    const location = res.headers.get("location");
    if (res.status >= 300 && res.status < 400 && location) {
      await res.body?.cancel();
      if (hop >= MAX_REDIRECTS) throw new HttpError(502, "Too many redirects");
      url = (await checkUrl(new URL(location, url).href, opts)).href;
      continue;
    }
    return res;
  }
}

/** Never private addresses: pages and pictures come from anywhere a user (or a model) points us. */
export const publicNet = (net: NetOptions): NetOptions => ({ ...net, allowPrivate: false });

/** At most `max` bytes of a response; null when it is bigger. */
async function readBytes(res: Response, max: number): Promise<Buffer | null> {
  if (!res.body) return null;
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.length;
    if (size > max) {
      await reader.cancel().catch(() => {});
      return null;
    }
    chunks.push(value);
  }
  return Buffer.concat(chunks);
}

/** What an image request got: the picture's bytes, or the web page that is at the address instead. */
export type FetchedImage = { url: string; bytes: Buffer } | { url: string; html: string };

/** Loads the picture at an address (public ones only, at most 10 MB, 20 s); a page there comes back
 *  as its HTML. Throws an HttpError saying why there is neither. */
export async function fetchImage(raw: string, net: NetOptions, signal?: AbortSignal): Promise<FetchedImage> {
  let res: Response;
  let bytes: Buffer | null = null;
  try {
    res = await safeFetch(raw, {
      headers: { accept: "image/*,text/html;q=0.5", "user-agent": USER_AGENT },
      signal,
      timeoutMs: IMAGE_TIMEOUT_MS,
    }, publicNet(net));
    const url = res.url || raw;
    const type = (res.headers.get("content-type") ?? "").toLowerCase();
    if (res.ok && type.includes("html")) return { url, html: await readLimited(res, MAX_IMAGE_PAGE_BYTES) };
    const refused = !res.ok
      ? new HttpError(502, `The address answered ${res.status}`)
      : /text|json|xml/.test(type)
        ? new HttpError(415, `That's no picture but ${type.split(";")[0]}`)
        : null;
    if (refused) {
      await res.body?.cancel().catch(() => {});
      throw refused;
    }
    if (Number(res.headers.get("content-length") ?? 0) > MAX_IMAGE_BYTES) await res.body?.cancel().catch(() => {});
    else bytes = await readBytes(res, MAX_IMAGE_BYTES);
    if (!bytes) throw new HttpError(413, "The picture is too large (max 10 MB)");
    if (!bytes.length) throw new HttpError(502, "The address gave nothing");
    return { url, bytes };
  } catch (err) {
    if (err instanceof HttpError) throw err;
    throw new HttpError(502, "The picture couldn't be loaded");
  }
}

/** Reads at most `max` bytes of a response as text. */
export async function readLimited(res: Response, max: number): Promise<string> {
  if (!res.body) return "";
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  while (size < max) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    size += value.length;
  }
  await reader.cancel().catch(() => {});
  const all = new Uint8Array(Math.min(size, max));
  let offset = 0;
  for (const c of chunks) {
    const part = c.subarray(0, Math.min(c.length, all.length - offset));
    all.set(part, offset);
    offset += part.length;
    if (offset >= all.length) break;
  }
  return new TextDecoder().decode(all);
}

const ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
  auml: "ä",
  ouml: "ö",
  uuml: "ü",
  Auml: "Ä",
  Ouml: "Ö",
  Uuml: "Ü",
  szlig: "ß",
  euro: "€",
  ndash: "–",
  mdash: "—",
  hellip: "…",
};

export function decodeEntities(s: string): string {
  return s.replace(/&(#x[\da-f]+|#\d+|[a-z]+);/gi, (m, e: string) => {
    if (e[0] === "#") {
      const code = e[1].toLowerCase() === "x" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
      return code > 0 && code < 0x110000 ? String.fromCodePoint(code) : m;
    }
    return ENTITIES[e] ?? m;
  });
}

/** The readable text of an HTML page (no scripts, styles or navigation) and its title. */
export function htmlToText(html: string): { title: string; text: string } {
  const title = decodeEntities(/<title[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1] ?? "").trim();
  const body = html
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(
      /<(head|title|script|style|noscript|svg|template|nav|footer|header|form|iframe)\b[\s\S]*?<\/\1>/gi,
      " ",
    )
    .replace(/<(br|\/p|\/div|\/ul|\/ol|\/tr|\/h[1-6]|\/section|\/article|\/table)\b[^>]*>/gi, "\n")
    .replace(/<li\b[^>]*>/gi, "\n- ")
    .replace(/<\/t[dh]>/gi, " | ")
    .replace(/<[^>]+>/g, " ");
  const text = decodeEntities(body)
    .replace(/[ \t\f\v ]+/g, " ")
    .replace(/ *\n */g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  return { title, text };
}

const META_RE = /<meta\b[^>]*>/gi;
const IMG_RE = /<img\b[^>]*>/gi;
const ATTR_RE = /([a-zA-Z_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/g;

function attrsOf(tag: string): Map<string, string> {
  const attrs = new Map<string, string>();
  for (const m of tag.matchAll(ATTR_RE)) attrs.set(m[1].toLowerCase(), m[2] ?? m[3] ?? m[4] ?? "");
  return attrs;
}

/** An address found on a page, made absolute; null unless it is http(s). */
export function absoluteUrl(raw: string | null | undefined, base: string): string | null {
  if (!raw?.trim()) return null;
  try {
    const u = new URL(decodeEntities(raw.trim()), base);
    return u.protocol === "http:" || u.protocol === "https:" ? u.href : null;
  } catch {
    return null;
  }
}

/** The meta tags' content by property / name (lower case; the first of each). */
export function metaOf(html: string): Map<string, string> {
  const meta = new Map<string, string>();
  for (const tag of html.match(META_RE) ?? []) {
    const attrs = attrsOf(tag);
    const key = (attrs.get("property") ?? attrs.get("name") ?? "").toLowerCase();
    const content = attrs.get("content");
    if (key && content !== undefined && !meta.has(key)) meta.set(key, decodeEntities(content).trim());
  }
  return meta;
}

/** The picture a page names as its own (og:image, else twitter:image). */
export function mainImage(meta: Map<string, string>, pageUrl: string): string | null {
  return absoluteUrl(meta.get("og:image") ?? meta.get("og:image:url") ?? meta.get("og:image:secure_url"), pageUrl) ??
    absoluteUrl(meta.get("twitter:image") ?? meta.get("twitter:image:src"), pageUrl);
}

/** The pictures of a page, its main one first: at most `max`, without icons, SVGs and the like. */
export function pageImages(html: string, pageUrl: string, max = 10): { url: string; alt?: string }[] {
  const out = new Map<string, { url: string; alt?: string }>();
  const add = (url: string | null, alt = "") => {
    if (!url || url.length > 500 || out.has(url) || out.size >= max) return;
    if (/\.(svg|ico)$/i.test(new URL(url).pathname)) return;
    out.set(url, { url, ...(alt ? { alt } : {}) });
  };
  const meta = metaOf(html);
  add(mainImage(meta, pageUrl), meta.get("og:image:alt")?.slice(0, 100));
  for (const tag of html.match(IMG_RE) ?? []) {
    const attrs = attrsOf(tag);
    // Icons and tracking pixels say how small they are.
    if ([attrs.get("width"), attrs.get("height")].some((v) => v && Number.parseInt(v, 10) < 100)) continue;
    const src = [attrs.get("data-src"), attrs.get("src")].find((v) => v && !v.startsWith("data:"));
    add(absoluteUrl(src, pageUrl), decodeEntities(attrs.get("alt") ?? "").trim().slice(0, 100));
  }
  return [...out.values()];
}

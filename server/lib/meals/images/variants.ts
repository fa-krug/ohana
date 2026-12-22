// Smaller copies of the photos for `GET /api/images/{path}?size=`: made at the first request, kept
// under MEDIA_ROOT/variants/<size>/<the photo's path>. A photo's path is new with every upload, so
// a variant never gets stale. They are derived data: never backed up, never served by their own
// path, deleted with the photo (storage.ts `deleteImageFile`), and swept by the cleanup.

import { randomUUID } from "node:crypto";
import { existsSync, readdirSync, renameSync, rmSync, statSync } from "node:fs";
import { mkdir, rm, writeFile } from "node:fs/promises";
import { dirname, join, relative, sep } from "node:path";
import sharp from "sharp";
import type { Db } from "@/lib/db";
import { photoPaths } from "@/lib/maintenance/s3/missing";
import { readImage, resolveMediaPath, VARIANT_SIZES, VARIANTS_DIR, type VariantSize, variantPath } from "./storage";

/** A temporary file this old was left by a server that died. */
const TEMP_KEEP_MS = 60 * 60 * 1000;
const SWEEP_MS = 60 * 60 * 1000;

/** The size a request asks for; null (the full photo) for none or one there isn't. */
export function variantSize(value: string | undefined): VariantSize | null {
  return VARIANT_SIZES.find((s) => String(s) === value) ?? null;
}

/** Variants being made, by their path: requests for the same one share the work. */
const jobs = new Map<string, Promise<Buffer | null>>();

/** A photo with its longest side at most `size`: the variant kept, else made now; the full photo
 *  when it is no larger or the variant can't be made. Null when the photo's file is gone. */
export async function readVariant(rel: string, size: VariantSize): Promise<Buffer | null> {
  const path = resolveMediaPath(variantPath(rel, size));
  if (!path) return readImage(rel);
  const kept = await readImage(variantPath(rel, size));
  if (kept?.length) return kept;
  let job = jobs.get(path);
  if (!job) {
    job = makeVariant(rel, path, size).finally(() => jobs.delete(path));
    jobs.set(path, job);
  }
  return job;
}

async function makeVariant(rel: string, path: string, size: VariantSize): Promise<Buffer | null> {
  const full = await readImage(rel);
  if (!full) return null;
  try {
    const { width, height } = await sharp(full).metadata();
    if (Math.max(width, height) <= size) return full;
    const small = await sharp(full)
      .autoOrient()
      .resize({ width: size, height: size, fit: "inside", withoutEnlargement: true })
      .webp({ quality: 80 })
      .toBuffer();
    await store(rel, path, small);
    return small;
  } catch (e) {
    console.warn("[images] could not make a smaller photo:", e instanceof Error ? e.message : e);
    return full;
  }
}

async function store(rel: string, path: string, bytes: Buffer): Promise<void> {
  const temp = join(dirname(path), `.${randomUUID()}.tmp`);
  try {
    await mkdir(dirname(path), { recursive: true });
    await writeFile(temp, bytes, { flush: true });
    // Without a wait in between: a photo deleted meanwhile gets no variant any more.
    if (existsSync(resolveMediaPath(rel)!)) renameSync(temp, path);
  } finally {
    await rm(temp, { force: true }).catch(() => undefined);
  }
}

const swept = new WeakMap<Db, number>();

/** Maintenance (every hour): deletes the variants of photos that are gone or that nothing refers to
 *  any more (one finished just after the other process deleted its photo), and temporary files left
 *  behind. Returns how many files went. */
export function sweepVariants(db: Db, now: Date): number {
  const last = swept.get(db);
  if (last !== undefined && Math.abs(now.getTime() - last) < SWEEP_MS) return 0;
  swept.set(db, now.getTime());
  const root = resolveMediaPath(VARIANTS_DIR);
  if (!root || !existsSync(root)) return 0;
  let removed = 0;
  try {
    const photos = photoPaths(db);
    for (const entry of readdirSync(root, { recursive: true, withFileTypes: true })) {
      if (entry.isDirectory()) continue;
      const abs = join(entry.parentPath, entry.name);
      const [size, ...rest] = relative(root, abs).split(sep);
      const rel = rest.join("/");
      try {
        if (entry.name.endsWith(".tmp")) {
          if (now.getTime() - statSync(abs).mtimeMs < TEMP_KEEP_MS) continue;
        } else if (variantSize(size) && photos.has(rel) && existsSync(resolveMediaPath(rel)!)) continue;
        rmSync(abs, { force: true });
        removed++;
      } catch {
        // gone meanwhile, or tried again next time
      }
    }
  } catch (e) {
    console.warn("[images] could not sweep the smaller photos:", e);
  }
  return removed;
}

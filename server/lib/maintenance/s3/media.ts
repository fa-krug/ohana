// What of MEDIA_ROOT is worth a backup, as it is on disk right now.

import { access, opendir, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { blobHash, isBackedUp, TEMPORARY_FOLDERS } from "./objects";

export interface MediaFile {
  /** Relative to the media root, "/"-separated. */
  path: string;
  size: number;
  mtime: number;
}

const missing = (err: unknown) => (err as NodeJS.ErrnoException).code === "ENOENT";

/** The files below `root`, without hidden, unfinished and temporary ones. `known` tells what was
 *  backed up of a document: its contents never change, so that one isn't looked at again. A folder
 *  that can't be read fails the whole list: what isn't listed counts as gone. */
export async function listMedia(root: string, known: (path: string) => MediaFile | undefined = () => undefined): Promise<MediaFile[]> {
  const files: MediaFile[] = [];
  const walk = async (folder: string): Promise<void> => {
    let dir;
    try {
      dir = await opendir(join(root, folder));
    } catch (err) {
      if (missing(err)) return; // no media yet, or deleted just now
      throw err;
    }
    for await (const entry of dir) {
      const path = folder ? `${folder}/${entry.name}` : entry.name;
      if (entry.name.startsWith(".") || (!folder && TEMPORARY_FOLDERS.has(entry.name))) continue;
      if (entry.isDirectory()) {
        await walk(path);
        continue;
      }
      // A link is followed only at the top: a folder kept on another disk.
      if (folder && entry.isSymbolicLink()) continue;
      const before = blobHash(path) ? known(path) : undefined;
      if (before) {
        files.push(before);
        continue;
      }
      const found = await stat(join(root, path)).catch((err: unknown) => {
        if (missing(err)) return null;
        throw err;
      });
      if (found?.isDirectory()) await walk(path);
      else if (found?.isFile() && isBackedUp(path)) {
        files.push({ path, size: found.size, mtime: Math.floor(found.mtimeMs) });
      }
    }
  };
  await walk("");
  return files;
}

// A file that says "this is the media folder": written once there was something to back up, so a
// folder without any files can be told from a disk that isn't mounted.
const MARKER = ".backed-up";

export async function markMediaRoot(root: string): Promise<void> {
  await writeFile(join(root, MARKER), "Ohana backs up this folder (BACKUP_S3_*).\n", { flag: "wx" }).catch(() => undefined);
}

export async function isMarkedMediaRoot(root: string): Promise<boolean> {
  return access(join(root, MARKER)).then(() => true, () => false);
}

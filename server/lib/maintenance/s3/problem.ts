// What members of the families are told when the backup has a problem: the app shows it to every member
// of every family on the server, so it is a code with counts (`backup_state.problem`), which the app puts
// into words in its own language, and for older apps the same as an English sentence (`error`). Paths,
// families' ids, addresses and the service's own words are for the worker's log.

import { HttpError } from "@/lib/api/http";
import { S3Error } from "./client";

/** What is wrong. The codes are part of the API (docs/openapi.yaml): none is renamed, new ones may come. */
export type Problem =
  /** Nothing can be told but that the log says why. */
  | { code: "not_set_up" | "failed" }
  /** The server's disk is full. */
  | { code: "disk_full" }
  /** The storage: no answer; an answer that isn't one; refused with this status. */
  | { code: "unreachable" | "bad_answer" }
  | { code: "refused"; status: number }
  /** So many files couldn't be read. */
  | { code: "unreadable"; files: number }
  /** The media folder is empty although files were backed up from it. */
  | { code: "media_empty" }
  /** The database has them, this server doesn't. `unmounted`: the documents' folder is empty. */
  | { code: "missing"; documents: number; photos: number; unmounted: boolean };

const SEE_LOG = "the server's log says why";

const SENTENCES = {
  not_set_up: `The backup isn't set up correctly: ${SEE_LOG}`,
  failed: `The backup failed: ${SEE_LOG}`,
  disk_full: "The server's disk is full",
  unreachable: "The backup storage can't be reached",
  bad_answer: "The backup storage doesn't answer as it should",
  media_empty: "The media folder is empty: is its disk mounted?",
};

const counted = (n: number, one: string) => `${n} ${n === 1 ? one : `${one}s`}`;

/** The problem as a sentence: "1 document and 2 photos are missing on the server". */
export function problemText(problem: Problem): string {
  switch (problem.code) {
    case "refused":
      return `The backup storage refused it (${problem.status})`;
    case "unreadable":
      return `${counted(problem.files, "file")} couldn't be backed up`;
    case "missing": {
      const { documents, photos, unmounted } = problem;
      const what = [...(documents ? [counted(documents, "document")] : []), ...(photos ? [counted(photos, "photo")] : [])];
      const text = `${what.join(" and ")} ${documents + photos === 1 ? "is" : "are"} missing on the server`;
      return unmounted ? `${text}: the documents' folder is empty, is its disk mounted?` : text;
    }
    default:
      return SENTENCES[problem.code];
  }
}

/** A failure members may know the reason of; `detail` is for the log. */
export class BackupProblem extends Error {
  constructor(readonly problem: Problem, readonly detail = "") {
    super(problemText(problem));
    this.name = "BackupProblem";
  }
}

export function publicProblem(err: unknown): Problem {
  if (err instanceof BackupProblem) return err.problem;
  if (err instanceof HttpError && err.status === 507) return { code: "disk_full" };
  if (err instanceof S3Error) {
    if (err.status === 0) return { code: "unreachable" };
    return err.status < 300 ? { code: "bad_answer" } : { code: "refused", status: err.status };
  }
  return { code: "failed" };
}

/** The same for the log, with everything. */
export function logMessage(err: unknown): string {
  if (err instanceof BackupProblem) return err.detail ? `${err.message}: ${err.detail}` : err.message;
  return err instanceof Error && err.message ? err.message : String(err);
}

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
  /** The connection test (Settings → Administration): the access key or its secret is refused; the
   *  bucket doesn't exist; the bucket is in another region (`region`, when the storage says which). */
  | { code: "key_refused" | "no_bucket" }
  | { code: "wrong_region"; region: string | null }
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
  key_refused: "The backup storage refused the access key or its secret",
  no_bucket: "The bucket doesn't exist",
};

const counted = (n: number, one: string) => `${n} ${n === 1 ? one : `${one}s`}`;

/** The problem as a sentence: "1 document and 2 photos are missing on the server". */
export function problemText(problem: Problem): string {
  switch (problem.code) {
    case "refused":
      return `The backup storage refused it (${problem.status})`;
    case "wrong_region":
      return `The bucket is in another region${problem.region ? ` (${problem.region})` : ""}`;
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

const KEY_REFUSED = new Set(["InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "InvalidSecurity", "Unauthorized"]);
const WRONG_REGION = new Set(["PermanentRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException", "InvalidRegion"]);

/** For the connection test: like publicProblem, and the storage's codes told apart further. */
export function connectionProblem(err: unknown): Problem {
  if (err instanceof S3Error && err.status !== 0) {
    if (err.code === "NoSuchBucket") return { code: "no_bucket" };
    if (WRONG_REGION.has(err.code) || (err.status >= 300 && err.status < 400)) return { code: "wrong_region", region: err.region };
    if (KEY_REFUSED.has(err.code)) return { code: "key_refused" };
  }
  return publicProblem(err);
}

/** The same for the log, with everything. */
export function logMessage(err: unknown): string {
  if (err instanceof BackupProblem) return err.detail ? `${err.message}: ${err.detail}` : err.message;
  return err instanceof Error && err.message ? err.message : String(err);
}

// What members of the families are told when the backup has a problem: the app shows
// `backup_state.error` to every member of every family on the server, so it is a plain sentence with
// counts. Paths, families' ids, addresses and the service's own words are for the worker's log.

import { HttpError } from "@/lib/api/http";
import { S3Error } from "./client";

const SEE_LOG = "the server's log says why";

/** A problem whose message is fit for everybody; `detail` is for the log. */
export class BackupProblem extends Error {
  constructor(message: string, readonly detail = "") {
    super(message);
    this.name = "BackupProblem";
  }
}

export const NOT_SET_UP = `The backup isn't set up correctly: ${SEE_LOG}`;

export function publicMessage(err: unknown): string {
  if (err instanceof BackupProblem) return err.message;
  if (err instanceof HttpError && err.status === 507) return "The server's disk is full";
  if (err instanceof S3Error) {
    if (err.status === 0) return "The backup storage can't be reached";
    return err.status < 300 ? "The backup storage doesn't answer as it should" : `The backup storage refused it (${err.status})`;
  }
  return `The backup failed: ${SEE_LOG}`;
}

/** The same for the log, with everything. */
export function logMessage(err: unknown): string {
  if (err instanceof BackupProblem) return err.detail ? `${err.message}: ${err.detail}` : err.message;
  return err instanceof Error && err.message ? err.message : String(err);
}

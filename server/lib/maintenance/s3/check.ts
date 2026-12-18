// The connection test of Settings → Administration (POST /api/v1/admin/settings/backup/test): with
// the settings as they would be saved, one small object is written under the prefix, read back,
// found in the list and deleted. Says what is wrong as a problem code (problem.ts); no secret in the
// answer or the log.

import { randomBytes } from "node:crypto";
import { S3Client, type S3ClientOptions } from "./client";
import type { BackupS3Config } from "./config";
import { BackupProblem, connectionProblem, logMessage, type Problem } from "./problem";

export interface ConnectionTest {
  ok: boolean;
  problem: Problem | null;
}

/** A test asks once and waits less: an administrator is looking at it. */
const TIMEOUT_MS = 20_000;

async function* bytes(data: Buffer): AsyncIterable<Uint8Array> {
  yield data;
}

async function readAll(body: AsyncIterable<Uint8Array>): Promise<Buffer> {
  const parts: Buffer[] = [];
  for await (const part of body) parts.push(Buffer.from(part));
  return Buffer.concat(parts);
}

export async function testBackupConnection(
  config: BackupS3Config,
  opts: { client?: Omit<S3ClientOptions, "signal">; log?: (msg: string) => void } = {},
): Promise<ConnectionTest> {
  const log = opts.log ?? ((m) => console.log(`[backup] ${m}`));
  const client = new S3Client(config, { timeoutMs: TIMEOUT_MS, sleep: async () => undefined, ...opts.client });
  const key = `ohana-connection-test-${randomBytes(8).toString("hex")}`;
  const data = Buffer.from(`Ohana's connection test, ${new Date().toISOString()}: this object is deleted at once.\n`);
  let written = false;
  try {
    await client.put(key, bytes(data), data.length);
    written = true;
    const got = await client.get(key);
    if (!got || !(await readAll(got.body)).equals(data)) {
      throw new BackupProblem({ code: "bad_answer" }, "the test object didn't come back as written");
    }
    let listed = false;
    for await (const object of client.list(key)) if (object.key === key) listed = true;
    if (!listed) throw new BackupProblem({ code: "bad_answer" }, "the test object isn't in the bucket's list");
    await client.delete(key);
    written = false;
    log(`connection test to ${new URL(config.endpoint).host}, bucket ${config.bucket}: fine`);
    return { ok: true, problem: null };
  } catch (err) {
    log(`connection test to ${new URL(config.endpoint).host}, bucket ${config.bucket} failed: ${logMessage(err)}`);
    return { ok: false, problem: connectionProblem(err) };
  } finally {
    if (written) await client.delete(key).catch(() => undefined);
  }
}

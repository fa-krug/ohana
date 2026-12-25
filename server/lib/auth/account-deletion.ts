// Deleting one's own account: from the app (DELETE /me/account, with the password) or on the
// server's account page (http/auth-api.ts: the password, or a passkey). What an administrator
// deletes is lib/admin/users.ts `deleteUser`, whose rules for the families it leaves behind apply
// here too; but a family nobody else is in goes with its only member, its data and files.
//
// The last administrator can't: nobody could manage the server any more, and one without any
// accounts would offer /setup to whoever comes first.

import { and, eq, ne } from "drizzle-orm";
import { removeAccount } from "@/lib/admin/users";
import type { Db } from "@/lib/db";
import { users } from "@/lib/db/schema";
import { dropFamily, listFamiliesOf } from "@/lib/families/manage";
import { AuthError } from "./errors";
import { hasUsablePassword, verifyPassword } from "./password";
import { WRONG_PASSWORD, withPasswordCheck } from "./rate-limit";
import type { User } from "./tokens";

export const LAST_ADMIN = "You are the only administrator. Make someone else an administrator first.";

export interface AccountDeletion {
  /** How it is confirmed: with the password, or (an account without one) with a passkey on the
   *  server's account page. */
  confirm: "password" | "passkey";
  /** Why it can't be deleted now; null: it can. */
  blocked: "last_admin" | null;
  /** Their families; `deleted`: they are its only member, so it goes too. */
  families: { id: string; name: string; deleted: boolean }[];
}

/** Whether nobody else could administrate: another administrator who never signed in (no password
 *  or passkey yet) doesn't count. */
function isLastAdmin(db: Pick<Db, "select">, user: Pick<User, "id" | "isAdmin">): boolean {
  if (!user.isAdmin) return false;
  return !db
    .select({ id: users.id })
    .from(users)
    .where(and(eq(users.isAdmin, true), ne(users.id, user.id), ne(users.onboardingStep, "SET_CREDENTIALS")))
    .limit(1)
    .get();
}

export function accountDeletion(db: Db, user: User): AccountDeletion {
  return {
    confirm: hasUsablePassword(user.password) ? "password" : "passkey",
    blocked: isLastAdmin(db, user) ? "last_admin" : null,
    families: listFamiliesOf(db, user.id).map(({ id, name, memberCount }) => ({ id, name, deleted: memberCount === 1 })),
  };
}

/** Deletes the account, once its owner confirmed it: with its tokens, passkeys, chats, photos and
 *  the families they are the only member of. 409 for the last administrator. */
export function deleteOwnAccount(db: Db, userId: string): void {
  const cleanUp = db.transaction(
    (tx) => {
      // Checked in here: others may have left, joined or lost their rights since it was shown.
      const user = tx.select().from(users).where(eq(users.id, userId)).get();
      if (!user) throw new AuthError(404, "User not found.");
      if (isLastAdmin(tx, user)) throw new AuthError(409, LAST_ADMIN);
      const families = listFamiliesOf(tx, userId)
        .filter((f) => f.memberCount === 1)
        .map((f) => dropFamily(tx, f.id));
      return [...families, removeAccount(tx, userId)];
    },
    { behavior: "immediate" },
  );
  for (const files of cleanUp) files(db);
}

/** Deletes the account confirmed with its password; a wrong one counts as a failed sign-in. */
export async function deleteAccountWithPassword(db: Db, user: User, currentPassword: unknown, now: Date): Promise<void> {
  if (accountDeletion(db, user).blocked) throw new AuthError(409, LAST_ADMIN);
  if (!hasUsablePassword(user.password)) throw new AuthError(400, "Confirm with a passkey on the server's account page.");
  await withPasswordCheck(db, user, now, async () => {
    if (typeof currentPassword !== "string" || !currentPassword || !(await verifyPassword(user.password, currentPassword))) {
      throw new AuthError(400, WRONG_PASSWORD);
    }
  });
  deleteOwnAccount(db, user.id);
}

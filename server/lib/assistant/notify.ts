// "Assistant turn finished" (phase 7's notifications everywhere): when a turn that ran for a
// while (the settings' `advanced.assistantNotifyAfterSeconds`, 30) ends and nobody follows the chat (the app's open
// stream marks it as seen every 15 s; none in the last minute), the family's channels for the
// event get a message with a link to the chat's page. Off by default (Settings → Household).
// Stopped turns are not told (the user stopped them).

import { getAppUrl } from "@/lib/auth/config";
import type { Db } from "@/lib/db";
import { familyLocale, translator } from "@/lib/notifications/locale";
import { notifyEvent } from "@/lib/notifications/prefs";
import type { Sender } from "@/lib/notifications";
import type { RelayClient } from "@/lib/push/relay";
import type { ChatRow } from "./store";
import { serverSettings } from "@/lib/settings/current";

/** A follower that looked this recently counts as looking. */
export const SEEN_WINDOW_MS = 60_000;

/** The settings' `advanced.assistantNotifyAfterSeconds`. */
export function notifyAfterMs(): number {
  return serverSettings().advanced.assistantNotifyAfterSeconds * 1000;
}

/** Notifies about a finished turn if it is worth it; true when a message went out. */
export async function notifyTurnFinished(
  db: Db,
  chat: ChatRow,
  info: { startedAt: number; outcome: "answered" | "failed" | "stopped" },
  opts: { now?: number; send?: Sender; push?: RelayClient; afterMs?: number } = {},
): Promise<boolean> {
  const now = opts.now ?? Date.now();
  if (info.outcome === "stopped") return false;
  if (now - info.startedAt < (opts.afterMs ?? notifyAfterMs())) return false;
  const seen = chat.seen_at ? Date.parse(chat.seen_at) : 0;
  if (now - seen < SEEN_WINDOW_MS) return false;
  const t = translator(familyLocale(db, chat.family_id));
  const page = typeof chat.context?.page === "string" ? chat.context.page : "overview";
  const path = page === "overview" ? "" : `/${page}`;
  const res = await notifyEvent(
    db,
    chat.family_id,
    "assistant_turn_finished",
    {
      title: t(info.outcome === "failed" ? "notifications.assistant.failed" : "notifications.assistant.title"),
      body: chat.title || t("notifications.assistant.untitled"),
      url: `${getAppUrl()}/f/${chat.family_id}${path}`,
      collapseKey: `chat:${chat.id}`,
    },
    // The app: only the devices of the chat's own user (the channels are the family's).
    { send: opts.send, push: opts.push, userIds: [chat.user_id] },
  );
  return !!res && res.sent > 0;
}

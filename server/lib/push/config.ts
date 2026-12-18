// Push to the app (phase 9): the relay this server sends through. A self-hosted server can't
// sign APNs requests for the App Store app (that takes the developer's key), so fa-krug runs a
// relay that holds the key and forwards end-to-end encrypted payloads (relay/). The server's
// settings choose it (`services.pushRelayUrl`, Settings → Administration): fa-krug's by default,
// empty turns push to the app off.

import { serverSettings } from "@/lib/settings/current";
import type { ServerSettings } from "@/lib/settings/schema";

export { DEFAULT_PUSH_RELAY_URL } from "@/lib/settings/schema";

/** The relay's base URL without a trailing slash, or null when push is off. */
export function pushRelayUrl(settings: ServerSettings = serverSettings()): string | null {
  return settings.services.pushRelayUrl.replace(/\/+$/, "") || null;
}

/** Two relay URLs name the same relay (case of the host, a trailing slash). */
export function sameRelay(a: string, b: string): boolean {
  try {
    const x = new URL(a);
    const y = new URL(b);
    const path = (u: URL) => u.pathname.replace(/\/+$/, "");
    return x.origin === y.origin && path(x) === path(y);
  } catch {
    return false;
  }
}

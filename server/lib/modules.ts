// The server's modules (no imports, so the settings and server-info can both use it).

export const MODULES = ["calendar", "finance", "meals", "appointments", "chores", "assistant", "knowledge", "health"] as const;
export type ModuleName = (typeof MODULES)[number];

/** Modules that can be turned off (the calendar can't: the overview and the events use it). */
export const OPTIONAL_MODULES = ["finance", "meals", "appointments", "chores", "assistant", "knowledge", "health"] as const satisfies readonly ModuleName[];
export type OptionalModule = (typeof OPTIONAL_MODULES)[number];

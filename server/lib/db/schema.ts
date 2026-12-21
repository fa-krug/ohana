import { sql } from "drizzle-orm";
import {
  type AnySQLiteColumn,
  blob,
  check,
  foreignKey,
  index,
  integer,
  primaryKey,
  real,
  sqliteTable,
  text,
  uniqueIndex,
} from "drizzle-orm/sqlite-core";

// ---- accounts ----

export const users = sqliteTable("users", {
  id: text("id").primaryKey(),
  /** The sign-in name: an email address, or a plain name like "admin"; lowercase. */
  email: text("email").notNull().unique(),
  name: text("name").notNull().default(""),
  password: text("password").notNull().default(""), // hash string; "" = unusable (passkey-only)
  isAdmin: integer("is_admin", { mode: "boolean" }).notNull().default(false),
  preferredLanguage: text("preferred_language").notNull().default("en"),
  /** The family "/" opens; null: the first one the user is a member of. */
  lastFamilyId: text("last_family_id").references(() => families.id, { onDelete: "set null" }),
  onboardingStep: text("onboarding_step").notNull().default("COMPLETED"),
  createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
});

/** A sign-in session, a personal API token, or a one-time setup link. Only the SHA-256
 *  of the token is stored, so a copy of the database signs nobody in. */
export const authTokens = sqliteTable(
  "auth_tokens",
  {
    id: text("id").primaryKey(),
    hash: text("hash").notNull().unique(),
    userId: text("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    kind: text("kind").notNull(), // session | api | setup
    name: text("name").notNull().default(""),
    /** A session opened with a setup link: may set a new password without the current one. */
    canReset: integer("can_reset", { mode: "boolean" }).notNull().default(false),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
    lastUsedAt: integer("last_used_at", { mode: "timestamp" }),
    expiresAt: integer("expires_at", { mode: "timestamp" }),
    /** An agent token (an API token the app mints for an outside AI agent, 1 hour): it only
     *  works for this family's API (`lib/auth/token-scope.ts`). Null: the whole account's. */
    familyId: text("family_id").references((): AnySQLiteColumn => families.id, { onDelete: "cascade" }),
  },
  (t) => ({
    authTokensUserKindIdx: index("auth_tokens_user_kind_idx").on(t.userId, t.kind),
  }),
);

/** A device of the app that gets push notifications through the relay (phase 9). Tied to the
 *  API token that registered it: signing out or revoking the token removes it. `relay_token`
 *  (what the relay sends to) and `key` (the device's AES-256 key for the payloads) are sealed
 *  with lib/secrets.ts. */
export const pushDevices = sqliteTable("push_devices", {
  id: text("id").primaryKey(),
  userId: text("user_id")
    .notNull()
    .references(() => users.id, { onDelete: "cascade" }),
  tokenId: text("token_id")
    .notNull()
    .unique()
    .references(() => authTokens.id, { onDelete: "cascade" }),
  platform: text("platform").notNull(), // ios | macos
  relayToken: text("relay_token").notNull(),
  key: text("key").notNull(),
  /** JSON array of family ids this device doesn't want pushes for. */
  mutedFamilyIds: text("muted_family_ids").notNull().default("[]"),
  createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  updatedAt: integer("updated_at", { mode: "timestamp" }).notNull(),
  lastSentAt: integer("last_sent_at", { mode: "timestamp" }),
  lastError: text("last_error"),
});

export const passkeyCredentials = sqliteTable("passkey_credentials", {
  id: text("id").primaryKey(),
  userId: text("user_id")
    .notNull()
    .references(() => users.id, { onDelete: "cascade" }),
  credentialId: blob("credential_id", { mode: "buffer" }).notNull().unique(),
  publicKey: blob("public_key", { mode: "buffer" }).notNull(),
  signCount: integer("sign_count").notNull().default(0),
  deviceName: text("device_name").notNull().default(""),
  createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  lastUsedAt: integer("last_used_at", { mode: "timestamp" }),
});

/** Failed attempts per key (e.g. a sign-in name) and window, to slow down guessing. */
export const rateLimits = sqliteTable(
  "rate_limits",
  {
    key: text("key").notNull(),
    windowStart: integer("window_start", { mode: "timestamp" }).notNull(),
    count: integer("count").notNull().default(0),
  },
  (t) => ({ pk: primaryKey({ columns: [t.key, t.windowStart] }) }),
);

// ---- families ----

export const families = sqliteTable("families", {
  id: text("id").primaryKey(),
  name: text("name").notNull(),
  /** Home address (geocoded with Photon): the origin for distances, e.g. to a practice. */
  homeAddress: text("home_address"),
  homeLat: real("home_lat"),
  homeLng: real("home_lng"),
  /** The family's photo: a 512² WebP's path under MEDIA_ROOT (lib/families/photos.ts), or null. */
  photo: text("photo"),
  /** The photo's upright original (at most 2048², WebP) the square was cut from, or null. */
  photoOriginal: text("photo_original"),
  /** The square's crop of the original as JSON {x, y, w, h} (fractions), or null (sharp's pick). */
  photoCrop: text("photo_crop"),
  createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  updatedAt: integer("updated_at", { mode: "timestamp" }).notNull(),
});

export const familyMembers = sqliteTable(
  "family_members",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    userId: text("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    role: text("role").notNull().default("editor"), // editor | viewer
    /** "YYYY-MM-DD", or null when not known; per family, like a member without an account's. */
    birthday: text("birthday"),
    /** A key of MEMBER_COLORS (lib/families/colors.ts): their entry types' colors. */
    color: text("color").notNull().default("blue"),
    /** Their photo in this family: a WebP's path under MEDIA_ROOT (lib/families/photos.ts), or null. */
    photo: text("photo"),
    /** The photo's upright original (at most 2048², WebP) the square was cut from, or null. */
    photoOriginal: text("photo_original"),
    /** The square's crop of the original as JSON {x, y, w, h} (fractions), or null (sharp's pick). */
    photoCrop: text("photo_crop"),
    joinedAt: integer("joined_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.familyId, t.userId] }),
    familyMembersUserIdIdx: index("family_members_user_id_idx").on(t.userId),
  }),
);

/** A family member without an account (a child, a grandparent): a name the family's modules
 *  can refer to. An invite for them (`invites.person_id`) turns them into an account member. */
export const familyPeople = sqliteTable(
  "family_people",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    /** "YYYY-MM-DD", or null when not known. */
    birthday: text("birthday"),
    /** A key of MEMBER_COLORS (lib/families/colors.ts). */
    color: text("color").notNull().default("blue"),
    /** Their photo: a WebP's path under MEDIA_ROOT (lib/families/photos.ts), or null. */
    photo: text("photo"),
    /** The photo's upright original (at most 2048², WebP) the square was cut from, or null. */
    photoOriginal: text("photo_original"),
    /** The square's crop of the original as JSON {x, y, w, h} (fractions), or null (sharp's pick). */
    photoCrop: text("photo_crop"),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({ familyPeopleFamilyNameIdx: uniqueIndex("family_people_family_name_idx").on(t.familyId, t.name) }),
);

export const invites = sqliteTable(
  "invites",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    createdById: text("created_by_id").references(() => users.id, { onDelete: "set null" }),
    code: text("code").notNull(),
    role: text("role").notNull().default("editor"),
    /** The person without an account this invite is for: accepting it replaces them. */
    personId: text("person_id").references(() => familyPeople.id, { onDelete: "cascade" }),
    expiresAt: integer("expires_at", { mode: "timestamp" }).notNull(),
    usedById: text("used_by_id").references(() => users.id, { onDelete: "set null" }),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({ invitesCodeIdx: uniqueIndex("invites_code_idx").on(t.code) }),
);

// ---- calendar ----

/** An entry type (e.g. Vacation) belongs to one year; each year of a family has its own set. */
export const calEntryTypes = sqliteTable(
  "cal_entry_types",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    year: integer("year").notNull(),
    /** Unique within the family's year (a slug of the name, e.g. "vacation"). */
    id: text("id").notNull(),
    name: text("name").notNull(),
    /** Whose type it is: an account (`memberUserId`) or a member without one
     *  (`memberPersonId`), or nobody; its color comes from theirs. */
    memberUserId: text("member_user_id").references(() => users.id, { onDelete: "set null" }),
    memberPersonId: text("member_person_id").references(() => familyPeople.id, { onDelete: "set null" }),
    /** A nobody's type's own color, a palette key (`lib/families/colors.ts`); null: gray. A
     *  member's type takes theirs (set to null when it gets one). */
    colorKey: text("color_key"),
    role: text("role").notNull().default("none"), // none | needs_cover | covers | day_off
    /** An SF Symbol name the app draws; null: the role's (`lib/calendar/icons.ts`). */
    icon: text("icon"),
    position: integer("position").notNull().default(0),
    /** The whole family is away from home on its days: the meal plan leaves them out. */
    away: integer("away", { mode: "boolean" }).notNull().default(false),
    /** Its days go to Apple Calendar when a device syncs the family's calendar there. */
    appleSync: integer("apple_sync", { mode: "boolean" }).notNull().default(true),
    /** A "covers" type's days show in the app's calendar cells and the overview and go to Apple
     *  Calendar only where they cover a "needs cover" day (the others stay stored and count). */
    coverOnly: integer("cover_only", { mode: "boolean" }).notNull().default(false),
  },
  (t) => ({ pk: primaryKey({ columns: [t.familyId, t.year, t.id] }) }),
);

/** A type on a day. The type is one of the day's year (`year` is the day's year), so deleting
 *  a type deletes its entries. */
export const calEntries = sqliteTable(
  "cal_entries",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    day: text("day").notNull(), // YYYY-MM-DD
    year: integer("year").notNull(),
    typeId: text("type_id").notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.familyId, t.day, t.typeId] }),
    type: foreignKey({
      columns: [t.familyId, t.year, t.typeId],
      foreignColumns: [calEntryTypes.familyId, calEntryTypes.year, calEntryTypes.id],
    }).onDelete("cascade"),
    calEntriesTypeIdx: index("cal_entries_type_idx").on(t.familyId, t.year, t.typeId),
    yearOfDay: check("cal_entries_year_of_day", sql`${t.year} = cast(substr(${t.day}, 1, 4) as integer)`),
  }),
);

/** An icon and/or comment on a day; independent of entries (no role, no coverage). */
export const calNotes = sqliteTable(
  "cal_notes",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    day: text("day").notNull(),
    /** An SF Symbol name the app draws, or "" (none). */
    icon: text("icon").notNull().default(""),
    comment: text("comment").notNull().default(""),
  },
  (t) => ({ pk: primaryKey({ columns: [t.familyId, t.day] }) }),
);

// ---- modules (one file each) ----

export * from "./schema/notifications";
export * from "./schema/appointments";
export * from "./schema/meals";
export * from "./schema/finance";
export * from "./schema/connections";
export * from "./schema/assistant";
export * from "./schema/digest";
export * from "./schema/chores";
export * from "./schema/holidays";
export * from "./schema/knowledge";
export * from "./schema/health";
export * from "./schema/backup";
export * from "./schema/push-files";
export * from "./schema/settings";

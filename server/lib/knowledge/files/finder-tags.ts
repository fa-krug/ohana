// Finder's tags of a file: the file's tags and the names of its people side by side (FileItem `tags`,
// `people`), as the File Provider extension shows them. A list of them edited in Finder comes back
// (PATCH …/items/{id} `finderTags`) and is split again: what is a tag stays one, a person's name
// keeps (or, a member's, makes) them one of the file's people, anything else is a new tag.

import type { Db } from "@/lib/db";
import { HttpError } from "@/lib/api/http";
import { familyNames } from "@/lib/families/people";
import { MAX_DOCUMENT_PEOPLE, documentPeopleIds, parseJsonArray, setDocumentPeople } from "../documents";
import { MAX_TAGS } from "../input";
import { entryOf } from "./entries";
import type { FilePerson } from "./items";
import { type NodePatch, patchNode } from "./store";
import { type NodeRow, requireNode } from "./tree";

/** How names are compared: NFC, trimmed, case ignored. */
export const finderKey = (name: string) => name.normalize("NFC").trim().toLowerCase();

/**
 * Splits Finder's list (`names`, in Finder's order) by the file's tags (`tags`), its people (`people`,
 * in order) and the family's members (`members`, familyNames' order). Each name is a tag when a tag
 * has that name (case ignored; Finder's spelling is kept); else it keeps the people of that name; else
 * it adds the first member of that name; else it is a new tag. A person stays whose name is in the
 * list at all, so a tag and a person of one name go together (both stay, or both go). The people:
 * those who stay in their order, then those added in Finder's, at most MAX_DOCUMENT_PEOPLE.
 */
export function splitFinderTags(
  names: readonly string[],
  tags: readonly string[],
  people: readonly FilePerson[],
  members: readonly FilePerson[],
): { tags: string[]; people: string[] } {
  const tagKeys = new Set(tags.map(finderKey));
  const peopleKeys = new Set(people.map((p) => finderKey(p.name)));
  const named = new Set<string>();
  const outTags: string[] = [];
  const added: string[] = [];
  for (const name of names) {
    const key = finderKey(name);
    if (!key) continue;
    named.add(key);
    if (tagKeys.has(key) || peopleKeys.has(key)) {
      if (tagKeys.has(key)) outTags.push(name);
      continue;
    }
    const member = members.find((m) => finderKey(m.name) === key);
    if (member) added.push(member.id);
    else outTags.push(name);
  }
  const kept = people.filter((p) => named.has(finderKey(p.name))).map((p) => p.id);
  return { tags: outTags, people: [...new Set([...kept, ...added])].slice(0, MAX_DOCUMENT_PEOPLE) };
}

/**
 * Finder's list of a new file (upload `finderTags`): it has no tags or people yet, so a member's name
 * (the first of that name) makes them one of its people, anything else is a tag (400 beyond MAX_TAGS).
 */
export function splitNewFinderTags(db: Db, familyId: string, finderTags: string[]): { tags: string[]; people: string[] } {
  const members = familyNames(db, familyId).map(({ id, name }) => ({ id, name }));
  const split = splitFinderTags(finderTags, [], [], members);
  return { tags: atMost(split.tags), people: split.people };
}

/** The tags of Finder's list: 400 for more than a file takes. */
function atMost(tags: string[]): string[] {
  if (tags.length > MAX_TAGS) throw new HttpError(400, `finderTags: at most ${MAX_TAGS} tags`);
  return tags;
}

/**
 * A PATCH with Finder's list (`finderTags`) in place of `tags`, in one transaction: the tags (and the
 * rest of `patch`) as patchNode takes them, the people (only when they change) as an editor sets them
 * (from now on the card no longer does). A file without a document has no people: everything is a tag.
 * A file in the trash takes only the tags: its people don't change there.
 */
export function patchFinderTags(db: Db, familyId: string, id: string, patch: NodePatch, finderTags: string[], now: Date): NodeRow {
  return db.transaction(
    (outer) => {
      const tx = outer as unknown as Db;
      const node = requireNode(tx, familyId, id);
      const entry = node.kind === "file" ? entryOf(tx, node.id) : null;
      const tags = parseJsonArray<string>(node.tags) ?? [];
      if (!entry) return patchNode(tx, familyId, id, { ...patch, tags: atMost(finderTags) }, now);

      const members = familyNames(tx, familyId).map(({ id, name }) => ({ id, name }));
      const names = new Map(members.map((m) => [m.id, m.name]));
      const people = (documentPeopleIds(tx, [entry.id]).get(entry.id) ?? []).flatMap((m) => (names.has(m) ? [{ id: m, name: names.get(m)! }] : []));
      const split = splitFinderTags(finderTags, tags, people, members);
      patchNode(tx, familyId, id, { ...patch, tags: atMost(split.tags) }, now);
      if (!node.trashedWith && split.people.join() !== people.map((p) => p.id).join()) {
        setDocumentPeople(tx, familyId, entry.id, split.people, now);
      }
      return requireNode(tx, familyId, id);
    },
    { behavior: "immediate" },
  );
}

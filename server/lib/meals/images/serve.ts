import { eq } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { families, familyMembers, familyPeople, recipes } from "@/lib/db/schema";
import { getRole } from "@/lib/families/roles";
import { readImage } from "./storage";
import { readVariant, variantSize } from "./variants";

/** The family an image under MEDIA_ROOT belongs to: a recipe's photo, a member's, a
 *  person's or the family's photo or its original (lib/families/photos.ts); null when nothing refers to it. */
function ownerFamily(db: Db, relative: string): string | null {
  if (!relative) return null;
  return (
    db.select({ familyId: recipes.familyId }).from(recipes).where(eq(recipes.image, relative)).get()?.familyId ??
    db.select({ familyId: familyMembers.familyId }).from(familyMembers).where(eq(familyMembers.photo, relative)).get()
      ?.familyId ??
    db.select({ familyId: familyPeople.familyId }).from(familyPeople).where(eq(familyPeople.photo, relative)).get()
      ?.familyId ??
    db
      .select({ familyId: familyMembers.familyId })
      .from(familyMembers)
      .where(eq(familyMembers.photoOriginal, relative))
      .get()?.familyId ??
    db
      .select({ familyId: familyPeople.familyId })
      .from(familyPeople)
      .where(eq(familyPeople.photoOriginal, relative))
      .get()?.familyId ??
    db.select({ id: families.id }).from(families).where(eq(families.photo, relative)).get()?.id ??
    db.select({ id: families.id }).from(families).where(eq(families.photoOriginal, relative)).get()?.id ??
    null
  );
}

/** The response for an image under MEDIA_ROOT (a recipe's or a member's photo or original): only members
 *  of its family get it (404 for everyone else, so an image's existence isn't revealed). Paths
 *  are unique per upload, so they can be cached for good (privately). `size` ("200" | "800"): a
 *  smaller one with that longest side (variants.ts); anything else gives the full photo. */
export async function serveImage(db: Db, userId: string | null, relative: string, size?: string): Promise<Response> {
  if (!userId) return new Response("Not signed in", { status: 401 });
  const familyId = ownerFamily(db, relative);
  if (!familyId || !getRole(db, familyId, userId)) return new Response("Not found", { status: 404 });
  const side = variantSize(size);
  const bytes = await (side ? readVariant(relative, side) : readImage(relative));
  if (!bytes) return new Response("Not found", { status: 404 });
  return new Response(new Uint8Array(bytes), {
    status: 200,
    headers: {
      "Content-Type": "image/webp",
      "Cache-Control": "private, max-age=31536000, immutable",
    },
  });
}

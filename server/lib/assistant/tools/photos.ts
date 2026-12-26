// Pictures: getting one from the web (kept with the chat, chat-photos.ts) and setting it, or one
// the user attached, as the photo of a recipe, of the family or of a member. Editors only (both are
// tools that write); an agent token's turn sets no member's photo, as the token itself can't.

import sharp from "sharp";
import { HttpError } from "@/lib/api/http";
import { AuthError } from "@/lib/auth/errors";
import { AGENT_HOLD } from "@/lib/auth/token-scope";
import { familyNames } from "@/lib/families/people";
import { processOriginal } from "@/lib/families/photos";
import { moduleEnabled } from "@/lib/server-info";
import { checkRoom, imageOf, keepImage, type PhotoContext, type PhotoTarget, replacePhoto } from "../chat-photos";
import { fetchImage, mainImage, metaOf } from "../net";
import type { Tool, ToolContext } from "./common";
import { findRecipe } from "./meals";

const PHRASES = {
  en: {
    recipe: (t: string) => `Set the photo of the recipe “${t}”`,
    family: () => "Set the family’s photo",
    member: (n: string) => `Set the photo of ${n}`,
  },
  de: {
    recipe: (t: string) => `Foto des Rezepts „${t}“ festgelegt`,
    family: () => "Foto der Familie festgelegt",
    member: (n: string) => `Foto von ${n} festgelegt`,
  },
};

const str = (v: unknown) => (typeof v === "string" ? v.trim() : "");

function photoContext(ctx: ToolContext): PhotoContext {
  if (!ctx.chatId || !ctx.userId) throw new HttpError(400, "Pictures need a chat");
  return { db: ctx.db, familyId: ctx.familyId, chatId: ctx.chatId, userId: ctx.userId };
}

/** What photo is meant, and its name for the user. */
function targetOf(ctx: ToolContext, args: Record<string, unknown>): { target: PhotoTarget; name: string } {
  switch (args.of) {
    case "family":
      return { target: { kind: "family" }, name: "" };
    case "recipe": {
      if (!moduleEnabled("meals")) throw new HttpError(404, "There are no recipes on this server");
      const recipe = findRecipe(ctx.db, ctx.familyId, args.recipe);
      return { target: { kind: "recipe", id: recipe.id }, name: recipe.title };
    }
    case "member": {
      if (ctx.agent) throw new AuthError(403, AGENT_HOLD);
      const ref = str(args.member);
      const members = familyNames(ctx.db, ctx.familyId);
      const low = ref.toLocaleLowerCase();
      const byId = members.filter((m) => m.id === ref);
      const found = byId.length ? byId : members.filter((m) => m.name.toLocaleLowerCase() === low);
      if (found.length > 1) {
        throw new HttpError(409, `Several members are called “${ref}”: give the id (${found.map((m) => m.id).join(", ")})`);
      }
      if (!found.length) throw new HttpError(404, `“${ref}” isn't one of: ${members.map((m) => m.name).join(", ")}`);
      const [m] = found;
      return { target: { kind: m.account ? "member" : "person", id: m.id }, name: m.name };
    }
  }
  throw new HttpError(400, "of must be recipe, family or member");
}

export const photoTools: Record<string, Tool> = {
  download_image: {
    write: true,
    spec: {
      name: "download_image",
      description:
        "Downloads a picture from the web (JPEG, PNG, WebP, GIF or AVIF, at most 10 MB) to the family's server and keeps it with this chat. url: the picture's own address, or a web page's to get its main picture; fetch_page lists a page's pictures. Returns its id (image) for set_photo, and its size in pixels. It changes nothing by itself.",
      parameters: {
        type: "object",
        properties: { url: { type: "string", description: "http or https" } },
        required: ["url"],
      },
    },
    async run(args, ctx) {
      const at = photoContext(ctx);
      checkRoom(at);
      let found = await fetchImage(str(args.url), ctx.net, ctx.signal);
      if ("html" in found) {
        const main = mainImage(metaOf(found.html), found.url);
        if (!main) throw new HttpError(422, "That page names no main picture: give a picture's own address (fetch_page lists the page's)");
        found = await fetchImage(main, ctx.net, ctx.signal);
      }
      if ("html" in found) throw new HttpError(415, "That's a web page, no picture");
      // Drawn anew: only pixels are kept. An SVG is no photo (and is a program of its own).
      const { format } = await sharp(found.bytes).metadata().catch(() => ({ format: undefined }));
      if (!format || format === "svg") throw new HttpError(415, "That's no picture Ohana can read");
      const webp = await processOriginal(found.bytes);
      const { width, height } = await sharp(webp).metadata();
      return {
        result: { image: keepImage(at, webp), width, height, source: found.url },
        summary: `${new URL(found.url).hostname}, ${width} × ${height}`,
      };
    },
  },

  set_photo: {
    write: true,
    spec: {
      name: "set_photo",
      description:
        'Sets the photo of a recipe, of the family or of a family member, replacing the one before (the user can undo it). image: the id download_image returned, or "attached" for the picture the user attached to their latest message with pictures ("attached:2" for its second one). The family\'s and members\' photos are cut to a square.',
      parameters: {
        type: "object",
        properties: {
          of: { type: "string", enum: ["recipe", "family", "member"] },
          recipe: { type: "string", description: "of recipe: its id or title" },
          member: { type: "string", description: "of member: their name or id" },
          image: { type: "string" },
        },
        required: ["of", "image"],
      },
    },
    async run(args, ctx) {
      const at = photoContext(ctx);
      const { target, name } = targetOf(ctx, args);
      const image = await processOriginal(imageOf(at, str(args.image)));
      const undo = await replacePhoto(at, target, image, ctx.now?.() ?? new Date());
      const recipe = target.kind === "recipe";
      const phrases = PHRASES[ctx.lang];
      const summary = recipe ? phrases.recipe(name) : target.kind === "family" ? phrases.family() : phrases.member(name);
      return {
        result: {
          ok: true,
          of: args.of,
          ...(name ? { name } : {}),
          ...(recipe ? { id: target.id, url: `/f/${ctx.familyId}/meals/recipes/${target.id}` } : {}),
        },
        summary,
        change: {
          kind: recipe ? "recipes" : "family",
          summary,
          undo: [{ method: "POST", path: `/ai/chats/${encodeURIComponent(at.chatId)}/photo`, body: { undo } }],
        },
      };
    },
  },
};

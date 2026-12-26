// What OpenRouter (openrouter.ai) does differently from the other OpenAI-compatible endpoints:
// its catalog has hundreds of models, many of which can't chat with tools, and lists those that
// make pictures apart; its images API takes a shape instead of a size in pixels.

/** True for OpenRouter's API. */
export function isOpenRouter(baseUrl: string): boolean {
  try {
    return /(^|\.)openrouter\.ai$/.test(new URL(baseUrl).hostname);
  } catch {
    return false;
  }
}

/** The path of its model list: the models that make pictures, or those that chat with tools (so
 *  without the ":batch" ones, which only its batch API takes). */
export function openRouterModels(images: boolean): string {
  return images ? "/images/models" : "/models?supported_parameters=tools&endpoints=/api/v1/chat/completions";
}

/** False for an image model that only changes a picture it is given (it takes no prompt alone). */
export function makesPictures(model: Record<string, any>): boolean { // eslint-disable-line @typescript-eslint/no-explicit-any
  return !(Number(model.supported_parameters?.input_references?.min) > 0);
}

/** The body of an image request: a pixel size is refused by several of its models (FLUX 3, Grok
 *  Imagine), a square shape by none that has a choice; the answer is base64 unless asked. */
export function openRouterImage(model: string, prompt: string) {
  return { model, prompt, aspect_ratio: "1:1" };
}

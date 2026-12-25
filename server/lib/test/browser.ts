// A browser for the server's own pages (http/app.ts), against `app.request`.

import type { Hono } from "hono";

/** The origin of the tests' server (APP_URL unset). */
export const ORIGIN = "http://localhost:3000";

/** A browser: keeps the cookies it is given, sends same-origin JSON posts. */
export class Browser {
  cookies = new Map<string, string>();

  constructor(private app: Pick<Hono, "request">) {}

  private remember(res: Response) {
    for (const line of res.headers.getSetCookie()) {
      const [pair, ...attrs] = line.split(";");
      const i = pair.indexOf("=");
      const name = pair.slice(0, i);
      const value = decodeURIComponent(pair.slice(i + 1));
      const expired = attrs.some((a) => a.trim().toLowerCase() === "max-age=0");
      if (expired || !value) this.cookies.delete(name);
      else this.cookies.set(name, value);
    }
  }

  private cookieHeader(): Record<string, string> {
    if (this.cookies.size === 0) return {};
    return { cookie: [...this.cookies].map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join("; ") };
  }

  async get(path: string): Promise<Response> {
    const res = await this.app.request(path, { headers: this.cookieHeader() });
    this.remember(res);
    return res;
  }

  async post(path: string, body: unknown = {}, headers: Record<string, string> = { origin: ORIGIN }): Promise<{ status: number; data: any }> {
    const res = await this.app.request(path, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers, ...this.cookieHeader() },
      body: JSON.stringify(body),
    });
    this.remember(res);
    const text = await res.text();
    return { status: res.status, data: text ? JSON.parse(text) : null };
  }
}

// Only these hosts may appear as the base of links we email to users.
const ALLOWED_HOST_SUFFIXES = [".lovable.app", ".lovableproject.com"];

export function safeAppOrigin(req: Request): string {
  const configured = Deno.env.get("APP_URL");
  if (configured) return configured.replace(/\/$/, "");
  const candidates = [req.headers.get("origin"), req.headers.get("referer")];
  for (const raw of candidates) {
    if (!raw) continue;
    try {
      const u = new URL(raw);
      if (u.protocol !== "https:") continue;
      if (ALLOWED_HOST_SUFFIXES.some((s) => u.hostname.endsWith(s))) return u.origin;
    } catch { /* ignore */ }
  }
  return "https://id-preview--f4a07a3d-b350-4683-8863-4b7859c4d5ee.lovable.app";
}

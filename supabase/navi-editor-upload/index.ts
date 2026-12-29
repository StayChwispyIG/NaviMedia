// NAVI Media site editor: photo upload.
// The editor page sends the signed-in session token, the photo spot and the photo.
// This checks the token, then stores the photo in the public "navi-media" bucket and returns its address.
import { createClient } from "npm:@supabase/supabase-js@2";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ORIGINS = ["https://staychwispyig.github.io", "https://navi-media.netlify.app"];
const TYPES: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp" };
const MAX = 8 * 1024 * 1024;

function cors(req: Request) {
  const o = req.headers.get("origin") ?? "";
  return {
    "Access-Control-Allow-Origin": ORIGINS.includes(o) ? o : ORIGINS[0],
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "apikey, authorization, content-type, x-client-info",
    "Vary": "Origin",
  };
}
function reply(req: Request, status: number, body: unknown) {
  return new Response(JSON.stringify(body), { status, headers: { ...cors(req), "Content-Type": "application/json" } });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors(req) });
  if (req.method !== "POST") return reply(req, 405, { ok: false, error: "post_only" });
  let form: FormData;
  try { form = await req.formData(); } catch { return reply(req, 400, { ok: false, error: "bad_request" }); }
  const token = String(form.get("token") ?? "");
  const key = String(form.get("key") ?? "");
  const file = form.get("file");
  if (!/^[a-z0-9_]{1,40}$/.test(key) || !(file instanceof File)) return reply(req, 400, { ok: false, error: "bad_request" });
  if (!TYPES[file.type]) return reply(req, 415, { ok: false, error: "type" });
  if (file.size > MAX) return reply(req, 413, { ok: false, error: "too_big" });

  const sb = createClient(SB_URL, SERVICE, { auth: { persistSession: false } });
  const { data: signedIn, error: checkErr } = await sb.rpc("navi_editor_check", { p_token: token });
  if (checkErr) return reply(req, 500, { ok: false, error: "server" });
  if (!signedIn) return reply(req, 401, { ok: false, error: "signed_out" });

  const path = `photos/${key}-${Date.now()}.${TYPES[file.type]}`;
  const { error: upErr } = await sb.storage.from("navi-media").upload(path, file, {
    contentType: file.type, cacheControl: "31536000", upsert: false,
  });
  if (upErr) return reply(req, 500, { ok: false, error: "upload" });
  const { data } = sb.storage.from("navi-media").getPublicUrl(path);
  return reply(req, 200, { ok: true, url: data.publicUrl });
});

// D&C Site Office — read a receipt photo (Supabase Edge Function "receipt-read").
// Called by the app straight after a receipt photo is uploaded (by a director or the crew).
// Reads the photo with Claude: supplier, date, number, items, net / VAT / total and the delivery
// address, then matches the job from the address against the jobs' site addresses.
//
// Secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (already there), ANTHROPIC_API_KEY (add it).
// Optional, to email receipts to Dext (directors only): DEXT_EMAIL, RESEND_API_KEY, RECEIPT_FROM.
// Without them the office's → Dext button uses the phone's share sheet instead.
// Deploy with "Verify JWT" turned ON.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import Anthropic from "npm:@anthropic-ai/sdk@1.24.0";

const env = (k: string) => Deno.env.get(k) ?? "";
const cors = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "authorization, content-type, apikey, x-client-info, x-supabase-api-version",
  "access-control-allow-methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "content-type": "application/json" } });

// ---- matching a job from the address (same rules as the office's bill matching) ----
const GENERIC = new Set(("road street lane close avenue drive way court place crescent gardens park view house farm site works ltd limited " +
  "the and for with from delivery deliver unit new old north south east west upper lower hill green estate building plot plots job project " +
  "extension external internal bournemouth poole christchurch dorset hampshire wimborne ferndown ringwood wareham swanage verwood " +
  "highcliffe lymington").split(" "));
const pcOf = (t: string) => { const m = String(t || "").toLowerCase().match(/\b([a-z]{1,2}\d[a-z\d]?)\s*(\d[a-z]{2})\b/); return m ? m[1] + m[2] : ""; };
const wordsOf = (t: string) => String(t || "").toLowerCase().replace(/[^a-z0-9 ]/g, " ").split(/\s+/).filter(Boolean);
type Proj = { id: string; name: string; site: string };
function matchJob(text: string, projs: Proj[]): Proj | null {
  const tw = new Set(wordsOf(text)), pc = pcOf(text);
  const sc = projs.map((p) => {
    const src = `${p.site || ""} ${p.name || ""}`; let s = 0;
    const ppc = pcOf(src); if (pc && ppc && pc === ppc) s += 10;
    const W = [...new Set(wordsOf(src).filter((w) => w.length >= 4 && !GENERIC.has(w) && !/^\d+$/.test(w)))];
    const hit = W.filter((w) => tw.has(w)); s += hit.length * 2;
    const nums = wordsOf(p.site || "").filter((w) => /^\d{1,4}[a-z]?$/.test(w));
    if (hit.length && nums.some((n) => tw.has(n))) s += 1;
    return { p, s };
  }).filter((x) => x.s >= 3).sort((a, b) => b.s - a.s);
  if (!sc.length || (sc[1] && sc[1].s === sc[0].s)) return null;
  return sc[0].p;
}

// ---- Dext: email the photo to the Dext email-in address (directors only) ----
const dextReady = () => !!(env("DEXT_EMAIL") && env("RESEND_API_KEY") && env("RECEIPT_FROM"));
async function sendToDext(b64: string, isPdf: boolean, r: Record<string, unknown>, jobName: string): Promise<boolean> {
  const fname = [r.supplier || "receipt", r.doc_date || "", jobName].filter(Boolean).join("_").replace(/[^a-z0-9_-]+/gi, "-").slice(0, 80) + (isPdf ? ".pdf" : ".jpg");
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { authorization: `Bearer ${env("RESEND_API_KEY")}`, "content-type": "application/json" },
    body: JSON.stringify({
      from: env("RECEIPT_FROM"), to: [env("DEXT_EMAIL")],
      subject: `Receipt ${r.supplier || ""}${jobName ? " · " + jobName : ""}`.trim(),
      text: [`Job: ${jobName || "—"}`, `Sent by: ${r.by_name || ""}`, r.note ? `Note: ${r.note}` : ""].filter(Boolean).join("\n"),
      attachments: [{ filename: fname, content: b64 }],
    }),
  }).catch(() => null);
  return !!(res && res.ok);
}

// ---- what we ask Claude for ----
const SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["is_receipt", "supplier", "date", "number", "net", "vat", "total", "delivery_address", "postcode", "items"],
  properties: {
    is_receipt: { type: "boolean", description: "true if the photo is a receipt, invoice, delivery note or till slip" },
    supplier: { type: "string", description: "Shop or supplier name, e.g. Jewson, Screwfix, Travis Perkins. Empty if unreadable." },
    date: { type: "string", description: "Date on the receipt as YYYY-MM-DD, or empty" },
    number: { type: "string", description: "Receipt / invoice / order number, or empty" },
    net: { type: ["number", "null"], description: "Total before VAT in pounds" },
    vat: { type: ["number", "null"], description: "VAT amount in pounds" },
    total: { type: ["number", "null"], description: "Total paid including VAT in pounds" },
    delivery_address: { type: "string", description: "Delivery / site / job address or reference printed on it (not the shop's own address), or empty" },
    postcode: { type: "string", description: "Postcode of the delivery / site address (not the shop's), or empty" },
    items: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["desc", "qty", "line_total"],
        properties: {
          desc: { type: "string" },
          qty: { type: ["number", "null"] },
          line_total: { type: ["number", "null"], description: "Line total in pounds as printed" },
        },
      },
    },
  },
};
const PROMPT = `This is a photo of a receipt, invoice or delivery note for a UK groundworks firm (D&C Groundworks).
Read it and fill in the fields. Use pounds as plain numbers (12.50, not "£12.50").
If only the total is shown and VAT is at 20%, work out net and VAT from it. If a figure isn't there and can't be worked out, use null.
For the delivery address, give the address or job reference the goods went to or were for — not the shop's or supplier's own address. If there isn't one, leave it empty.
List every item line you can read.`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"));
  let id = "", keepStatus = false;
  try {
    const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(jwt);
    if (!u?.user) return json({ error: "not-signed-in" }, 401);
    const body = await req.json().catch(() => ({}));
    id = String(body?.id || "");
    if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: "no receipt id" }, 400);

    const { data: r } = await db.from("receipts").select("*").eq("id", id).maybeSingle();
    if (!r) return json({ error: "receipt not found" }, 404);
    const { data: prof } = await db.from("profiles").select("role").eq("id", u.user.id).maybeSingle();
    const isDir = prof?.role === "director";
    if (!isDir && r.created_by !== u.user.id) return json({ error: "not yours" }, 403);
    if (body?.dext && !isDir) return json({ error: "directors only" }, 403);
    if (!isDir && r.status !== "new") return json({ error: "already read" }, 409);
    if (body?.dext && !dextReady()) return json({ error: "no-dext" });
    // A Dext send or a re-read must never turn a good receipt into "failed" (it would drop off the job's costs).
    keepStatus = !!body?.dext || r.status === "read";
    if (!body?.dext && !env("ANTHROPIC_API_KEY")) {
      await db.from("receipts").update({ ...(keepStatus ? {} : { status: "failed" }), read_error: "No ANTHROPIC_API_KEY secret in Supabase yet", updated_at: new Date().toISOString() }).eq("id", id);
      return json({ error: "no-api-key" });
    }

    // The photo (only ever from the sender's own receipts folder)
    const okPath = new RegExp(`^receipts/${r.created_by}/[A-Za-z0-9_-]+\\.(jpg|jpeg|png|webp|pdf)$`, "i");
    if (!r.created_by || !okPath.test(String(r.photo_path))) throw new Error("bad photo path");
    const { data: file, error: fErr } = await db.storage.from("office-files").download(r.photo_path);
    if (fErr || !file) throw new Error("couldn't open the photo");
    const bytes = new Uint8Array(await file.arrayBuffer());
    let bin = ""; for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    // The real type from the first bytes (a phone can hand over PNG/HEIC even when we saved it as .jpg)
    const h = (n: number) => bytes[n];
    const media = h(0) === 0xff && h(1) === 0xd8 ? "image/jpeg"
      : h(0) === 0x89 && h(1) === 0x50 ? "image/png"
      : h(0) === 0x25 && h(1) === 0x50 && h(2) === 0x44 && h(3) === 0x46 ? "application/pdf"
      : h(8) === 0x57 && h(9) === 0x45 && h(10) === 0x42 && h(11) === 0x50 ? "image/webp"
      : h(0) === 0x47 && h(1) === 0x49 && h(2) === 0x46 ? "image/gif" : "";
    if (!media) throw new Error("photo format not supported (HEIC?) — set the camera to 'Most compatible' or upload a JPG");
    if (bytes.length > 20 * 1024 * 1024 || (media !== "application/pdf" && bytes.length > 5 * 1024 * 1024)) throw new Error("photo too big — take it again or upload a smaller one");
    const src = { type: "base64" as const, media_type: media, data: btoa(bin) };
    const block = media === "application/pdf"
      ? { type: "document" as const, source: src as { type: "base64"; media_type: "application/pdf"; data: string } }
      : { type: "image" as const, source: src as { type: "base64"; media_type: "image/jpeg" | "image/png" | "image/webp" | "image/gif"; data: string } };

    // Send to Dext only (a director tapped → Dext)
    if (body?.dext) {
      if (r.dext_at && !body?.again) return json({ ok: true, dext_at: r.dext_at });
      const { data: pd } = r.project_id ? await db.from("office_docs").select("data").eq("collection", "projects").eq("doc_id", r.project_id).maybeSingle() : { data: null };
      const ok = await sendToDext(src.data, media === "application/pdf", r, String(pd?.data?.name || r.job_name || ""));
      if (!ok) return json({ error: "Dext email didn't send — check the RESEND_API_KEY / RECEIPT_FROM secrets" });
      const at = new Date().toISOString();
      await db.from("receipts").update({ dext_at: at }).eq("id", id);
      return json({ ok: true, dext_at: at });
    }

    // Read it
    const client = new Anthropic({ apiKey: env("ANTHROPIC_API_KEY") });
    const msg = await client.beta.messages.create({
      model: "claude-opus-5-6",
      max_tokens: 8000,
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      output_config: { effort: "low", format: { type: "json_schema", schema: SCHEMA } },
      messages: [{ role: "user", content: [block, { type: "text", text: PROMPT }] }],
    } as unknown as Anthropic.Beta.Messages.MessageCreateParamsNonStreaming);
    if (msg.stop_reason !== "end_turn") throw new Error(`couldn't read it (${msg.stop_reason})`);
    const text = msg.content.filter((b) => b.type === "text").map((b) => (b as { text: string }).text).join("");
    let x: Record<string, unknown>;
    try { x = JSON.parse(text); } catch { throw new Error("couldn't read it (bad answer)"); }

    // Match the job
    const { data: docs } = await db.from("office_docs").select("doc_id,data").eq("collection", "projects");
    const projs: Proj[] = (docs || []).map((d: { doc_id: string; data: Record<string, unknown> }) => ({ id: d.doc_id, name: String(d.data?.name || ""), site: String(d.data?.site || ""), binned: !!d.data?.binned, status: String(d.data?.status || "") }))
      .filter((p: Proj & { binned: boolean; status: string }) => !p.binned && p.name && p.status === "Live");
    const addrText = [x.delivery_address, x.postcode, r.note].map((t) => String(t || "")).join(" ");
    const addr = matchJob(addrText, projs);
    // The job picked when it was sent (by name from the crew app, or the id from the office)
    let picked = r.project_id || null;
    if (!picked && r.job_name) {
      const n = String(r.job_name).trim().toLowerCase();
      picked = projs.find((p) => p.name.trim().toLowerCase() === n)?.id || null;
    }
    const num = (v: unknown) => (typeof v === "number" && isFinite(v) ? Math.round(v * 100) / 100 : null);
    const upd: Record<string, unknown> = {
      status: x.is_receipt === false ? "failed" : "read",
      read_error: x.is_receipt === false ? "Doesn't look like a receipt" : null,
      supplier: String(x.supplier || "") || null,
      doc_date: /^\d{4}-\d{2}-\d{2}$/.test(String(x.date || "")) ? x.date : null,
      doc_no: String(x.number || "") || null,
      net: num(x.net), vat: num(x.vat), total: num(x.total),
      address: String(x.delivery_address || "") || null,
      postcode: String(x.postcode || "").toUpperCase() || null,
      items: Array.isArray(x.items) ? x.items : [],
      addr_project_id: addr?.id || null,
      project_id: picked || addr?.id || null,
      job_src: picked ? (r.job_src || "picked") : addr ? "address" : null,
      updated_at: new Date().toISOString(),
    };
    // Someone may have changed the job in the office while this was reading — their choice wins.
    const { data: cur } = await db.from("receipts").select("project_id,job_src").eq("id", id).maybeSingle();
    if (cur?.job_src === "office") { delete upd.project_id; delete upd.job_src; }
    if (upd.net == null && upd.total != null && upd.vat != null) upd.net = Math.round(((upd.total as number) - (upd.vat as number)) * 100) / 100;
    // Dext: receipts a director snapped go straight on. Crew receipts wait for a director to check and send.
    let creatorDir = false;
    if (r.created_by) { const { data: cp } = await db.from("profiles").select("role").eq("id", r.created_by).maybeSingle(); creatorDir = cp?.role === "director"; }
    if (creatorDir && !r.dext_at && upd.status === "read" && dextReady()) {
      // claim it first so two reads at once can't both email Dext
      const at = new Date().toISOString();
      const { data: claimed } = await db.from("receipts").update({ dext_at: at }).eq("id", id).is("dext_at", null).select("id");
      if (claimed && claimed.length) {
        const jobName = (docs || []).find((d: { doc_id: string }) => d.doc_id === (upd.project_id ?? cur?.project_id))?.data?.name || r.job_name || "";
        if (await sendToDext(src.data, media === "application/pdf", { ...r, ...upd }, String(jobName))) upd.dext_at = at;
        else await db.from("receipts").update({ dext_at: null }).eq("id", id);
      }
    }
    if (!isDir) return json({ ok: true, status: upd.status });  // crew never get amounts back
    return json({ ok: true, ...upd });
  } catch (e) {
    const m = (e as Error)?.message || String(e);
    if (id) await db.from("receipts").update(keepStatus ? { read_error: m.slice(0, 300), updated_at: new Date().toISOString() } : { status: "failed", read_error: m.slice(0, 300), updated_at: new Date().toISOString() }).eq("id", id);
    return json({ error: m });
  }
});

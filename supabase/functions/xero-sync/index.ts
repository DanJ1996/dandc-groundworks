// D&C Site Office — Xero sync (Supabase Edge Function "xero-sync").
// Pulls the sales invoices (ACCREC) out of the connected Xero organisation and
// records each one's status — DRAFT / AUTHORISED (sent) / PAID — into xero_status,
// so the Site Office can show invoiced (green) / paid against every job without
// anyone ticking a box. Called on demand by the "Refresh from Xero" button.
//
// SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, XERO_CLIENT_ID, XERO_CLIENT_SECRET set.
// Deploy with "Verify JWT" turned ON — only a logged-in director may trigger it.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const env = (k: string) => Deno.env.get(k) ?? "";
const admin = () => createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"));

const cors = {
  "access-control-allow-origin": "*",
  // supabase-js adds apikey + x-client-info (and x-supabase-api-version) to every
  // invoke, so the browser's CORS preflight asks for them. If they aren't allowed
  // here the browser blocks the call and the office shows "Failed to send a request
  // to the Edge Function" — which is exactly what the Refresh button was doing.
  "access-control-allow-headers": "authorization, content-type, apikey, x-client-info, x-supabase-api-version",
  "access-control-allow-methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "content-type": "application/json" } });

// Give us a valid access token, refreshing it from the stored refresh token if the
// cached one has expired. Keeps the fresh refresh token (Xero rotates it each time).
async function accessToken(db: ReturnType<typeof admin>) {
  const { data: t } = await db.from("xero_tokens").select("*").eq("id", 1).maybeSingle();
  if (!t || !t.refresh_token) throw new Error("not-connected");
  if (t.access_token && t.expires_at && new Date(t.expires_at).getTime() - 60_000 > Date.now()) {
    return { token: t.access_token, tenant: t.tenant_id as string };
  }
  const basic = btoa(`${env("XERO_CLIENT_ID")}:${env("XERO_CLIENT_SECRET")}`);
  // Hard 10s timeout so a slow/unreachable Xero can never hang the whole function
  // (a hang would be killed by the platform and surface as a blank "sync failed").
  const r = await fetch("https://identity.xero.com/connect/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", authorization: `Basic ${basic}` },
    body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: t.refresh_token }),
    signal: AbortSignal.timeout(10_000),
  }).then((x) => x.json()).catch(() => ({}));
  if (!r.access_token) throw new Error("refresh-failed");
  await db.from("xero_tokens").update({
    refresh_token: r.refresh_token ?? t.refresh_token,
    access_token: r.access_token,
    expires_at: new Date(Date.now() + (r.expires_in ?? 1800) * 1000).toISOString(),
    updated_at: new Date().toISOString(),
  }).eq("id", 1);
  return { token: r.access_token as string, tenant: t.tenant_id as string };
}


// --- Hire final bill -> DRAFT sales invoice in Xero ---------------------------------
// Called by the office's "Create draft in Xero" button with { action: "draft_invoice", ... }.
// Always DRAFT: nothing goes to the customer until a director checks it and sends it in Xero.
// Needs the accounting.invoices (+ accounting.contacts) scopes — an older connection gets
// { error: "reconnect" } and the office says to reconnect Xero.
type DraftLine = { desc?: unknown; qty?: unknown; unit?: unknown };
async function draftInvoice(at: { token: string; tenant: string }, b: Record<string, unknown>) {
  const str = (v: unknown, n: number) => String(v ?? "").trim().slice(0, n);
  const name = str(b.contact, 255);
  if (!name) return { error: "Customer name missing" };
  const raw = Array.isArray(b.lines) ? (b.lines as DraftLine[]).slice(0, 40) : [];
  const lines = raw.map((l) => ({
    Description: str(l.desc, 4000) || "Hire",
    Quantity: Number(l.qty) || 1,
    UnitAmount: Math.round((Number(l.unit) || 0) * 100) / 100,
    TaxType: "OUTPUT2", // UK 20% VAT on sales
    ...(b.account ? { AccountCode: str(b.account, 10) } : {}),
  })).filter((l) => isFinite(l.UnitAmount) && isFinite(l.Quantity));
  if (!lines.length) return { error: "No lines to invoice" };
  const date = /^\d{4}-\d{2}-\d{2}$/.test(String(b.date || "")) ? String(b.date) : new Date().toISOString().slice(0, 10);
  const email = str(b.email, 255);
  const inv = {
    Type: "ACCREC", Status: "DRAFT", LineAmountTypes: "Exclusive", Date: date,
    Reference: str(b.reference, 255),
    Contact: { Name: name, ...(/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? { EmailAddress: email } : {}) },
    LineItems: lines,
  };
  const r = await fetch("https://api.xero.com/api.xro/2.0/Invoices", {
    method: "POST",
    headers: { authorization: `Bearer ${at.token}`, "xero-tenant-id": at.tenant, accept: "application/json", "content-type": "application/json" },
    body: JSON.stringify({ Invoices: [inv] }),
    signal: AbortSignal.timeout(15_000),
  });
  if (r.status === 401 || r.status === 403) return { error: "reconnect" };
  const j = await r.json().catch(() => null);
  const out = j?.Invoices?.[0];
  if (!r.ok || !out?.InvoiceID) {
    const ve = j?.Elements?.[0]?.ValidationErrors?.map((e: { Message?: string }) => e.Message).filter(Boolean).join("; ");
    return { error: ve || j?.Message || j?.Detail || `Xero said ${r.status}` };
  }
  return { ok: true, id: out.InvoiceID, number: out.InvoiceNumber || "", total: out.Total ?? null };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  try {
  const db = admin();

  // Only a logged-in director may sync. The user's JWT arrives in Authorization.
  const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await db.auth.getUser(jwt);
  if (!u?.user) return json({ error: "not-signed-in" }, 401);
  const { data: prof } = await db.from("profiles").select("role").eq("id", u.user.id).maybeSingle();
  if (prof?.role !== "director") return json({ error: "directors-only" }, 403);

  // "Not connected" / "needs reconnecting" are normal states, not errors — return
  // 200 so the Site Office can read them and show "Connect to Xero" cleanly.
  let at;
  try {
    at = await accessToken(db);
  } catch (e) {
    return json({ connected: false, reason: (e as Error).message });
  }

  // One-off actions ride on this function (it already has the director check + token refresh).
  const body = await req.json().catch(() => ({})) as Record<string, unknown>;
  if (body && body.action === "draft_invoice") {
    try { return json(await draftInvoice(at, body)); }
    catch (e) { return json({ error: (e as Error)?.message || "draft failed" }); }
  }

  // Pull sales invoices (newest first). One page of 100 is plenty for a small firm;
  // paginate if it ever grows past that.
  const api = (path: string) =>
    fetch(`https://api.xero.com/api.xro/2.0/${path}`, {
      headers: {
        authorization: `Bearer ${at.token}`,
        "xero-tenant-id": at.tenant,
        accept: "application/json",
      },
      signal: AbortSignal.timeout(15_000), // never hang on a slow Xero page
    }).then((r) => r.json()).catch(() => null); // never let a non-JSON/timeout Xero reply crash the sync

  // The whole Xero ledger is thousands of invoices (incl. supplier bills), so we
  // DON'T page through it all. We ask Xero for SALES invoices only (ACCREC),
  // NEWEST first, which is a handful of pages and always reaches the current work.
  // Xero's where/order ARE accepted here — the values just have to be URL-encoded.
  const where = encodeURIComponent('Type=="ACCREC"');
  const order = encodeURIComponent("Date DESC");
  const allInvoices: Array<Record<string, unknown>> = [];
  let firstError: string | null = null;
  for (let page = 1; page <= 4; page++) {   // 4 pages = up to 400 most-recent sales invoices
    const res = await api(`Invoices?where=${where}&order=${order}&page=${page}`);
    if (!res || !Array.isArray(res.Invoices)) {
      if (page === 1) firstError = res?.Message || res?.Detail || "no invoices returned";
      break;
    }
    allInvoices.push(...res.Invoices);
    if (res.Invoices.length < 100) break; // reached the end of the sales invoices
  }
  if (!allInvoices.length) {
    return json({ connected: true, synced: 0, fetched: 0, xero_error: firstError || "no invoices returned" });
  }
  // Xero's JSON API returns dates in the legacy "/Date(1714521600000+0000)/"
  // format (ms since epoch), NOT ISO — parse it to a YYYY-MM-DD, else null.
  const xdate = (v: unknown): string | null => {
    if (!v) return null;
    const m = /\/Date\((\d+)/.exec(String(v));
    if (m) return new Date(Number(m[1])).toISOString().slice(0, 10);
    const s = String(v).slice(0, 10);
    return /^\d{4}-\d{2}-\d{2}$/.test(s) ? s : null;
  };

  // Skip deleted/voided — not real money owed/paid. DRAFT / SUBMITTED / AUTHORISED
  // / PAID all kept. Build ONE batch and save it in a single round-trip: hundreds
  // of one-by-one upserts would be slow enough to time the whole function out.
  // Voided/deleted invoices are kept too (with nothing due), so one voided AFTER it was first
  // synced stops counting as owed in the office instead of sitting there as AUTHORISED forever.
  const invoices = allInvoices.filter((i: { Type?: string; Status?: string }) => i.Type === "ACCREC");
  const seen = new Set<string>();
  const rows: Array<Record<string, unknown>> = [];
  for (const inv of invoices) {
    // Key each row by its UNIQUE invoice number so two invoices can never collide
    // in the batch (a shared Reference text could, which would drop the save).
    const ref = String(inv.InvoiceNumber || inv.InvoiceID);
    if (seen.has(ref)) continue;
    seen.add(ref);
    const paidDate = (inv.Payments && inv.Payments.length)
      ? inv.Payments.map((p: { Date: string }) => xdate(p.Date)).filter(Boolean).sort().pop() ?? null
      : null;
    rows.push({
      ref,
      kind: "invoice",
      xero_id: inv.InvoiceID,
      number: inv.InvoiceNumber || "",
      contact: (inv.Contact && inv.Contact.Name) || "",
      status: inv.Status || "",
      date: xdate(inv.DateString || inv.Date),
      total: inv.Total ?? 0,
      amount_due: (inv.Status === "VOIDED" || inv.Status === "DELETED") ? 0 : (inv.AmountDue ?? 0),
      amount_paid: inv.AmountPaid ?? 0,
      paid_date: paidDate,
      // ex-VAT figure (the office compares jobs ex VAT) and the due date (for Overdue)
      sub_total: inv.SubTotal ?? null,
      due_date: xdate(inv.DueDateString || inv.DueDate),
      updated_at: new Date().toISOString(),
    });
  }
  let { error: upErr } = await db.from("xero_status").upsert(rows, { onConflict: "ref" });
  // Database not updated yet (xero-vat.sql not run)? Save without the two new columns so the
  // sync keeps working exactly as before.
  if (upErr && /sub_total|due_date/.test(String(upErr.message || ""))) {
    const slim = rows.map(({ sub_total: _s, due_date: _d, ...r }) => r);
    ({ error: upErr } = await db.from("xero_status").upsert(slim, { onConflict: "ref" }));
  }
  // Surface a save problem (e.g. a missing column / stale schema cache) instead of
  // silently reporting success — the office can then show the real reason.
  if (upErr) return json({ connected: true, synced: 0, fetched: allInvoices.length, xero_error: "save failed: " + (upErr.message || upErr.code || "unknown") });

  // --- Quotes (what's been PRICED up in Xero) ---------------------------------
  // So a job's Tender figure can be pulled straight from the Xero quote instead of
  // typing it or reading a PDF. accounting.invoices.read (already granted) covers
  // Quotes too, so no re-approval is needed. We store the ex-VAT SubTotal as `total`
  // — that's the "tender price (ex VAT)" the office wants — keyed with a "Q:" prefix
  // so a quote number can never collide with an invoice number in the shared table.
  // Quotes are kept out of the invoiced/paid maths by their kind="quote" (the office
  // reads them into a separate list). No `order` param — Xero rejects it on Invoices
  // and we sort newest-first in the app anyway.
  const quoteRows: Array<Record<string, unknown>> = [];
  const qseen = new Set<string>();
  for (let page = 1; page <= 4; page++) {
    const qres = await api(`Quotes?page=${page}`);
    if (!qres || !Array.isArray(qres.Quotes)) break;
    for (const q of qres.Quotes as Array<Record<string, unknown>>) {
      const st = String(q.Status || "");
      if (st === "DELETED" || st === "DECLINED") continue; // not a live priced figure
      const ref = "Q:" + String(q.QuoteNumber || q.QuoteID);
      if (qseen.has(ref)) continue;
      qseen.add(ref);
      const sub = (q.SubTotal ?? q.Total ?? 0) as number; // ex-VAT = the tender figure
      quoteRows.push({
        ref,
        kind: "quote",
        xero_id: q.QuoteID,
        number: q.QuoteNumber || "",
        contact: ((q.Contact as { Name?: string })?.Name) || "",
        status: st,
        date: xdate(q.DateString || q.Date),
        total: sub,
        amount_due: 0,
        amount_paid: 0,
        paid_date: null,
        updated_at: new Date().toISOString(),
      });
    }
    if ((qres.Quotes as unknown[]).length < 100) break;
  }
  // A quote-save failure must NOT fail the whole sync (invoices already saved fine);
  // report it alongside the success counts so the office can mention it if needed.
  let quoteError: string | null = null;
  if (quoteRows.length) {
    const { error: qErr } = await db.from("xero_status").upsert(quoteRows, { onConflict: "ref" });
    if (qErr) quoteError = qErr.message || qErr.code || "unknown";
  }
  // --- Overheads (Profit & Loss, last 12 full months) ------------------------
  // So Business costs in the office run on what the business REALLY spends, not a
  // hand-typed list. Each operating-expense line is saved as kind="pl" (ref "PL:<name>",
  // number = account name, total = 12-month amount, status = from-date, date = to-date).
  // Needs the accounting.reports.profitandloss.read scope — an older connection without
  // it just reports pl_error="reconnect" and everything else carries on as before.
  let plError: string | null = null, plLines = 0;
  try {
    const now = new Date();
    const to = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 0));          // last day of last month
    const from = new Date(Date.UTC(to.getUTCFullYear(), to.getUTCMonth() - 11, 1));     // 12 full months
    const iso = (d: Date) => d.toISOString().slice(0, 10);
    const pr = await fetch(`https://api.xero.com/api.xro/2.0/Reports/ProfitAndLoss?fromDate=${iso(from)}&toDate=${iso(to)}`, {
      headers: { authorization: `Bearer ${at.token}`, "xero-tenant-id": at.tenant, accept: "application/json" },
      signal: AbortSignal.timeout(15_000),
    });
    if (pr.status === 401 || pr.status === 403) plError = "reconnect";
    else {
      const pj = await pr.json().catch(() => null);
      const rep = pj?.Reports?.[0];
      if (!rep) plError = "no report";
      else {
        type R = { RowType?: string; Title?: string; Cells?: Array<{ Value?: string }>; Rows?: R[] };
        const plRows: Array<Record<string, unknown>> = [];
        const seenPl = new Set<string>();
        for (const sec of (rep.Rows || []) as R[]) {
          if (sec.RowType !== "Section") continue;
          const title = String(sec.Title || "");
          // Overheads only: "Operating Expenses" / "Less Operating Expenses" / "Overheads" / "Administrative Costs"
          if (!/operating expenses|overheads|administrative/i.test(title)) continue;
          for (const r of sec.Rows || []) {
            if (r.RowType !== "Row") continue;
            const name = String(r.Cells?.[0]?.Value || "").trim();
            const amt = Number(String(r.Cells?.[1]?.Value || "0").replace(/,/g, ""));
            if (!name || !isFinite(amt) || seenPl.has(name)) continue;
            seenPl.add(name);
            plRows.push({ ref: "PL:" + name, kind: "pl", xero_id: null, number: name, contact: title, status: iso(from),
              date: iso(to), total: amt, amount_due: 0, amount_paid: 0, paid_date: null, updated_at: new Date().toISOString() });
          }
        }
        if (plRows.length) {
          // Replace the old set so a line that's gone from Xero doesn't linger.
          await db.from("xero_status").delete().eq("kind", "pl");
          const { error: pErr } = await db.from("xero_status").insert(plRows);
          if (pErr) plError = pErr.message || pErr.code || "save failed"; else plLines = plRows.length;
        } else plError = "no overhead lines found";
      }
    }
  } catch (e) { plError = (e as Error)?.message || "p&l failed"; }

  // --- Supplier bills (ACCPAY) ------------------------------------------------
  // So costs (materials, muck-away, hire-in) can be linked to jobs in the office, and the VAT pot
  // can net off VAT on purchases. Saved as kind="bill", ref "B:<InvoiceID>". Upsert never touches
  // project_id, so a bill's job link survives every sync.
  let billError: string | null = null, billCount = 0;
  try {
    const bw = encodeURIComponent('Type=="ACCPAY"');
    const billRows: Array<Record<string, unknown>> = [];
    for (let page = 1; page <= 3; page++) {
      const res = await api(`Invoices?where=${bw}&order=${order}&page=${page}`);
      if (!res || !Array.isArray(res.Invoices)) { if (page === 1) billError = res?.Message || res?.Detail || "no bills returned"; break; }
      for (const b of res.Invoices as Array<Record<string, unknown>>) {
        const st = String(b.Status || "");
        // Text that may hold the site address (reference + line descriptions) so the office can suggest the job.
        const lines = Array.isArray(b.LineItems) ? (b.LineItems as Array<{ Description?: string }>).map((l) => l.Description || "") : [];
        const note = [b.Reference, ...lines].map((t) => String(t || "").replace(/\s+/g, " ").trim()).filter(Boolean).join(" | ").slice(0, 600) || null;
        billRows.push({ note,
          ref: "B:" + String(b.InvoiceID), kind: "bill", xero_id: b.InvoiceID, number: String(b.InvoiceNumber || b.Reference || ""),
          contact: ((b.Contact as { Name?: string })?.Name) || "", status: st, date: xdate(b.DateString || b.Date),
          total: b.Total ?? 0, sub_total: b.SubTotal ?? null,
          amount_due: (st === "VOIDED" || st === "DELETED") ? 0 : (b.AmountDue ?? 0), amount_paid: b.AmountPaid ?? 0,
          paid_date: null, due_date: xdate(b.DueDateString || b.DueDate), updated_at: new Date().toISOString(),
        });
      }
      if ((res.Invoices as unknown[]).length < 100) break;
    }
    if (billRows.length) {
      let { error: bErr } = await db.from("xero_status").upsert(billRows, { onConflict: "ref" });
      // "note" column not added yet (xero-bill-note.sql not run)? Save without it.
      if (bErr && /note/.test(String(bErr.message || ""))) {
        ({ error: bErr } = await db.from("xero_status").upsert(billRows.map(({ note: _n, ...r }) => r), { onConflict: "ref" }));
      }
      if (bErr) billError = bErr.message || bErr.code || "save failed"; else billCount = billRows.length;
    }
  } catch (e) { billError = (e as Error)?.message || "bills failed"; }

  // --- Overheads month by month (last 24 full months) ---------------------------
  // One row per account line per month: kind="plm", ref "PLM:<YYYY-MM>:<name>", number = name,
  // contact = P&L section, date = first of the month, total = that month's amount.
  let plmError: string | null = null, plmRows = 0;
  try {
    const iso = (d: Date) => d.toISOString().slice(0, 10);
    const now = new Date();
    const rowsM: Array<Record<string, unknown>> = [];
    for (const back of [0, 12]) {
      const first = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1 - back, 1));
      const last = new Date(Date.UTC(first.getUTCFullYear(), first.getUTCMonth() + 1, 0));
      const pr = await fetch(`https://api.xero.com/api.xro/2.0/Reports/ProfitAndLoss?fromDate=${iso(first)}&toDate=${iso(last)}&periods=11&timeframe=MONTH`, {
        headers: { authorization: `Bearer ${at.token}`, "xero-tenant-id": at.tenant, accept: "application/json" },
        signal: AbortSignal.timeout(15_000),
      });
      if (pr.status === 401 || pr.status === 403) { plmError = "reconnect"; break; }
      const rep = (await pr.json().catch(() => null))?.Reports?.[0];
      if (!rep) { plmError = "no report"; break; }
      type R = { RowType?: string; Title?: string; Cells?: Array<{ Value?: string }>; Rows?: R[] };
      // Work out each column's month from Xero's header ("30 Nov 2026" / "Nov-26" …); fall back to
      // newest-first order if a heading can't be read.
      const MON = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"];
      const head = ((rep.Rows || []) as R[]).find((r) => r.RowType === "Header");
      const colMonth = (i: number) => {
        const v = String(head?.Cells?.[i]?.Value || "").toLowerCase();
        const mm = v.match(/(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[\s\-]*(\d{2,4})/);
        if (mm) { let y = Number(mm[2]); if (y < 100) y += 2000; return `${y}-${String(MON.indexOf(mm[1]) + 1).padStart(2, "0")}`; }
        return iso(new Date(Date.UTC(first.getUTCFullYear(), first.getUTCMonth() - (i - 1), 1))).slice(0, 7);
      };
      for (const sec of (rep.Rows || []) as R[]) {
        if (sec.RowType !== "Section") continue;
        const title = String(sec.Title || "");
        if (!/operating expenses|overheads|administrative|cost of sales|direct costs/i.test(title)) continue;
        for (const r of sec.Rows || []) {
          if (r.RowType !== "Row") continue;
          const name = String(r.Cells?.[0]?.Value || "").trim();
          if (!name) continue;
          for (let i = 1; i < (r.Cells || []).length && i <= 12; i++) {
            const amt = Number(String(r.Cells?.[i]?.Value || "0").replace(/,/g, ""));
            if (!isFinite(amt) || !amt) continue;
            const ym = colMonth(i);
            rowsM.push({ ref: `PLM:${ym}:${name}`, kind: "plm", xero_id: null, number: name, contact: title, status: "",
              date: ym + "-01", total: amt, amount_due: 0, amount_paid: 0, paid_date: null, updated_at: new Date().toISOString() });
          }
        }
      }
    }
    if (!plmError && rowsM.length) {
      const seenM = new Set<string>(); const uniq = rowsM.filter((r) => { const k = String(r.ref); if (seenM.has(k)) return false; seenM.add(k); return true; });
      await db.from("xero_status").delete().eq("kind", "plm");
      for (let i = 0; i < uniq.length; i += 500) {
        const { error: mErr } = await db.from("xero_status").insert(uniq.slice(i, i + 500));
        if (mErr) { plmError = mErr.message || mErr.code || "save failed"; break; }
      }
      if (!plmError) plmRows = uniq.length;
    }
  } catch (e) { plmError = (e as Error)?.message || "monthly p&l failed"; }

  return json({ connected: true, synced: rows.length, quotes: quoteRows.length, fetched: allInvoices.length, pl_lines: plLines, bills: billCount, plm_rows: plmRows, ...(billError ? { bill_error: billError } : {}), ...(plmError ? { plm_error: plmError } : {}), ...(plError ? { pl_error: plError } : {}), ...(quoteError ? { quote_error: quoteError } : {}) });
  } catch (e) {
    // Never 500 — hand the real message back so the office can show what broke.
    return json({ connected: true, synced: 0, fetched: 0, xero_error: "crash: " + ((e as Error)?.message || String(e)) });
  }
});

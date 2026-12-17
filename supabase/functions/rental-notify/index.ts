// Drains public.rental_notifications: one digest email per recipient, sent
// through Brevo. pg_cron calls it once a day, 07:05 UTC (see the cron migration).
//
// It takes no input and only ever sends what is already queued, so it runs
// without a JWT: a stray call just sends the pending digests a little early.
// rental_notify_claim() makes overlapping runs safe.
//
// Secret (Edge Functions -> Secrets): BREVO_API_KEY, the Brevo API v3 key.
// Everything else is in public.rental_notify_config (an env var of the same
// name in capitals overrides it):
//   sender_email    a sender address verified in Brevo
//   sender_name     optional, default "Zanos City"
//   app_url         the rental app
//   test_recipient  optional: while set, every email goes here instead, with
//                   the real recipient in the subject.
import { createClient } from "jsr:@supabase/supabase-js@2";

type Row = {
  id: string;
  property_id: string | null;
  recipient_id: string;
  kind: string;
  payload: Record<string, unknown>;
  created_at: string;
};
type Lang = "el" | "en";

const env = (k: string) => Deno.env.get(k) ?? "";
const sb = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
  auth: { persistSession: false },
});

let cfg: Record<string, string> = {};
const conf = (k: string) => Deno.env.get(k.toUpperCase()) || cfg[k] || "";

async function loadConfig() {
  const { data, error } = await sb.from("rental_notify_config").select("key, value");
  if (error) throw error;
  cfg = Object.fromEntries((data ?? []).map((r) => [r.key, r.value]));
}

const CAT: Record<Lang, Record<string, string>> = {
  el: {
    rent: "Ενοίκιο", deposit: "Εγγύηση", common_expenses: "Κοινόχρηστα",
    electricity: "Ρεύμα", water: "Νερό", internet: "Internet", other: "Άλλο",
    contract: "Συμβόλαιο", receipt: "Απόδειξη", manual: "Οδηγίες συσκευής",
  },
  en: {
    rent: "Rent", deposit: "Deposit", common_expenses: "Common expenses",
    electricity: "Electricity", water: "Water", internet: "Internet", other: "Other",
    contract: "Contract", receipt: "Receipt", manual: "Appliance manual",
  },
};

const esc = (s: unknown) =>
  String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
const money = (v: unknown) => `€${Number(v).toFixed(2)}`;
const date = (v: unknown, _lang: Lang) => {
  const [y, m, d] = String(v).split("-");
  return `${d}/${m}/${y}`;
};
const cat = (v: unknown, lang: Lang) => CAT[lang][String(v)] ?? String(v);

function line(r: Row, lang: Lang): string {
  const p = r.payload;
  const el = lang === "el";
  switch (r.kind) {
    case "payment_new":
      return el
        ? `Νέα πληρωμή: ${cat(p.category, lang)} ${money(p.amount)}, λήξη ${date(p.due_date, lang)}`
        : `New bill: ${cat(p.category, lang)} ${money(p.amount)}, due ${date(p.due_date, lang)}`;
    case "payment_declared":
      return el
        ? `${p.tenant_name ?? "Ο ενοικιαστής"} δήλωσε πληρωμένο: ${cat(p.category, lang)} ${money(p.amount)} (λήξη ${date(p.due_date, lang)})`
        : `${p.tenant_name ?? "The tenant"} marked as paid: ${cat(p.category, lang)} ${money(p.amount)} (due ${date(p.due_date, lang)})`;
    case "document_new":
      return el ? `Νέο έγγραφο: ${p.title}` : `New document: ${p.title}`;
    case "maintenance_new":
      return el
        ? `Νέο αίτημα βλάβης από ${p.tenant_name ?? "τον ενοικιαστή"}: ${p.title}`
        : `New maintenance request from ${p.tenant_name ?? "the tenant"}: ${p.title}`;
    case "message_new":
      return p.from === "owner"
        ? (el ? "Νέο μήνυμα από τον ιδιοκτήτη" : "New message from the owner")
        : (el ? `Νέο μήνυμα από ${p.from}` : `New message from ${p.from}`);
    default:
      return r.kind;
  }
}

function subject(rows: Row[], lang: Lang): string {
  const el = lang === "el";
  const bills = rows.filter((r) => r.kind === "payment_new").length;
  if (rows.length === bills) {
    return bills === 1
      ? (el ? "Νέος λογαριασμός στην εφαρμογή ενοικίασης" : "A new bill in the rental app")
      : (el ? `${bills} νέοι λογαριασμοί στην εφαρμογή ενοικίασης` : `${bills} new bills in the rental app`);
  }
  return rows.length === 1
    ? (el ? "Κάτι νέο στην εφαρμογή ενοικίασης" : "Something new in the rental app")
    : (el ? `${rows.length} νέα στην εφαρμογή ενοικίασης` : `${rows.length} updates in the rental app`);
}

function body(rows: Row[], lang: Lang) {
  const el = lang === "el";
  const url = conf("app_url");
  const items = rows.map((r) => line(r, lang));
  const intro = el ? "Γεια σας," : "Hi,";
  const lead = el ? "Προστέθηκαν τα εξής στην εφαρμογή Zanos City:" : "The following was added to the Zanos City rental app:";
  const open = el ? "Άνοιγμα εφαρμογής" : "Open the app";
  const foot = el
    ? "Μπορείτε να απενεργοποιήσετε αυτά τα email από την εφαρμογή, στο μενού «Λογαριασμός»."
    : "You can turn these emails off in the app, under “Account”.";
  const text = [intro, "", lead, ...items.map((i) => `• ${i}`), "", url, "", foot].join("\n");
  const html = `<div style="font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;font-size:15px;line-height:1.5;color:#222;max-width:520px">
<p>${esc(intro)}</p><p>${esc(lead)}</p>
<ul>${items.map((i) => `<li>${esc(i)}</li>`).join("")}</ul>
${url ? `<p><a href="${esc(url)}" style="display:inline-block;padding:10px 18px;background:#1f6f5c;color:#fff;border-radius:6px;text-decoration:none">${esc(open)}</a></p>` : ""}
<p style="color:#888;font-size:12px">${esc(foot)}</p></div>`;
  return { text, html };
}

async function send(to: string, subj: string, text: string, html: string) {
  const res = await fetch("https://api.brevo.com/v3/smtp/email", {
    method: "POST",
    headers: { "api-key": env("BREVO_API_KEY"), "content-type": "application/json", accept: "application/json" },
    body: JSON.stringify({
      sender: { email: conf("sender_email"), name: conf("sender_name") || "Zanos City" },
      to: [{ email: to }],
      subject: subj,
      textContent: text,
      htmlContent: html,
    }),
  });
  if (!res.ok) throw new Error(`Brevo ${res.status}: ${(await res.text()).slice(0, 300)}`);
  const out = await res.json().catch(() => ({}));
  return (out?.messageId as string | undefined) ?? null;
}

Deno.serve(async () => {
  try { await loadConfig(); } catch (e) {
    console.error("config", e);
    return Response.json({ error: "config failed" }, { status: 500 });
  }
  if (!env("BREVO_API_KEY") || !conf("sender_email")) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const { data: rows, error } = await sb.rpc("rental_notify_claim");
  if (error) { console.error(error); return Response.json({ error: "claim failed" }, { status: 500 }); }

  const byRecipient = new Map<string, Row[]>();
  for (const r of (rows ?? []) as Row[]) {
    byRecipient.set(r.recipient_id, [...(byRecipient.get(r.recipient_id) ?? []), r]);
  }

  const testTo = conf("test_recipient");
  const report: Record<string, unknown>[] = [];
  for (const [uid, list] of byRecipient) {
    const ids = list.map((r) => r.id);
    try {
      const { data: prefs } = await sb.from("rental_notification_prefs")
        .select("email_enabled, lang").eq("user_id", uid).maybeSingle();
      if (prefs && prefs.email_enabled === false) {
        await sb.from("rental_notifications")
          .update({ sent_at: new Date().toISOString(), last_error: "skipped: emails turned off" }).in("id", ids);
        report.push({ uid, skipped: ids.length });
        continue;
      }
      const lang: Lang = prefs?.lang === "el" ? "el" : "en";
      const { data: u, error: uErr } = await sb.auth.admin.getUserById(uid);
      if (uErr || !u.user?.email) throw new Error(`no email for user: ${uErr?.message ?? "missing"}`);

      list.sort((a, b) => a.created_at.localeCompare(b.created_at));
      let subj = subject(list, lang);
      const { text, html } = body(list, lang);
      let to = u.user.email;
      if (testTo) { subj = `[TEST → ${to}] ${subj}`; to = testTo; }
      const messageId = await send(to, subj, text, html);
      // The record of what was sent. If writing it fails the email is already
      // out, so mark the rows sent regardless rather than send it twice.
      const { data: logged, error: logErr } = await sb.from("rental_notification_emails").insert({
        property_id: list[0].property_id, recipient_id: uid, sent_to: to, subject: subj,
        body_text: text, is_test: !!testTo, provider_message_id: messageId,
      }).select("id").single();
      if (logErr) console.error("email log", logErr);
      await sb.from("rental_notifications")
        .update({ sent_at: new Date().toISOString(), email_id: logged?.id ?? null,
                  last_error: testTo ? `test: sent to ${testTo}` : null })
        .in("id", ids);
      report.push({ uid, sent: ids.length, test: !!testTo });
    } catch (e) {
      // Leave unsent: the next daily run retries it (up to 5 attempts).
      await sb.from("rental_notifications").update({ last_error: String(e).slice(0, 500) }).in("id", ids);
      report.push({ uid, failed: ids.length, error: String(e) });
    }
  }
  // Anyone can call this endpoint, so the answer carries counts, not who or why;
  // the details are in rental_notifications.last_error and the function logs.
  console.log(JSON.stringify(report));
  const count = (k: string) => report.reduce((n, r) => n + (Number(r[k]) || 0), 0);
  return Response.json({ claimed: rows?.length ?? 0, sent: count("sent"), skipped: count("skipped"), failed: count("failed") });
});

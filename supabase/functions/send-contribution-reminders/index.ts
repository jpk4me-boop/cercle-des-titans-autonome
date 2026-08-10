// Tontine contribution reminders Edge Function (LOCAL REWRITE — NOT DEPLOYED)
//
// HISTORY
//   The previous version of this function read AND wrote the legacy
//   `contributions` table (SELECT pending + UPDATE status='overdue'), which
//   violates two project rules: never touch the legacy table, and never
//   duplicate the tontine cycle logic. It was undeployed from Production.
//   This rewrite aligns it with the official tontine module.
//
// WHAT THIS DOES
//   Sends email reminders for contributions of the NEW `tontine_contributions`
//   table only:
//     * upcoming reminders : due in 3 days or 1 day (status pending/partial)
//     * overdue notices    : due_date strictly before the target date
//                            (status pending/partial/overdue)
//
// SAFETY
//   * READ-ONLY on tontine data: this function NEVER updates
//     tontine_contributions (marking overdue is the exclusive job of
//     run_daily_tontine_maintenance). It NEVER references the legacy
//     `contributions` table.
//   * Defaults to dryRun = TRUE: no email is sent and nothing is written
//     unless the caller explicitly sends { "dryRun": false }.
//   * Idempotent: each sent reminder is recorded in `contribution_reminders`
//     (contribution_id + reminder_date + kind in message). A reminder already
//     recorded as sent for the same contribution and date is skipped, so the
//     function can be re-run safely the same day.
//   * Auth: same model as run-tontine-daily-maintenance — a service caller
//     presents either the legacy service role JWT (Authorization: Bearer) or
//     a Supabase secret API key (apikey header); a normal user JWT is accepted
//     only if the user has the admin or super_admin role, re-verified in the
//     database. Publishable keys are never accepted. Secrets are never logged.
//   * No scheduling: this file registers no cron. Deployment and scheduling
//     require explicit manual validation (project rule).
//
// RETURNS (JSON)
//   { dry_run, target_date, upcoming_count, overdue_count,
//     emails_sent, skipped_already_sent, skipped_no_email, errors }

import { serve } from "https://deno.land/std@0.190.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const resendApiKey = Deno.env.get("RESEND_API_KEY");

// New Supabase secret API keys (JSON object/array or bare string). Malformed
// JSON is ignored safely; the raw value is never logged.
const parseSecretKeys = (): Set<string> => {
  const out = new Set<string>();
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (!raw) return out;
  try {
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed)) {
      for (const v of parsed) if (typeof v === "string" && v.length > 0) out.add(v);
    } else if (parsed && typeof parsed === "object") {
      for (const v of Object.values(parsed)) {
        if (typeof v === "string" && v.length > 0) out.add(v);
      }
    } else if (typeof parsed === "string" && parsed.length > 0) {
      out.add(parsed);
    }
  } catch (_e) {
    // ignore
  }
  return out;
};

const secretKeys = parseSecretKeys();
const serviceCredential = serviceRoleKey || (secretKeys.size > 0 ? [...secretKeys][0] : "");

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const jsonResponse = (body: unknown, status: number): Response =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...corsHeaders },
  });

const todayUtc = (): string => new Date().toISOString().split("T")[0];

const addDays = (isoDate: string, days: number): string => {
  const d = new Date(`${isoDate}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().split("T")[0];
};

const daysBetween = (fromIso: string, toIso: string): number => {
  const a = new Date(`${fromIso}T00:00:00Z`).getTime();
  const b = new Date(`${toIso}T00:00:00Z`).getTime();
  return Math.round((b - a) / 86_400_000);
};

const formatAmount = (amount: number): string =>
  new Intl.NumberFormat("fr-FR").format(amount) + " FCFA";

const formatDate = (isoDate: string): string =>
  new Date(`${isoDate}T00:00:00Z`).toLocaleDateString("fr-FR", {
    weekday: "long",
    year: "numeric",
    month: "long",
    day: "numeric",
    timeZone: "Africa/Douala",
  });

const sendEmail = async (
  to: string,
  subject: string,
  html: string,
): Promise<{ success: boolean; error?: string }> => {
  if (!resendApiKey) return { success: false, error: "RESEND_API_KEY not configured" };
  try {
    const response = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${resendApiKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        from: "Cercle des Titans <onboarding@resend.dev>",
        to: [to],
        subject,
        html,
      }),
    });
    if (!response.ok) {
      const errorData = await response.json().catch(() => ({}));
      return { success: false, error: errorData.message || `HTTP ${response.status}` };
    }
    return { success: true };
  } catch (error) {
    return { success: false, error: error instanceof Error ? error.message : "Unknown error" };
  }
};

const emailShell = (headerBg: string, title: string, inner: string): string => `
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"></head>
<body style="font-family:'Segoe UI',Tahoma,Geneva,Verdana,sans-serif;line-height:1.6;color:#333;max-width:600px;margin:0 auto;padding:20px;">
  <div style="background:${headerBg};color:#fff;padding:30px;border-radius:10px 10px 0 0;text-align:center;">
    <h1 style="margin:0;font-size:24px;">${title}</h1>
  </div>
  <div style="background:#f8fafc;padding:30px;border-radius:0 0 10px 10px;">
    ${inner}
    <p>Cordialement,<br><strong>L'équipe du Cercle des Titans</strong></p>
  </div>
  <div style="text-align:center;margin-top:30px;color:#64748b;font-size:12px;">
    <p>© ${new Date().getFullYear()} Cercle des Titans. Tous droits réservés.</p>
  </div>
</body>
</html>`;

const generateUpcomingEmail = (
  firstName: string,
  remaining: number,
  dueDate: string,
  daysUntil: number,
): string =>
  emailShell(
    "linear-gradient(135deg,#1a1a2e 0%,#2d2d44 100%)",
    "🔔 Rappel de Cotisation",
    `
    <p>Bonjour <strong>${firstName}</strong>,</p>
    <p>Ceci est un rappel amical concernant votre prochaine cotisation au <strong>Cercle des Titans</strong>.</p>
    <div style="background:#dbeafe;padding:20px;border-radius:8px;margin:20px 0;border-left:4px solid #2563eb;">
      <p style="color:#64748b;font-size:14px;">📅 Échéance : <strong>${formatDate(dueDate)}</strong></p>
      <p>Montant restant à payer :</p>
      <p style="font-size:28px;font-weight:bold;color:#1a365d;">${formatAmount(remaining)}</p>
      <p style="color:#f59e0b;font-weight:500;">⏰ Dans ${daysUntil} jour${daysUntil > 1 ? "s" : ""}</p>
    </div>
    <p>Pensez à déclarer votre paiement depuis votre espace membre avant la date d'échéance.</p>`,
  );

const generateOverdueEmail = (
  firstName: string,
  remaining: number,
  dueDate: string,
  daysOverdue: number,
): string =>
  emailShell(
    "linear-gradient(135deg,#991b1b 0%,#dc2626 100%)",
    "⚠️ Cotisation en Retard",
    `
    <p>Bonjour <strong>${firstName}</strong>,</p>
    <p>Votre cotisation au <strong>Cercle des Titans</strong> est en retard de paiement.</p>
    <div style="background:#fee2e2;padding:20px;border-radius:8px;margin:20px 0;border-left:4px solid #dc2626;">
      <p style="color:#64748b;font-size:14px;">📅 Échéance dépassée : <strong>${formatDate(dueDate)}</strong></p>
      <p>Montant restant dû :</p>
      <p style="font-size:28px;font-weight:bold;color:#991b1b;">${formatAmount(remaining)}</p>
      <p style="color:#dc2626;font-weight:bold;">🚨 En retard de ${daysOverdue} jour${daysOverdue > 1 ? "s" : ""}</p>
    </div>
    <p>Si vous avez déjà déclaré ce paiement, il est peut-être en attente de validation — vous pouvez ignorer ce message. En cas de difficulté, contactez l'administration.</p>`,
  );

interface TontineContribution {
  id: string;
  user_id: string;
  due_date: string;
  expected_amount: number;
  paid_amount: number;
  status: string;
}

const handler = async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  // --- Authentication (same model as run-tontine-daily-maintenance) --------
  const apiKeyHeader = req.headers.get("apikey") ?? "";
  const authHeader = req.headers.get("Authorization") ?? "";
  const bearer = authHeader.startsWith("Bearer ") ? authHeader.slice("Bearer ".length) : "";

  let authorizedAsService = false;

  if (apiKeyHeader && secretKeys.has(apiKeyHeader)) {
    authorizedAsService = true;
    console.log("Authorized: secret API key (apikey header)");
  }
  if (!authorizedAsService && bearer && serviceRoleKey && bearer === serviceRoleKey) {
    authorizedAsService = true;
    console.log("Authorized: legacy service role key (Bearer)");
  }
  if (!authorizedAsService) {
    if (!bearer) return jsonResponse({ error: "Unauthorized - Missing credentials" }, 401);
    if (!serviceCredential) return jsonResponse({ error: "Server configuration error" }, 500);

    const authApiKey = Deno.env.get("SUPABASE_ANON_KEY") || apiKeyHeader;
    if (!authApiKey) return jsonResponse({ error: "Server configuration error" }, 500);

    const authClient = createClient(supabaseUrl, authApiKey);
    const { data: { user }, error: authError } = await authClient.auth.getUser(bearer);
    if (authError || !user) return jsonResponse({ error: "Unauthorized - Invalid token" }, 401);

    const adminClient = createClient(supabaseUrl, serviceCredential);
    const { data: roles, error: roleError } = await adminClient
      .from("user_roles")
      .select("role")
      .eq("user_id", user.id)
      .in("role", ["admin", "super_admin"])
      .limit(1);
    if (roleError) return jsonResponse({ error: "Server configuration error" }, 500);
    if (!roles || roles.length === 0) {
      return jsonResponse({ error: "Forbidden - Admin or super_admin required" }, 403);
    }
    console.log("Authorized: admin/super_admin user JWT:", user.id);
  }

  if (!serviceCredential) return jsonResponse({ error: "Server configuration error" }, 500);

  // --- Options (safe defaults) ----------------------------------------------
  let dryRun = true;
  let targetDate = todayUtc();
  try {
    if (req.method === "POST") {
      const body = await req.json().catch(() => ({}));
      if (typeof body?.dryRun === "boolean") dryRun = body.dryRun;
      if (typeof body?.targetDate === "string" && /^\d{4}-\d{2}-\d{2}$/.test(body.targetDate)) {
        targetDate = body.targetDate;
      }
    }
  } catch (_e) {
    // keep safe defaults
  }

  const inOneDay = addDays(targetDate, 1);
  const inThreeDays = addDays(targetDate, 3);

  try {
    const supabase = createClient(supabaseUrl, serviceCredential);

    // Upcoming: due in exactly 1 or 3 days, not settled. NEW TABLE ONLY.
    const { data: upcoming, error: upcomingError } = await supabase
      .from("tontine_contributions")
      .select("id, user_id, due_date, expected_amount, paid_amount, status")
      .in("status", ["pending", "partial"])
      .in("due_date", [inOneDay, inThreeDays]);
    if (upcomingError) throw upcomingError;

    // Overdue: strictly past due, not settled. Status may already be
    // 'overdue' (set by the maintenance runner) — we only notify, never write.
    const { data: overdue, error: overdueError } = await supabase
      .from("tontine_contributions")
      .select("id, user_id, due_date, expected_amount, paid_amount, status")
      .in("status", ["pending", "partial", "overdue"])
      .lt("due_date", targetDate);
    if (overdueError) throw overdueError;

    console.log(`Upcoming: ${upcoming?.length ?? 0} | Overdue: ${overdue?.length ?? 0} | dryRun=${dryRun}`);

    const emailsSent: string[] = [];
    const errors: string[] = [];
    let skippedAlreadySent = 0;
    let skippedNoEmail = 0;

    const processBatch = async (batch: TontineContribution[], kind: "upcoming" | "overdue") => {
      for (const contribution of batch) {
        // Idempotence: skip if already sent for this contribution and date.
        const { data: existing, error: existingError } = await supabase
          .from("contribution_reminders")
          .select("id")
          .eq("contribution_id", contribution.id)
          .eq("reminder_date", targetDate)
          .eq("status", "sent")
          .limit(1);
        if (existingError) {
          errors.push(`reminder lookup failed for ${contribution.id}: ${existingError.message}`);
          continue;
        }
        if (existing && existing.length > 0) {
          skippedAlreadySent++;
          continue;
        }

        const { data: profile } = await supabase
          .from("profiles")
          .select("first_name, email")
          .eq("user_id", contribution.user_id)
          .single();
        if (!profile?.email) {
          skippedNoEmail++;
          continue;
        }

        const remaining = Math.max(
          0,
          Number(contribution.expected_amount) - Number(contribution.paid_amount ?? 0),
        );
        if (remaining <= 0) continue;

        const firstName = profile.first_name || "Membre";
        let subject: string;
        let html: string;
        if (kind === "upcoming") {
          const daysUntil = daysBetween(targetDate, contribution.due_date);
          subject = `🔔 Rappel : cotisation à venir dans ${daysUntil} jour${daysUntil > 1 ? "s" : ""}`;
          html = generateUpcomingEmail(firstName, remaining, contribution.due_date, daysUntil);
        } else {
          const daysOverdue = daysBetween(contribution.due_date, targetDate);
          subject = `⚠️ Cotisation en retard de ${daysOverdue} jour${daysOverdue > 1 ? "s" : ""}`;
          html = generateOverdueEmail(firstName, remaining, contribution.due_date, daysOverdue);
        }

        if (dryRun) {
          console.log(`[DRY RUN] Would send "${subject}" for contribution ${contribution.id}`);
          continue;
        }

        const result = await sendEmail(profile.email, subject, html);
        if (!result.success) {
          errors.push(`send failed for contribution ${contribution.id}: ${result.error}`);
          continue;
        }
        emailsSent.push(contribution.id);

        // Record the reminder for idempotence. Failure to record is reported
        // but does not undo the email.
        const { error: insertError } = await supabase.from("contribution_reminders").insert({
          user_id: contribution.user_id,
          contribution_id: contribution.id,
          reminder_date: targetDate,
          scheduled_at: new Date().toISOString(),
          sent_at: new Date().toISOString(),
          status: "sent",
          message: `${kind}: ${subject}`,
        });
        if (insertError) {
          errors.push(`reminder insert failed for ${contribution.id}: ${insertError.message}`);
        }
      }
    };

    await processBatch((upcoming ?? []) as TontineContribution[], "upcoming");
    await processBatch((overdue ?? []) as TontineContribution[], "overdue");

    const response = {
      dry_run: dryRun,
      target_date: targetDate,
      upcoming_count: upcoming?.length ?? 0,
      overdue_count: overdue?.length ?? 0,
      emails_sent: emailsSent.length,
      skipped_already_sent: skippedAlreadySent,
      skipped_no_email: skippedNoEmail,
      errors: errors.length > 0 ? errors : undefined,
    };
    console.log("Reminder job completed:", response);
    return jsonResponse(response, 200);
  } catch (error) {
    const message = error instanceof Error ? error.message : "Unknown error";
    console.error("Error in send-contribution-reminders:", message);
    return jsonResponse({ error: message }, 500);
  }
};

serve(handler);

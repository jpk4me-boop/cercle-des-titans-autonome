// generate-receipt — RETIRED (2026-08-10, security decision, audit §31.2).
//
// The previous version served the legacy simulation flow (transactions table),
// ran with the service role and no authentication/ownership check, and wrote
// PII receipts to a public bucket. It has been neutralized pending final
// deletion via `supabase functions delete generate-receipt`.
//
// Real receipts will be reintroduced with the Sebpay integration.

import { serve } from "https://deno.land/std@0.190.0/http/server.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

serve((req: Request): Response => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }
  return new Response(
    JSON.stringify({ error: "Cette fonction a été retirée. Les reçus seront réintroduits avec l'intégration Sebpay." }),
    { status: 410, headers: { "Content-Type": "application/json", ...corsHeaders } },
  );
});

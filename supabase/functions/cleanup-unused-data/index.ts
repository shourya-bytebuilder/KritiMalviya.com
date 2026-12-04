// =============================================================================
// EDGE FUNCTION: AUTONOMOUS 30-DAY UNUSED USER DATA CLEANUP
// Adv. Kriti Malviya Chambers (Kritimalviya.com)
// =============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";
import { corsHeaders, handleCors } from "../_shared/cors.ts";

Deno.serve(async (req: Request) => {
  const corsRes = handleCors(req);
  if (corsRes) return corsRes;

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";

    if (!supabaseUrl || !supabaseServiceKey) {
      return new Response(JSON.stringify({
        success: false,
        code: "SERVER_CONFIG_ERROR",
        message: "Supabase service environment variables missing."
      }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" }
      });
    }

    const body = await req.json().catch(() => ({}));
    const retentionDays = Math.max(1, parseInt(String(body?.retention_days ?? 30), 10) || 30);
    const forceRun = body?.force === true;

    const supabase = createClient(supabaseUrl, supabaseServiceKey);

    const rpcName = forceRun ? "cleanup_unused_user_data" : "run_autonomous_cleanup_if_due";
    const rpcArgs = forceRun
      ? { p_retention_days: retentionDays }
      : { p_interval_hours: 24, p_retention_days: retentionDays };

    const { data, error } = await supabase.rpc(rpcName, rpcArgs);

    if (error) {
      console.error("[Cleanup] RPC error:", error.message);
      return new Response(JSON.stringify({
        success: false,
        code: "CLEANUP_ERROR",
        message: error.message
      }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" }
      });
    }

    return new Response(JSON.stringify(data || { success: true }), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  } catch (err: unknown) {
    const msg = err instanceof Error ? err.message : String(err);
    console.error("[Cleanup] Exception:", msg);
    return new Response(JSON.stringify({
      success: false,
      code: "INTERNAL_ERROR",
      message: "Unexpected error during autonomous retention cleanup."
    }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  }
});

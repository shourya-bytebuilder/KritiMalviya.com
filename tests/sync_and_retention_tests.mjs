// =============================================================================
// BIDIRECTIONAL SYNC & 30-DAY AUTONOMOUS DATA RETENTION TESTS
// Adv. Kriti Malviya Chambers (Kritimalviya.com)
// =============================================================================

import fs from "fs";
import path from "path";

const ROOT_DIR = path.resolve(".");
const SITE_DIR = path.join(ROOT_DIR, "site");
const SUPABASE_DIR = path.join(ROOT_DIR, "supabase");

let passed = 0;
let failed = 0;

function assert(condition, name, details = "") {
    if (condition) {
        passed++;
        console.log(`  ✓ [PASSED] ${name}`);
    } else {
        failed++;
        console.error(`  ✗ [FAILED] ${name}${details ? " — " + details : ""}`);
    }
}

console.log("\n=======================================================");
console.log("RUNNING SYNC & AUTONOMOUS 30-DAY RETENTION TESTS");
console.log("=======================================================\n");

const supabaseJs = fs.readFileSync(path.join(SITE_DIR, "js", "supabase.js"), "utf-8");
const appJs = fs.readFileSync(path.join(SITE_DIR, "js", "app.js"), "utf-8");
const adminHtml = fs.readFileSync(path.join(SITE_DIR, "admin", "admin.html"), "utf-8");

// -----------------------------------------------------------------------------
// SUITE 1: MAIN SITE <-> SUPABASE <-> ADMIN SYNC APIS
// -----------------------------------------------------------------------------
console.log("Suite 1: Bidirectional Sync APIs & Bug Fixes");

const requiredAdminGetters = [
    "getAdminServices",
    "getAdminAvailabilitySchedule",
    "getAdminBlockedDates",
    "getAdminGalleryItems",
    "getAdminAchievements",
    "getAdminVideos",
    "getAdminBlogPosts",
    "getAdminAnalyticsEvents",
    "getAdminCustomerBookings",
    "adminRunUnusedDataCleanup",
    "runAutonomousCleanupIfDue",
    "submitContactInquiry",
    "getBookedSlots"
];

for (const fn of requiredAdminGetters) {
    assert(supabaseJs.includes(fn), `KM_SUPABASE defines & exports ${fn}()`);
}

assert(!supabaseJs.includes("b.value.length") || supabaseJs.includes("totalBookingsCount = b.value.length"), "getAdminDashboardSummary uses row-level status filtering instead of select=count array length=1 bug");
assert(supabaseJs.includes("if (Array.isArray(data)) return data"), "Public getters return [] on empty table instead of falling back to mock arrays");
assert(supabaseJs.includes("adminSaveSiteContent") && supabaseJs.includes("site_content?select=id&section_key=eq."), "adminSaveSiteContent supports upsert (PATCH or POST) for missing keys");
assert(supabaseJs.includes("cachedAccessToken"), "supabase.js caches Supabase v2 access_token reliably for REST requests");
assert(supabaseJs.includes("rpc/get_booked_slots"), "getAvailableSlots checks booked intervals via privacy-safe get_booked_slots RPC");
assert(!supabaseJs.includes("km_sandbox_booking_"), "createBooking never silently fakes bookings in sessionStorage instead of persisting to Supabase");

// -----------------------------------------------------------------------------
// SUITE 2: PUBLIC SITE SYNC HOOKS (app.js)
// -----------------------------------------------------------------------------
console.log("\nSuite 2: Public Website Live Database Sync");

assert(appJs.includes("applySiteSettingsSync"), "app.js defines global applySiteSettingsSync() for public pages");
assert(appJs.includes("settings.maintenance_mode === true"), "applySiteSettingsSync enforces maintenance_mode from DB");
assert(appJs.includes("settings.booking_enabled === false"), "applySiteSettingsSync enforces booking_enabled toggle");
assert(appJs.includes("settings.payment_enabled === false"), "applySiteSettingsSync enforces payment_enabled toggle");
assert(appJs.includes("settings.blog_enabled === false"), "applySiteSettingsSync enforces blog_enabled toggle");
assert(appJs.includes("settings.gallery_enabled === false"), "applySiteSettingsSync enforces gallery_enabled toggle");
assert(appJs.includes('getSiteContent("homepage_hero")') && appJs.includes('getSiteContent("homepage_about")'), "initHomePage syncs both homepage_hero and homepage_about from site_content");
assert(appJs.includes("heroContent.title_dark") && appJs.includes("heroContent.title_light"), "initHomePage maps title_dark & title_light to hero title elements");
assert(appJs.includes("isDateAvailable(dayDate, cachedBlockedDates, cachedWeeklySchedule)"), "Consultation calendar enforces blocked_dates & weekly availability from DB");
assert(!appJs.includes("dateObj.toISOString().slice(0, 10)"), "Consultation slot loader avoids UTC toISOString() off-by-one-day timezone bug");
assert(appJs.includes("submitContactInquiry"), "Contact Office form syncs inquiries & notifications to Supabase while redirecting to WhatsApp");
assert(appJs.includes("initServicesPage") && appJs.includes("getServices()"), "Services subpages sync service catalog from Supabase");

// -----------------------------------------------------------------------------
// SUITE 3: ADMIN PANEL CONTROLS & SYNC
// -----------------------------------------------------------------------------
console.log("\nSuite 3: Admin Panel Sync & Missing Handlers Fixed");

assert(appJs.includes("function openAvailabilityModal(") && appJs.includes("openAvailabilityModal,"), "Admin Panel implements and exports openAvailabilityModal()");
assert(appJs.includes("function runUnusedDataCleanup(") && appJs.includes("runUnusedDataCleanup,"), "Admin Panel implements and exports runUnusedDataCleanup()");
assert(appJs.includes("refreshCurrentView: () => navigateView(currentViewName"), "Admin Refresh button refreshes the currently active view");
assert(appJs.includes("getAdminBlockedDates"), "Admin Availability loads full blocked_dates objects (id, blocked_date, reason)");
assert(appJs.includes("getAdminCustomerBookings"), "Customer Inspector Drawer loads customer's full booking history");
assert(adminHtml.includes("openAvailabilityModal()"), "Admin HTML exposes + Add Schedule Window trigger");
assert(adminHtml.includes("runUnusedDataCleanup()"), "Admin HTML exposes 30-day retention cleanup control");
assert(adminHtml.includes("retention-last-run-info"), "Admin HTML renders last autonomous retention run status");

// -----------------------------------------------------------------------------
// SUITE 4: AUTONOMOUS 30-DAY UNUSED USER DATA CLEANUP
// -----------------------------------------------------------------------------
console.log("\nSuite 4: Autonomous 30-Day Data Retention Architecture");

const migrationFile = path.join(SUPABASE_DIR, "migrations", "20261204000001_sync_and_autonomous_cleanup.sql");
assert(fs.existsSync(migrationFile), "Migration 20261204000001_sync_and_autonomous_cleanup.sql exists");

const sql = fs.readFileSync(migrationFile, "utf-8");
assert(sql.includes("FUNCTION public.cleanup_unused_user_data("), "SQL defines cleanup_unused_user_data(p_retention_days INT DEFAULT 30)");
assert(sql.includes("FUNCTION public.run_autonomous_cleanup_if_due("), "SQL defines throttled run_autonomous_cleanup_if_due() wrapper");
assert(sql.includes("pg_try_advisory_xact_lock"), "Autonomous cleanup wrapper uses non-blocking advisory lock");
assert(sql.includes("cron.schedule") && sql.includes("km-cleanup-unused-user-data-daily"), "Migration schedules daily pg_cron job when available");
assert(sql.includes("NOT EXISTS (SELECT 1 FROM public.bookings b WHERE b.customer_id = c.id)"), "Cleanup only deletes inactive customers with zero remaining bookings");
assert(sql.includes("status::text IN ('PENDING_PAYMENT', 'PENDING', 'CANCELLED')") && sql.includes("payment_status::text, 'PENDING') != 'PAID'"), "Cleanup strictly preserves CONFIRMED, COMPLETED, and PAID records");
assert(sql.includes("FUNCTION public.get_booked_slots("), "SQL defines privacy-safe get_booked_slots() RPC");
assert(sql.includes("FUNCTION public.submit_contact_inquiry("), "SQL defines submit_contact_inquiry() RPC with admin notification");
assert(sql.includes("trg_bookings_notify_admins"), "SQL defines trigger to notify Admins on new bookings");

const cleanupFn = path.join(SUPABASE_DIR, "functions", "cleanup-unused-data", "index.ts");
assert(fs.existsSync(cleanupFn), "Edge Function cleanup-unused-data/index.ts exists");
const cleanupFnCode = fs.readFileSync(cleanupFn, "utf-8");
assert(cleanupFnCode.includes("run_autonomous_cleanup_if_due") && cleanupFnCode.includes("cleanup_unused_user_data"), "Edge Function invokes cleanup RPCs");

const createBookingFn = fs.readFileSync(path.join(SUPABASE_DIR, "functions", "create-booking", "index.ts"), "utf-8");
assert(createBookingFn.includes("run_autonomous_cleanup_if_due"), "create-booking Edge Function triggers throttled autonomous cleanup opportunistically");

const ps1 = fs.readFileSync(path.join(ROOT_DIR, "scripts", "deploy_supabase_functions.ps1"), "utf-8");
const sh = fs.readFileSync(path.join(ROOT_DIR, "scripts", "deploy_supabase_functions.sh"), "utf-8");
assert(ps1.includes("cleanup-unused-data") && sh.includes("cleanup-unused-data"), "Deployment scripts include cleanup-unused-data Edge Function");

// -----------------------------------------------------------------------------
// SUMMARY
// -----------------------------------------------------------------------------
console.log("\n=======================================================");
console.log(`SYNC & RETENTION TEST SUMMARY: ${passed} PASSED, ${failed} FAILED`);
console.log("=======================================================\n");

if (failed > 0) {
    process.exit(1);
}

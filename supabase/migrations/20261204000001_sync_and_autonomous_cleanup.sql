-- =============================================================================
-- SYNC & AUTONOMOUS 30-DAY DATA RETENTION MIGRATION
-- Adv. Kriti Malviya Chambers (Kritimalviya.com)
-- =============================================================================

-- 1. Ensure customers.last_activity exists so inactivity tracking is accurate
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'customers' AND column_name = 'last_activity'
    ) THEN
        ALTER TABLE public.customers ADD COLUMN last_activity TIMESTAMPTZ DEFAULT now();
    END IF;
END $$;

-- Backfill null last_activity from updated_at / created_at
UPDATE public.customers
SET last_activity = COALESCE(last_activity, updated_at, created_at, now())
WHERE last_activity IS NULL;

-- Trigger to keep customers.last_activity fresh on booking activity
CREATE OR REPLACE FUNCTION public.touch_customer_last_activity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF NEW.customer_id IS NOT NULL THEN
        UPDATE public.customers
        SET last_activity = now(),
            updated_at = now()
        WHERE id = NEW.customer_id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_bookings_touch_customer_activity ON public.bookings;
CREATE TRIGGER trg_bookings_touch_customer_activity
    AFTER INSERT OR UPDATE ON public.bookings
    FOR EACH ROW
    EXECUTE FUNCTION public.touch_customer_last_activity();

-- Notify Admins immediately when a new booking is created (even before payment settlement)
CREATE OR REPLACE FUNCTION public.notify_admins_on_new_booking()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_client_name TEXT;
    v_service_title TEXT;
BEGIN
    SELECT full_name INTO v_client_name FROM public.customers WHERE id = NEW.customer_id LIMIT 1;
    SELECT title INTO v_service_title FROM public.services WHERE id = NEW.service_id LIMIT 1;

    INSERT INTO public.notifications (
        recipient_id,
        type,
        title,
        message,
        created_at,
        read
    )
    SELECT
        p.id,
        'BOOKING',
        'New Booking Request: ' || COALESCE(NEW.booking_reference, NEW.id::text),
        COALESCE(v_client_name, 'Client') || ' requested ' || COALESCE(v_service_title, 'Consultation') || ' on ' || NEW.date || ' at ' || to_char(NEW.start_time, 'HH12:MI AM') || ' (' || NEW.status || ').',
        now(),
        FALSE
    FROM public.profiles p
    WHERE p.role IN ('SUPER_ADMIN', 'ADMIN')
    LIMIT 10;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_bookings_notify_admins ON public.bookings;
CREATE TRIGGER trg_bookings_notify_admins
    AFTER INSERT ON public.bookings
    FOR EACH ROW
    EXECUTE FUNCTION public.notify_admins_on_new_booking();

-- 2. Privacy-Safe Booked Slots RPC (Public site checks occupied slots without PII)
CREATE OR REPLACE FUNCTION public.get_booked_slots(p_date DATE)
RETURNS TABLE (
    start_time TIME,
    end_time TIME
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT b.start_time, b.end_time
    FROM public.bookings b
    WHERE b.date = p_date
      AND (
          b.status::text IN ('CONFIRMED', 'PENDING')
          OR (b.status::text = 'PENDING_PAYMENT' AND (b.hold_expires_at IS NULL OR b.hold_expires_at > now()))
      );
$$;

GRANT EXECUTE ON FUNCTION public.get_booked_slots(DATE) TO anon, authenticated, service_role;

-- 3. Contact Office Submission & Admin Notification Sync
CREATE TABLE IF NOT EXISTS public.contact_submissions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT NULL,
    subject TEXT NULL,
    message TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT 'WHATSAPP_CONTACT',
    status TEXT NOT NULL DEFAULT 'NEW',
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    processed_at TIMESTAMPTZ NULL
);

CREATE INDEX IF NOT EXISTS idx_contact_submissions_created_at
    ON public.contact_submissions (created_at DESC);

ALTER TABLE public.contact_submissions ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE schemaname = 'public' AND tablename = 'contact_submissions' AND policyname = 'contact_submissions_admin_only'
    ) THEN
        CREATE POLICY contact_submissions_admin_only ON public.contact_submissions
            FOR ALL
            TO authenticated
            USING (
                EXISTS (
                    SELECT 1 FROM public.profiles
                    WHERE id = auth.uid()
                      AND role IN ('SUPER_ADMIN', 'ADMIN')
                )
            );
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.submit_contact_inquiry(
    p_name TEXT,
    p_email TEXT,
    p_phone TEXT DEFAULT NULL,
    p_message TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_submission_id UUID;
BEGIN
    IF p_name IS NULL OR length(trim(p_name)) < 2 THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Name is required.';
    END IF;

    IF p_email IS NULL OR p_email !~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Valid email address is required.';
    END IF;

    IF p_message IS NULL OR length(trim(p_message)) < 2 THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Message is required.';
    END IF;

    INSERT INTO public.contact_submissions (
        name,
        email,
        phone,
        subject,
        message,
        source,
        status,
        created_at
    ) VALUES (
        left(trim(p_name), 120),
        lower(left(trim(p_email), 160)),
        left(trim(COALESCE(p_phone, '')), 30),
        'Website Contact Office Inquiry',
        left(trim(p_message), 2000),
        'WHATSAPP_CONTACT',
        'NEW',
        now()
    )
    RETURNING id INTO v_submission_id;

    -- Notify Administrators in Master Control Center
    INSERT INTO public.notifications (
        recipient_id,
        type,
        title,
        message,
        created_at,
        read
    )
    SELECT
        p.id,
        'CUSTOMER',
        'New Contact Inquiry: ' || left(trim(p_name), 80),
        left(trim(p_name), 80) || ' (' || COALESCE(NULLIF(trim(p_phone), ''), lower(trim(p_email))) || ') initiated a Contact Office inquiry: "' || left(trim(p_message), 140) || '"',
        now(),
        FALSE
    FROM public.profiles p
    WHERE p.role IN ('SUPER_ADMIN', 'ADMIN')
    LIMIT 10;

    RETURN jsonb_build_object(
        'success', TRUE,
        'submission_id', v_submission_id
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.submit_contact_inquiry(TEXT, TEXT, TEXT, TEXT) TO anon, authenticated, service_role;

-- 4. Autonomous System Maintenance State Table
CREATE TABLE IF NOT EXISTS public.system_maintenance_state (
    task_name TEXT PRIMARY KEY,
    last_run_at TIMESTAMPTZ NULL,
    last_result JSONB NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.system_maintenance_state ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE schemaname = 'public' AND tablename = 'system_maintenance_state' AND policyname = 'system_maintenance_state_admin_read'
    ) THEN
        CREATE POLICY system_maintenance_state_admin_read ON public.system_maintenance_state
            FOR SELECT
            TO authenticated
            USING (
                EXISTS (
                    SELECT 1 FROM public.profiles
                    WHERE id = auth.uid()
                      AND role IN ('SUPER_ADMIN', 'ADMIN')
                )
            );
    END IF;
END $$;

-- 5. Shared Internal 30-Day Unused User Data Cleanup Helper
-- Deletes:
--   - Unpaid / abandoned / cancelled bookings older than 30 days (preserves CONFIRMED, COMPLETED, PAID)
--   - Failed / pending / cancelled payments older than 30 days not tied to active bookings
--   - Inactive customer records older than 30 days with zero remaining bookings/payments
--   - Contact inquiries, analytics events, resolved errors, and read notifications older than 30 days
CREATE OR REPLACE FUNCTION public._execute_autonomous_cleanup_internal(
    p_retention_days INT DEFAULT 30,
    p_actor_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_cutoff TIMESTAMPTZ;
    v_stale_booking_ids UUID[];
    v_deleted_payments INT := 0;
    v_deleted_bookings INT := 0;
    v_deleted_customers INT := 0;
    v_deleted_inquiries INT := 0;
    v_deleted_analytics INT := 0;
    v_deleted_errors INT := 0;
    v_deleted_notifications INT := 0;
    v_actor_id UUID;
    v_result JSONB;
BEGIN
    IF p_retention_days IS NULL OR p_retention_days < 1 THEN
        p_retention_days := 30;
    END IF;
    v_cutoff := now() - make_interval(days => p_retention_days);

    SELECT COALESCE(array_agg(b.id), ARRAY[]::UUID[])
    INTO v_stale_booking_ids
    FROM public.bookings b
    WHERE b.status::text IN ('PENDING_PAYMENT', 'PENDING', 'CANCELLED')
      AND COALESCE(b.payment_status::text, 'PENDING') != 'PAID'
      AND COALESCE(b.updated_at, b.created_at) < v_cutoff;

    -- 1) Delete stale unpaid payments first to respect foreign keys
    DELETE FROM public.payments p
    WHERE (
        p.booking_id = ANY(v_stale_booking_ids)
        OR (
            p.status::text IN ('PENDING', 'FAILED', 'CANCELLED')
            AND COALESCE(p.updated_at, p.created_at) < v_cutoff
            AND NOT EXISTS (
                SELECT 1 FROM public.bookings b
                WHERE b.id = p.booking_id
                  AND (b.status::text IN ('CONFIRMED', 'COMPLETED') OR b.payment_status::text = 'PAID')
            )
        )
    );
    GET DIAGNOSTICS v_deleted_payments = ROW_COUNT;

    -- 2) Delete stale unused/abandoned bookings
    IF array_length(v_stale_booking_ids, 1) IS NOT NULL THEN
        DELETE FROM public.bookings
        WHERE id = ANY(v_stale_booking_ids);
        GET DIAGNOSTICS v_deleted_bookings = ROW_COUNT;
    END IF;

    -- 3) Delete unused/inactive customers older than 30 days with no remaining bookings or payments
    DELETE FROM public.customers c
    WHERE COALESCE(c.last_activity, c.updated_at, c.created_at) < v_cutoff
      AND NOT EXISTS (SELECT 1 FROM public.bookings b WHERE b.customer_id = c.id)
      AND NOT EXISTS (SELECT 1 FROM public.payments p WHERE p.customer_id = c.id);
    GET DIAGNOSTICS v_deleted_customers = ROW_COUNT;

    -- 4) Delete contact submissions, analytics events, resolved errors, and read notifications older than 30 days
    DELETE FROM public.contact_submissions WHERE created_at < v_cutoff;
    GET DIAGNOSTICS v_deleted_inquiries = ROW_COUNT;

    DELETE FROM public.analytics_events WHERE timestamp < v_cutoff;
    GET DIAGNOSTICS v_deleted_analytics = ROW_COUNT;

    DELETE FROM public.error_logs
    WHERE resolved = TRUE AND COALESCE(resolved_at, created_at) < v_cutoff;
    GET DIAGNOSTICS v_deleted_errors = ROW_COUNT;

    DELETE FROM public.notifications
    WHERE read = TRUE AND COALESCE(read_at, created_at) < v_cutoff;
    GET DIAGNOSTICS v_deleted_notifications = ROW_COUNT;

    v_result := jsonb_build_object(
        'success', TRUE,
        'retention_days', p_retention_days,
        'cutoff', v_cutoff,
        'deleted_payments', v_deleted_payments,
        'deleted_bookings', v_deleted_bookings,
        'deleted_customers', v_deleted_customers,
        'deleted_inquiries', v_deleted_inquiries,
        'deleted_analytics', v_deleted_analytics,
        'deleted_errors', v_deleted_errors,
        'deleted_notifications', v_deleted_notifications,
        'executed_at', now()
    );

    INSERT INTO public.system_maintenance_state (task_name, last_run_at, last_result, updated_at)
    VALUES ('cleanup_unused_user_data', now(), v_result, now())
    ON CONFLICT (task_name) DO UPDATE
    SET last_run_at = EXCLUDED.last_run_at,
        last_result = EXCLUDED.last_result,
        updated_at = EXCLUDED.updated_at;

    IF (v_deleted_payments + v_deleted_bookings + v_deleted_customers + v_deleted_inquiries + v_deleted_analytics + v_deleted_errors + v_deleted_notifications) > 0 THEN
        v_actor_id := p_actor_id;
        IF v_actor_id IS NULL THEN
            SELECT id INTO v_actor_id
            FROM public.profiles
            WHERE role IN ('SUPER_ADMIN', 'ADMIN')
            ORDER BY created_at ASC
            LIMIT 1;
        END IF;

        IF v_actor_id IS NOT NULL THEN
            INSERT INTO public.activity_logs (admin_id, action, target_type, target_id, metadata, created_at)
            VALUES (v_actor_id, 'AUTO_CLEANUP_30D', 'system_maintenance', NULL, v_result, now());
        END IF;
    END IF;

    RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public._execute_autonomous_cleanup_internal(INT, UUID) FROM PUBLIC;

-- 6. Admin / Cron Entrypoint for 30-Day Cleanup
CREATE OR REPLACE FUNCTION public.cleanup_unused_user_data(
    p_retention_days INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_role TEXT;
BEGIN
    IF auth.uid() IS NOT NULL THEN
        v_role := public.get_auth_role();
        IF v_role NOT IN ('SUPER_ADMIN', 'ADMIN') THEN
            RAISE EXCEPTION 'FORBIDDEN: Administrative clearance required to run data retention cleanup.';
        END IF;
    END IF;

    RETURN public._execute_autonomous_cleanup_internal(p_retention_days, auth.uid());
END;
$$;

GRANT EXECUTE ON FUNCTION public.cleanup_unused_user_data(INT) TO authenticated, service_role;

-- 7. Throttled Self-Triggering Autonomous Wrapper (Runs at most once every 24h)
CREATE OR REPLACE FUNCTION public.run_autonomous_cleanup_if_due(
    p_interval_hours INT DEFAULT 24,
    p_retention_days INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_last_run TIMESTAMPTZ;
    v_locked BOOLEAN;
BEGIN
    v_locked := pg_try_advisory_xact_lock(904030);
    IF NOT v_locked THEN
        RETURN jsonb_build_object('success', TRUE, 'skipped', TRUE, 'reason', 'already_running');
    END IF;

    SELECT last_run_at INTO v_last_run
    FROM public.system_maintenance_state
    WHERE task_name = 'cleanup_unused_user_data'
    LIMIT 1;

    IF v_last_run IS NOT NULL AND v_last_run > now() - make_interval(hours => GREATEST(1, p_interval_hours)) THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'skipped', TRUE,
            'last_run_at', v_last_run
        );
    END IF;

    RETURN public._execute_autonomous_cleanup_internal(p_retention_days, NULL);
END;
$$;

GRANT EXECUTE ON FUNCTION public.run_autonomous_cleanup_if_due(INT, INT) TO anon, authenticated, service_role;

-- 8. Schedule Daily Autonomous Cron Job via pg_cron (Safe if extension unavailable)
DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'cron') THEN
        PERFORM cron.unschedule(jobid)
        FROM cron.job
        WHERE jobname = 'km-cleanup-unused-user-data-daily';

        PERFORM cron.schedule(
            'km-cleanup-unused-user-data-daily',
            '0 3 * * *',
            'SELECT public.cleanup_unused_user_data(30);'
        );
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'pg_cron unavailable or insufficient privileges; throttled Edge/RPC cleanup remains active: %', SQLERRM;
END $$;

-- Reload PostgREST schema cache immediately
NOTIFY pgrst, 'reload schema';

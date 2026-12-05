-- =============================================================================
-- COMBINED SUPABASE SQL MIGRATION (RUN ONCE IN SUPABASE DASHBOARD -> SQL EDITOR)
-- Adv. Kriti Malviya Chambers (Kritimalviya.com)
-- =============================================================================

-- =============================================================================
-- STEP 3 MIGRATION: PRODUCTION BOOKING, PAYMENT STATE & CONCURRENCY CONTROLS
-- Adv. Kriti Malviya Chambers (Kritimalviya.com)
-- =============================================================================

-- 1. Ensure required extensions and enum values exist
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_type WHERE typname = 'booking_status') THEN
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'PENDING_PAYMENT'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'PENDING'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'CONFIRMED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'RESCHEDULED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'COMPLETED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.booking_status ADD VALUE IF NOT EXISTS 'CANCELLED'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_type WHERE typname = 'payment_status') THEN
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'PENDING'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'PROCESSING'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'PAID'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'FAILED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'CANCELLED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'REFUNDED'; EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN ALTER TYPE public.payment_status ADD VALUE IF NOT EXISTS 'VERIFICATION_PENDING'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;
END $$;

-- 2. Schema Adjustments for bookings table
DO $$
BEGIN
    -- fee_snapshot: Authoritative immutable price snapshot at booking time
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'bookings' AND column_name = 'fee_snapshot'
    ) THEN
        ALTER TABLE public.bookings ADD COLUMN fee_snapshot NUMERIC(12,2) NOT NULL DEFAULT 1000.00;
    END IF;

    -- currency: Currency string (INR)
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'bookings' AND column_name = 'currency'
    ) THEN
        ALTER TABLE public.bookings ADD COLUMN currency TEXT NOT NULL DEFAULT 'INR';
    END IF;

    -- confirmation_token: Cryptographic token for guest confirmation page access
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'bookings' AND column_name = 'confirmation_token'
    ) THEN
        ALTER TABLE public.bookings ADD COLUMN confirmation_token TEXT UNIQUE;
    END IF;

    -- confirmation_token_expires_at: Expiration for the confirmation token
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'bookings' AND column_name = 'confirmation_token_expires_at'
    ) THEN
        ALTER TABLE public.bookings ADD COLUMN confirmation_token_expires_at TIMESTAMPTZ;
    END IF;

    -- hold_expires_at: Temporary slot reservation duration during payment
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'bookings' AND column_name = 'hold_expires_at'
    ) THEN
        ALTER TABLE public.bookings ADD COLUMN hold_expires_at TIMESTAMPTZ DEFAULT (now() + interval '15 minutes');
    END IF;
END $$;

-- 3. Schema Adjustments for payments table
DO $$
BEGIN
    -- merchant_order_id: PhonePe merchantTransactionId
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'payments' AND column_name = 'merchant_order_id'
    ) THEN
        ALTER TABLE public.payments ADD COLUMN merchant_order_id TEXT UNIQUE;
    END IF;

    -- idempotency_key: Unique idempotency key preventing duplicate charges/records
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'payments' AND column_name = 'idempotency_key'
    ) THEN
        ALTER TABLE public.payments ADD COLUMN idempotency_key TEXT UNIQUE;
    END IF;

    -- verified_at: Timestamp when PhonePe status was verified server-side
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'payments' AND column_name = 'verified_at'
    ) THEN
        ALTER TABLE public.payments ADD COLUMN verified_at TIMESTAMPTZ;
    END IF;

    -- gateway: Default gateway name
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns 
        WHERE table_schema = 'public' AND table_name = 'payments' AND column_name = 'gateway'
    ) THEN
        ALTER TABLE public.payments ADD COLUMN gateway TEXT DEFAULT 'PHONEPE';
    END IF;
END $$;

-- 4. Create email_logs Table for Idempotent Transactional Email Observability
CREATE TABLE IF NOT EXISTS public.email_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    idempotency_key TEXT UNIQUE NOT NULL,
    type TEXT NOT NULL,
    recipient TEXT NOT NULL,
    subject TEXT NOT NULL,
    provider TEXT NOT NULL DEFAULT 'RESEND',
    provider_message_id TEXT NULL,
    status TEXT NOT NULL DEFAULT 'SENT',
    error_message TEXT NULL,
    metadata JSONB NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for fast lookup
CREATE INDEX IF NOT EXISTS idx_email_logs_key ON public.email_logs (idempotency_key);
CREATE INDEX IF NOT EXISTS idx_email_logs_created_at ON public.email_logs (created_at DESC);

-- Enable RLS on email_logs
ALTER TABLE public.email_logs ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies WHERE tablename = 'email_logs' AND policyname = 'email_logs_admin_only'
    ) THEN
        CREATE POLICY email_logs_admin_only ON public.email_logs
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

-- 5. Helper Function: Server-Generated Unique Booking Reference (KM-YYYYMMDD-XXXX)
CREATE OR REPLACE FUNCTION public.generate_booking_reference()
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_date_part TEXT;
    v_random_part TEXT;
    v_ref TEXT;
    v_exists BOOLEAN;
    v_attempts INT := 0;
BEGIN
    -- Current date in Asia/Kolkata timezone: YYYYMMDD
    v_date_part := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD');
    LOOP
        v_attempts := v_attempts + 1;
        IF v_attempts > 25 THEN
            RAISE EXCEPTION 'COLLISION_OVERFLOW: Unable to generate unique booking reference after 25 attempts.';
        END IF;

        -- Generate 4-character cryptographic alphanumeric uppercase string
        v_random_part := upper(substr(encode(gen_random_bytes(4), 'hex'), 1, 4));
        v_ref := 'KM-' || v_date_part || '-' || v_random_part;

        SELECT EXISTS (
            SELECT 1 FROM public.bookings WHERE booking_reference = v_ref
        ) INTO v_exists;

        IF NOT v_exists THEN
            RETURN v_ref;
        END IF;
    END LOOP;
END;
$$;

-- 6. Atomic Slot Reservation & Booking Creation Function
-- Enforces: Server-side fee, schedule validation, blocked date check, advisory lock,
-- and slot overlap protection.
CREATE OR REPLACE FUNCTION public.create_consultation_booking(
    p_full_name TEXT,
    p_email TEXT,
    p_phone TEXT,
    p_whatsapp TEXT DEFAULT NULL,
    p_country TEXT DEFAULT NULL,
    p_preferred_contact TEXT DEFAULT 'Email',
    p_service_slug_or_id TEXT DEFAULT NULL,
    p_consultation_type TEXT DEFAULT 'LEGAL',
    p_booking_date DATE DEFAULT NULL,
    p_start_time TIME DEFAULT NULL,
    p_duration_minutes INT DEFAULT 30,
    p_mode TEXT DEFAULT 'Online Consultation',
    p_short_description TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_customer_id UUID;
    v_service RECORD;
    v_fee NUMERIC(12,2) := 1000.00;
    v_service_id UUID := NULL;
    v_service_title TEXT := 'General Consultation';
    v_end_time TIME;
    v_day_of_week INT;
    v_is_blocked BOOLEAN := FALSE;
    v_is_scheduled BOOLEAN := FALSE;
    v_is_occupied BOOLEAN := FALSE;
    v_booking_ref TEXT;
    v_booking_id UUID;
    v_confirmation_token TEXT;
    v_token_expires TIMESTAMPTZ;
    v_hold_expires TIMESTAMPTZ;
    v_lock_key BIGINT;
    v_today_ist DATE;
BEGIN
    -- Validate required input fields
    IF p_full_name IS NULL OR length(trim(p_full_name)) < 2 THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Full name is required (minimum 2 characters).';
    END IF;

    IF p_email IS NULL OR p_email !~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: A valid email address is required.';
    END IF;

    IF p_phone IS NULL OR length(trim(p_phone)) < 8 THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: A valid contact phone number is required.';
    END IF;

    IF p_booking_date IS NULL THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Consultation date is required.';
    END IF;

    IF p_start_time IS NULL THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Consultation start time is required.';
    END IF;

    -- Verify date is not in the past (Asia/Kolkata)
    v_today_ist := (now() AT TIME ZONE 'Asia/Kolkata')::DATE;
    IF p_booking_date < v_today_ist THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Cannot schedule a consultation in the past.';
    END IF;

    -- Duration normalization
    IF p_duration_minutes IS NULL OR p_duration_minutes NOT IN (30, 60) THEN
        p_duration_minutes := 30;
    END IF;
    v_end_time := p_start_time + (p_duration_minutes || ' minutes')::interval;

    -- Check Blocked Dates
    SELECT EXISTS (
        SELECT 1 FROM public.blocked_dates 
        WHERE blocked_date = p_booking_date
    ) INTO v_is_blocked;

    IF v_is_blocked THEN
        RAISE EXCEPTION 'DATE_BLOCKED: The chambers are unavailable on the selected date.';
    END IF;

    -- Check Weekly Schedule (0 = Sunday, 1 = Monday, etc.)
    v_day_of_week := EXTRACT(DOW FROM p_booking_date)::INT;
    IF v_day_of_week = 0 THEN
        RAISE EXCEPTION 'SCHEDULE_CLOSED: Chambers are closed on Sundays.';
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM public.availability 
        WHERE day_of_week = v_day_of_week 
          AND active = TRUE 
          AND start_time <= p_start_time 
          AND end_time >= v_end_time
    ) INTO v_is_scheduled;

    -- If availability records exist in DB, enforce them
    IF EXISTS (SELECT 1 FROM public.availability WHERE active = TRUE) AND NOT v_is_scheduled THEN
        RAISE EXCEPTION 'SCHEDULE_UNAVAILABLE: Selected time slot falls outside chamber working hours.';
    END IF;

    -- Concurrency Protection: Acquire Transaction Advisory Lock on Date + Slot
    v_lock_key := hashtext(p_booking_date::text || '_' || p_start_time::text);
    PERFORM pg_advisory_xact_lock(v_lock_key);

    -- Overlap Prevention: Check conflicting bookings
    -- Active states: CONFIRMED, PENDING, or PENDING_PAYMENT with active hold
    SELECT EXISTS (
        SELECT 1 FROM public.bookings
        WHERE date = p_booking_date
          AND (
              status IN ('CONFIRMED', 'PENDING')
              OR (status = 'PENDING_PAYMENT' AND hold_expires_at > now())
          )
          AND (start_time < v_end_time AND end_time > p_start_time)
    ) INTO v_is_occupied;

    IF v_is_occupied THEN
        RAISE EXCEPTION 'SLOT_UNAVAILABLE: The selected slot has just been reserved. Please select another time.';
    END IF;

    -- Authoritative Service & Fee Resolution
    IF p_service_slug_or_id IS NOT NULL THEN
        SELECT * INTO v_service FROM public.services 
        WHERE (id::text = p_service_slug_or_id OR slug = p_service_slug_or_id OR title = p_service_slug_or_id)
          AND visible = TRUE
        LIMIT 1;

        IF FOUND THEN
            v_service_id := v_service.id;
            v_service_title := v_service.title;
            IF v_service.fee IS NOT NULL AND v_service.fee > 0 THEN
                v_fee := v_service.fee;
            END IF;
        END IF;
    END IF;

    -- Customer Resolution (Find or Create)
    SELECT id INTO v_customer_id FROM public.customers 
    WHERE lower(email) = lower(trim(p_email)) 
    LIMIT 1;

    IF v_customer_id IS NULL THEN
        INSERT INTO public.customers (
            full_name,
            email,
            phone,
            whatsapp,
            country,
            status,
            created_at,
            updated_at
        ) VALUES (
            trim(p_full_name),
            lower(trim(p_email)),
            trim(p_phone),
            p_whatsapp,
            p_country,
            'ACTIVE',
            now(),
            now()
        )
        RETURNING id INTO v_customer_id;
    ELSE
        UPDATE public.customers
        SET full_name = trim(p_full_name),
            phone = COALESCE(trim(p_phone), phone),
            whatsapp = COALESCE(p_whatsapp, whatsapp),
            country = COALESCE(p_country, country),
            updated_at = now()
        WHERE id = v_customer_id;
    END IF;

    -- Generate Booking Reference and Secure Confirmation Token
    v_booking_ref := public.generate_booking_reference();
    v_confirmation_token := encode(gen_random_bytes(24), 'hex');
    v_token_expires := now() + interval '48 hours';
    v_hold_expires := now() + interval '15 minutes';

    -- Insert Pending Booking
    INSERT INTO public.bookings (
        booking_reference,
        customer_id,
        service_id,
        consultation_type,
        date,
        start_time,
        end_time,
        duration_minutes,
        mode,
        short_description,
        preferred_contact,
        status,
        payment_status,
        fee_snapshot,
        currency,
        confirmation_token,
        confirmation_token_expires_at,
        hold_expires_at,
        created_at,
        updated_at
    ) VALUES (
        v_booking_ref,
        v_customer_id,
        v_service_id,
        COALESCE(p_consultation_type, 'LEGAL'),
        p_booking_date,
        p_start_time,
        v_end_time,
        p_duration_minutes,
        p_mode,
        p_short_description,
        p_preferred_contact,
        'PENDING_PAYMENT',
        'PENDING',
        v_fee,
        'INR',
        v_confirmation_token,
        v_token_expires,
        v_hold_expires,
        now(),
        now()
    )
    RETURNING id INTO v_booking_id;

    -- Return Safe Response
    RETURN jsonb_build_object(
        'success', TRUE,
        'booking_id', v_booking_id,
        'booking_reference', v_booking_ref,
        'service_title', v_service_title,
        'date', p_booking_date,
        'start_time', to_char(p_start_time, 'HH12:MI AM'),
        'duration_minutes', p_duration_minutes,
        'mode', p_mode,
        'fee', v_fee,
        'currency', 'INR',
        'confirmation_token', v_confirmation_token,
        'hold_expires_at', v_hold_expires
    );
END;
$$;

-- 7. Payment Verification & Atomic State Transition Function
CREATE OR REPLACE FUNCTION public.verify_and_update_payment(
    p_merchant_order_id TEXT,
    p_gateway_transaction_id TEXT,
    p_status TEXT, -- 'PAID', 'FAILED', 'CANCELLED', 'VERIFICATION_PENDING'
    p_amount NUMERIC,
    p_gateway_response JSONB DEFAULT NULL,
    p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_payment RECORD;
    v_booking RECORD;
    v_customer RECORD;
    v_service RECORD;
BEGIN
    -- Locate existing payment record by merchant_order_id
    SELECT * INTO v_payment FROM public.payments 
    WHERE merchant_order_id = p_merchant_order_id 
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PAYMENT_NOT_FOUND: No payment transaction matches merchant order %', p_merchant_order_id;
    END IF;

    -- Locate corresponding booking
    SELECT * INTO v_booking FROM public.bookings 
    WHERE id = v_payment.booking_id 
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: Booking record % missing for payment.', v_payment.booking_id;
    END IF;

    -- Locate customer
    SELECT * INTO v_customer FROM public.customers WHERE id = v_booking.customer_id;

    -- Locate service
    SELECT * INTO v_service FROM public.services WHERE id = v_booking.service_id;

    -- IDEMPOTENCY CHECK: If already marked PAID, return existing success state
    IF v_payment.status = 'PAID' AND v_booking.status = 'CONFIRMED' THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'idempotent', TRUE,
            'booking_reference', v_booking.booking_reference,
            'payment_status', 'PAID',
            'booking_status', 'CONFIRMED',
            'amount', v_payment.amount,
            'client_name', v_customer.full_name,
            'client_email', v_customer.email
        );
    END IF;

    -- Process PAID outcome
    IF p_status = 'PAID' THEN
        -- Amount validation: verify amount matches authoritative fee snapshot
        IF p_amount IS NOT NULL AND ABS(p_amount - v_booking.fee_snapshot) > 0.01 THEN
            RAISE EXCEPTION 'AMOUNT_MISMATCH: Paid amount % does not match expected booking fee %', p_amount, v_booking.fee_snapshot;
        END IF;

        -- Update payments table
        UPDATE public.payments
        SET status = 'PAID',
            gateway_transaction_id = COALESCE(p_gateway_transaction_id, gateway_transaction_id),
            gateway_response = COALESCE(p_gateway_response, gateway_response),
            verified_at = now(),
            updated_at = now()
        WHERE id = v_payment.id;

        -- Update bookings table
        UPDATE public.bookings
        SET status = 'CONFIRMED',
            payment_status = 'PAID',
            confirmed_at = now(),
            updated_at = now()
        WHERE id = v_booking.id;

        -- Create Administrative Notification for Chambers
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
            'New Confirmed Consultation: ' || v_booking.booking_reference,
            'Client ' || v_customer.full_name || ' confirmed ' || COALESCE(v_service.title, 'Consultation') || ' on ' || v_booking.date || ' at ' || to_char(v_booking.start_time, 'HH12:MI AM') || ' (Paid â‚¹' || v_booking.fee_snapshot || ' via PhonePe).',
            now(),
            FALSE
        FROM public.profiles p
        WHERE p.role IN ('SUPER_ADMIN', 'ADMIN')
        LIMIT 5;

        RETURN jsonb_build_object(
            'success', TRUE,
            'idempotent', FALSE,
            'booking_reference', v_booking.booking_reference,
            'confirmation_token', v_booking.confirmation_token,
            'payment_status', 'PAID',
            'booking_status', 'CONFIRMED',
            'amount', v_booking.fee_snapshot,
            'date', v_booking.date,
            'start_time', to_char(v_booking.start_time, 'HH12:MI AM'),
            'mode', v_booking.mode,
            'service_title', COALESCE(v_service.title, 'Consultation'),
            'client_name', v_customer.full_name,
            'client_email', v_customer.email,
            'client_phone', v_customer.phone
        );

    ELSIF p_status IN ('FAILED', 'CANCELLED') THEN
        -- Mark payment failed/cancelled (use literal CASE so both TEXT and ENUM columns succeed)
        UPDATE public.payments
        SET status = CASE WHEN p_status = 'FAILED' THEN 'FAILED' ELSE 'CANCELLED' END,
            gateway_response = COALESCE(p_gateway_response, gateway_response),
            updated_at = now()
        WHERE id = v_payment.id;

        -- Mark booking payment state (slot hold is automatically freed after expiry or failure)
        UPDATE public.bookings
        SET payment_status = CASE WHEN p_status = 'FAILED' THEN 'FAILED' ELSE 'CANCELLED' END,
            updated_at = now()
        WHERE id = v_booking.id;

        RETURN jsonb_build_object(
            'success', FALSE,
            'idempotent', FALSE,
            'booking_reference', v_booking.booking_reference,
            'payment_status', p_status,
            'booking_status', v_booking.status,
            'message', 'Payment was ' || lower(p_status) || ' by gateway.'
        );

    ELSE
        -- Verification Pending
        UPDATE public.payments
        SET status = 'VERIFICATION_PENDING',
            updated_at = now()
        WHERE id = v_payment.id;

        UPDATE public.bookings
        SET payment_status = 'VERIFICATION_PENDING',
            updated_at = now()
        WHERE id = v_booking.id;

        RETURN jsonb_build_object(
            'success', TRUE,
            'idempotent', FALSE,
            'booking_reference', v_booking.booking_reference,
            'payment_status', 'VERIFICATION_PENDING',
            'booking_status', v_booking.status
        );
    END IF;
END;
$$;

-- 8. Secure Token-Based Confirmation Inspector
-- Prevents IDOR by validating cryptographic confirmation token
CREATE OR REPLACE FUNCTION public.get_confirmed_booking_by_token(
    p_token TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_booking RECORD;
    v_customer RECORD;
    v_service RECORD;
    v_payment RECORD;
BEGIN
    IF p_token IS NULL OR length(trim(p_token)) < 16 THEN
        RAISE EXCEPTION 'INVALID_TOKEN: Valid confirmation token required.';
    END IF;

    SELECT * INTO v_booking FROM public.bookings
    WHERE confirmation_token = trim(p_token)
      AND (confirmation_token_expires_at IS NULL OR confirmation_token_expires_at > now())
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TOKEN_EXPIRED_OR_NOT_FOUND: The booking token is invalid or has expired.';
    END IF;

    SELECT * INTO v_customer FROM public.customers WHERE id = v_booking.customer_id;
    SELECT * INTO v_service FROM public.services WHERE id = v_booking.service_id;
    SELECT * INTO v_payment FROM public.payments WHERE booking_id = v_booking.id ORDER BY created_at DESC LIMIT 1;

    RETURN jsonb_build_object(
        'success', TRUE,
        'booking_reference', v_booking.booking_reference,
        'service_title', COALESCE(v_service.title, 'General Consultation'),
        'date', v_booking.date,
        'start_time', to_char(v_booking.start_time, 'HH12:MI AM'),
        'duration_minutes', v_booking.duration_minutes,
        'mode', v_booking.mode,
        'amount', v_booking.fee_snapshot,
        'currency', v_booking.currency,
        'booking_status', v_booking.status,
        'payment_status', v_booking.payment_status,
        'client_name', v_customer.full_name,
        'client_email', v_customer.email,
        'gateway', COALESCE(v_payment.gateway, 'PHONEPE'),
        'created_at', v_booking.created_at
    );
END;
$$;

-- Grant execution permissions
GRANT EXECUTE ON FUNCTION public.generate_booking_reference() TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_consultation_booking(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TIME, INT, TEXT, TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_and_update_payment(TEXT, TEXT, TEXT, NUMERIC, JSONB, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_confirmed_booking_by_token(TEXT) TO anon, authenticated, service_role;


-- =============================================================================
-- STEP 4 MIGRATION: MASTER ADMIN CONTROL CENTER SECURITY & MANAGEMENT PROCEDURES
-- Adv. Kriti Malviya Chambers (Kritimalviya.com)
-- =============================================================================

-- 1. Helper function: Get calling user's authoritative role from profiles table
CREATE OR REPLACE FUNCTION public.get_auth_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT role FROM public.profiles WHERE id = auth.uid() LIMIT 1;
$$;

GRANT EXECUTE ON FUNCTION public.get_auth_role() TO authenticated, anon, service_role;

-- 2. Secure Activity Logging RPC
CREATE OR REPLACE FUNCTION public.admin_log_activity(
    p_action TEXT,
    p_target_type TEXT DEFAULT NULL,
    p_target_id UUID DEFAULT NULL,
    p_metadata JSONB DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_log_id UUID;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: Authentication required to log administrative activity.';
    END IF;

    INSERT INTO public.activity_logs (
        admin_id,
        action,
        target_type,
        target_id,
        metadata,
        created_at
    ) VALUES (
        v_user_id,
        trim(p_action),
        p_target_type,
        p_target_id,
        COALESCE(p_metadata, '{}'::jsonb),
        now()
    )
    RETURNING id INTO v_log_id;

    RETURN v_log_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_log_activity(TEXT, TEXT, UUID, JSONB) TO authenticated, service_role;

-- 3. Secure Booking Status Mutation RPC
-- Enforces allowed transitions: PENDING_PAYMENT, CONFIRMED, COMPLETED, CANCELLED
-- Enforces RBAC: Only SUPER_ADMIN and ADMIN may alter bookings
CREATE OR REPLACE FUNCTION public.admin_update_booking_status(
    p_booking_id UUID,
    p_new_status TEXT,
    p_note TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_role TEXT;
    v_booking RECORD;
    v_valid_statuses TEXT[] := ARRAY['PENDING_PAYMENT', 'PENDING', 'CONFIRMED', 'COMPLETED', 'CANCELLED'];
BEGIN
    v_role := public.get_auth_role();
    IF v_role NOT IN ('SUPER_ADMIN', 'ADMIN') THEN
        RAISE EXCEPTION 'FORBIDDEN: Administrative clearance required to modify consultation bookings.';
    END IF;

    IF p_new_status NOT IN ('PENDING_PAYMENT', 'PENDING', 'CONFIRMED', 'COMPLETED', 'CANCELLED') THEN
        RAISE EXCEPTION 'INVALID_STATUS: The requested booking status "%" is not permitted.', p_new_status;
    END IF;

    SELECT * INTO v_booking FROM public.bookings WHERE id = p_booking_id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'NOT_FOUND: Booking record does not exist.';
    END IF;

    -- Enforce legal state transitions
    IF v_booking.status::text = 'COMPLETED' AND p_new_status = 'PENDING' THEN
        RAISE EXCEPTION 'INVALID_TRANSITION: A completed consultation cannot be reverted to pending.';
    END IF;

    UPDATE public.bookings
    SET status = CASE p_new_status
            WHEN 'PENDING_PAYMENT' THEN 'PENDING_PAYMENT'
            WHEN 'PENDING' THEN 'PENDING'
            WHEN 'CONFIRMED' THEN 'CONFIRMED'
            WHEN 'COMPLETED' THEN 'COMPLETED'
            WHEN 'CANCELLED' THEN 'CANCELLED'
        END,
        confirmed_at = CASE WHEN p_new_status = 'CONFIRMED' AND confirmed_at IS NULL THEN now() ELSE confirmed_at END,
        completed_at = CASE WHEN p_new_status = 'COMPLETED' THEN now() ELSE completed_at END,
        cancelled_at = CASE WHEN p_new_status = 'CANCELLED' THEN now() ELSE cancelled_at END,
        cancelled_by = CASE WHEN p_new_status = 'CANCELLED' THEN auth.uid() ELSE cancelled_by END,
        updated_at = now()
    WHERE id = p_booking_id;

    -- Log to activity audit trail
    PERFORM public.admin_log_activity(
        'UPDATE_BOOKING_STATUS',
        'bookings',
        p_booking_id,
        jsonb_build_object(
            'previous_status', v_booking.status,
            'new_status', p_new_status,
            'booking_reference', v_booking.booking_reference,
            'note', p_note
        )
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'booking_id', p_booking_id,
        'booking_reference', v_booking.booking_reference,
        'previous_status', v_booking.status,
        'status', p_new_status,
        'updated_at', now()
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_update_booking_status(UUID, TEXT, TEXT) TO authenticated, service_role;

-- 4. Concurrency-Safe Booking Rescheduling RPC
-- Enforces: caller role, blocked date check, slot conflict check, and atomic update
CREATE OR REPLACE FUNCTION public.admin_reschedule_booking(
    p_booking_id UUID,
    p_new_date DATE,
    p_new_time TIME,
    p_note TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_role TEXT;
    v_booking RECORD;
    v_new_end_time TIME;
    v_is_blocked BOOLEAN := FALSE;
    v_is_occupied BOOLEAN := FALSE;
    v_today_ist DATE;
    v_lock_key BIGINT;
BEGIN
    v_role := public.get_auth_role();
    IF v_role NOT IN ('SUPER_ADMIN', 'ADMIN') THEN
        RAISE EXCEPTION 'FORBIDDEN: Administrative clearance required to reschedule bookings.';
    END IF;

    SELECT * INTO v_booking FROM public.bookings WHERE id = p_booking_id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'NOT_FOUND: Booking record does not exist.';
    END IF;

    IF v_booking.status IN ('CANCELLED', 'COMPLETED') THEN
        RAISE EXCEPTION 'INVALID_ACTION: Cannot reschedule a booking that is %.', v_booking.status;
    END IF;

    -- Validate target date
    v_today_ist := (now() AT TIME ZONE 'Asia/Kolkata')::DATE;
    IF p_new_date < v_today_ist THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Target date cannot be in the past.';
    END IF;

    -- Check if target date is blocked
    SELECT EXISTS (
        SELECT 1 FROM public.blocked_dates WHERE blocked_date = p_new_date
    ) INTO v_is_blocked;

    IF v_is_blocked THEN
        RAISE EXCEPTION 'DATE_BLOCKED: The chambers are blocked/unavailable on %.', p_new_date;
    END IF;

    v_new_end_time := p_new_time + (v_booking.duration_minutes || ' minutes')::interval;

    -- Concurrency Protection: Acquire advisory transaction lock for the day
    v_lock_key := ('x' || substr(md5(p_new_date::text), 1, 15))::bit(64)::bigint;
    PERFORM pg_advisory_xact_lock(v_lock_key);

    -- Check Slot Overlap against other active bookings
    SELECT EXISTS (
        SELECT 1 FROM public.bookings
        WHERE date = p_new_date
          AND id != p_booking_id
          AND status IN ('CONFIRMED', 'PENDING', 'PENDING_PAYMENT')
          AND (
              (p_new_time >= start_time AND p_new_time < end_time) OR
              (v_new_end_time > start_time AND v_new_end_time <= end_time) OR
              (p_new_time <= start_time AND v_new_end_time >= end_time)
          )
    ) INTO v_is_occupied;

    IF v_is_occupied THEN
        RAISE EXCEPTION 'SLOT_OCCUPIED: The slot % on % conflicts with an existing booking.', p_new_time, p_new_date;
    END IF;

    -- Update booking
    UPDATE public.bookings
    SET date = p_new_date,
        start_time = p_new_time,
        end_time = v_new_end_time,
        status = 'CONFIRMED',
        updated_at = now()
    WHERE id = p_booking_id;

    -- Audit trail
    PERFORM public.admin_log_activity(
        'RESCHEDULE_BOOKING',
        'bookings',
        p_booking_id,
        jsonb_build_object(
            'booking_reference', v_booking.booking_reference,
            'previous_date', v_booking.date,
            'previous_time', v_booking.start_time,
            'new_date', p_new_date,
            'new_time', p_new_time,
            'note', p_note
        )
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'booking_id', p_booking_id,
        'booking_reference', v_booking.booking_reference,
        'new_date', p_new_date,
        'new_start_time', to_char(p_new_time, 'HH12:MI AM'),
        'updated_at', now()
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_reschedule_booking(UUID, DATE, TIME, TEXT) TO authenticated, service_role;

-- 5. Privileged User Role Management RPC
-- Enforces:
-- - Only SUPER_ADMIN can alter roles
-- - Caller cannot alter their own role (prevents accidental lockout or self-demotion)
-- - Last SUPER_ADMIN cannot be demoted/removed
CREATE OR REPLACE FUNCTION public.admin_update_user_role(
    p_target_user_id UUID,
    p_new_role TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_caller_role TEXT;
    v_target RECORD;
    v_super_count INT;
BEGIN
    v_caller_role := public.get_auth_role();
    IF v_caller_role != 'SUPER_ADMIN' THEN
        RAISE EXCEPTION 'FORBIDDEN: Only a SUPER_ADMIN may modify administrative user roles.';
    END IF;

    IF auth.uid() = p_target_user_id THEN
        RAISE EXCEPTION 'PREVENT_SELF_MUTATION: You cannot modify your own administrative role.';
    END IF;

    IF p_new_role NOT IN ('SUPER_ADMIN', 'ADMIN', 'EDITOR', 'VIEWER') THEN
        RAISE EXCEPTION 'INVALID_ROLE: Role "%" is not a valid administrative role.', p_new_role;
    END IF;

    SELECT * INTO v_target FROM public.profiles WHERE id = p_target_user_id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'NOT_FOUND: Target user profile not found.';
    END IF;

    -- Prevent demoting the last SUPER_ADMIN
    IF v_target.role = 'SUPER_ADMIN' AND p_new_role != 'SUPER_ADMIN' THEN
        SELECT count(*) INTO v_super_count FROM public.profiles WHERE role = 'SUPER_ADMIN';
        IF v_super_count <= 1 THEN
            RAISE EXCEPTION 'CANNOT_REMOVE_LAST_SUPER_ADMIN: The system must retain at least one SUPER_ADMIN account.';
        END IF;
    END IF;

    UPDATE public.profiles
    SET role = p_new_role,
        updated_at = now()
    WHERE id = p_target_user_id;

    -- Audit trail
    PERFORM public.admin_log_activity(
        'CHANGE_ADMIN_ROLE',
        'profiles',
        p_target_user_id,
        jsonb_build_object(
            'target_email', v_target.email,
            'previous_role', v_target.role,
            'new_role', p_new_role
        )
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'user_id', p_target_user_id,
        'email', v_target.email,
        'previous_role', v_target.role,
        'new_role', p_new_role,
        'updated_at', now()
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_update_user_role(UUID, TEXT) TO authenticated, service_role;

-- 6. Error Resolution RPC
CREATE OR REPLACE FUNCTION public.admin_resolve_error(
    p_error_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_role TEXT;
BEGIN
    v_role := public.get_auth_role();
    IF v_role NOT IN ('SUPER_ADMIN', 'ADMIN') THEN
        RAISE EXCEPTION 'FORBIDDEN: Administrative clearance required to resolve system errors.';
    END IF;

    UPDATE public.error_logs
    SET resolved = TRUE,
        resolved_at = now(),
        resolved_by = auth.uid()
    WHERE id = p_error_id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'error_id', p_error_id,
        'resolved', TRUE,
        'resolved_at', now()
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_resolve_error(UUID) TO authenticated, service_role;

-- 7. Daily Business Report Aggregation Procedure
CREATE OR REPLACE FUNCTION public.generate_daily_business_report(
    p_report_date DATE DEFAULT ((now() AT TIME ZONE 'Asia/Kolkata')::DATE - 1)
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_visitors INT := 0;
    v_page_views INT := 0;
    v_new_cust INT := 0;
    v_total_bookings INT := 0;
    v_confirmed_bookings INT := 0;
    v_completed_bookings INT := 0;
    v_payments_count INT := 0;
    v_revenue NUMERIC(12,2) := 0.00;
    v_new_blogs INT := 0;
    v_errors_count INT := 0;
    v_report_id UUID;
BEGIN
    -- Aggregations for the given IST day
    SELECT count(DISTINCT session_id), count(*) 
    INTO v_visitors, v_page_views
    FROM public.analytics_events
    WHERE (timestamp AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date;

    SELECT count(*) INTO v_new_cust
    FROM public.customers
    WHERE (created_at AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date;

    SELECT 
        count(*),
        count(*) FILTER (WHERE status = 'CONFIRMED'),
        count(*) FILTER (WHERE status = 'COMPLETED')
    INTO v_total_bookings, v_confirmed_bookings, v_completed_bookings
    FROM public.bookings
    WHERE (created_at AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date;

    -- Revenue from PAID payments only
    SELECT count(*), COALESCE(sum(amount), 0.00)
    INTO v_payments_count, v_revenue
    FROM public.payments
    WHERE (created_at AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date
      AND status = 'PAID';

    SELECT count(*) INTO v_new_blogs
    FROM public.blog_posts
    WHERE (created_at AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date;

    SELECT count(*) INTO v_errors_count
    FROM public.error_logs
    WHERE (created_at AT TIME ZONE 'Asia/Kolkata')::DATE = p_report_date;

    -- Upsert report
    INSERT INTO public.daily_reports (
        report_date,
        visitors,
        page_views,
        new_customers,
        consultations,
        confirmed_consultations,
        completed_consultations,
        payments_count,
        revenue,
        new_blog_posts,
        gallery_changes,
        system_errors,
        created_at,
        updated_at
    ) VALUES (
        p_report_date,
        v_visitors,
        v_page_views,
        v_new_cust,
        v_total_bookings,
        v_confirmed_bookings,
        v_completed_bookings,
        v_payments_count,
        v_revenue,
        v_new_blogs,
        0,
        v_errors_count,
        now(),
        now()
    )
    ON CONFLICT (report_date) DO UPDATE
    SET visitors = EXCLUDED.visitors,
        page_views = EXCLUDED.page_views,
        new_customers = EXCLUDED.new_customers,
        consultations = EXCLUDED.consultations,
        confirmed_consultations = EXCLUDED.confirmed_consultations,
        completed_consultations = EXCLUDED.completed_consultations,
        payments_count = EXCLUDED.payments_count,
        revenue = EXCLUDED.revenue,
        new_blog_posts = EXCLUDED.new_blog_posts,
        system_errors = EXCLUDED.system_errors,
        updated_at = now()
    RETURNING id INTO v_report_id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'report_id', v_report_id,
        'report_date', p_report_date,
        'revenue', v_revenue,
        'consultations', v_total_bookings,
        'page_views', v_page_views
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.generate_daily_business_report(DATE) TO authenticated, service_role;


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


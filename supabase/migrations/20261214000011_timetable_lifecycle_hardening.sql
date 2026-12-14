-- ==============================================================================
-- SAMS MIGRATION 011: TIMETABLE LIFECYCLE HARDENING
--
-- Reconciles the lifecycle schema introduced in Migration 010, adds database-level
-- protection for published entries, and makes draft replacement atomic.
-- Migration 007 (OR-Tools generation persistence) is intentionally untouched.
-- ==============================================================================

BEGIN;

-- ------------------------------------------------------------------------------
-- 1. RECONCILE LIFECYCLE COLUMNS AND LEGACY METADATA
-- ------------------------------------------------------------------------------

ALTER TABLE public.timetable_generations
    ADD COLUMN IF NOT EXISTS is_published BOOLEAN NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS published_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS published_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS archived_at TIMESTAMPTZ;

ALTER TABLE public.timetable_configurations
    ADD COLUMN IF NOT EXISTS published_generation_id UUID
        REFERENCES public.timetable_generations(id) ON DELETE SET NULL;

-- Avoid unsafe text-to-boolean casts when older metadata contains malformed values.
UPDATE public.timetable_generations
SET is_published = (lower(btrim(metadata->>'is_published')) = 'true')
WHERE is_published IS FALSE
  AND metadata ? 'is_published';

-- Keep at most one published generation per configuration. When legacy metadata
-- contains multiple published flags, retain the most recently published record.
WITH ranked AS (
    SELECT id,
           row_number() OVER (
               PARTITION BY timetable_configuration_id
               ORDER BY COALESCE(published_at, generation_completed_at, created_at) DESC,
                        created_at DESC,
                        id DESC
           ) AS rn
    FROM public.timetable_generations
    WHERE is_published = true
)
UPDATE public.timetable_generations AS tg
SET is_published = false,
    archived_at = COALESCE(tg.archived_at, NOW()),
    metadata = jsonb_set(
        COALESCE(tg.metadata, '{}'::jsonb),
        '{is_published}',
        'false'::jsonb,
        true
    )
FROM ranked
WHERE ranked.id = tg.id
  AND ranked.rn > 1;

-- Synchronize the pointer only where the database has an unambiguous published row.
UPDATE public.timetable_configurations AS tc
SET published_generation_id = tg.id
FROM public.timetable_generations AS tg
WHERE tg.timetable_configuration_id = tc.id
  AND tg.is_published = true;

CREATE INDEX IF NOT EXISTS idx_timetable_generations_published
    ON public.timetable_generations(timetable_configuration_id, is_published);

CREATE UNIQUE INDEX IF NOT EXISTS uq_one_published_generation_per_configuration
    ON public.timetable_generations(timetable_configuration_id)
    WHERE is_published = true;

-- ------------------------------------------------------------------------------
-- 2. PREVENT DIRECT MUTATION OF PUBLISHED TIMETABLE ENTRIES
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.guard_published_timetable_entry_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_generation_id UUID;
    v_is_published BOOLEAN;
BEGIN
    IF TG_OP = 'DELETE' OR TG_OP = 'UPDATE' THEN
        SELECT (
            tg.is_published = true
            OR lower(COALESCE(tg.metadata->>'is_published', 'false')) = 'true'
        )
        INTO v_is_published
        FROM public.timetable_generations AS tg
        WHERE tg.id = OLD.timetable_generation_id
        FOR UPDATE;

        IF COALESCE(v_is_published, false) THEN
            RAISE EXCEPTION 'Published timetable entries are immutable. Unpublish the timetable before modifying it.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    IF TG_OP = 'INSERT' OR TG_OP = 'UPDATE' THEN
        SELECT (
            tg.is_published = true
            OR lower(COALESCE(tg.metadata->>'is_published', 'false')) = 'true'
        )
        INTO v_is_published
        FROM public.timetable_generations AS tg
        WHERE tg.id = NEW.timetable_generation_id
        FOR UPDATE;

        IF COALESCE(v_is_published, false) THEN
            RAISE EXCEPTION 'Cannot add or move entries into a published timetable generation.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_published_timetable_entries
    ON public.timetable_entries;

CREATE TRIGGER trg_guard_published_timetable_entries
BEFORE INSERT OR UPDATE OR DELETE ON public.timetable_entries
FOR EACH ROW
EXECUTE FUNCTION public.guard_published_timetable_entry_mutation();

-- ------------------------------------------------------------------------------
-- 3. ATOMIC PUBLISH RPC
-- Lock order is configuration -> generation for all lifecycle operations. This
-- avoids the cross-generation deadlock possible when two publications race.
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.publish_timetable_generation_atomic(
    p_generation_id UUID,
    p_notify BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_configuration_id UUID;
    v_user_id UUID;
    v_user_name TEXT;
    v_gen RECORD;
    v_config RECORD;
    v_section_name TEXT;
    v_previous_pub_count INTEGER := 0;
    v_notif_count INTEGER := 0;
BEGIN
    IF NOT (public.is_admin() OR public.is_timetable_admin()) THEN
        RAISE EXCEPTION 'Unauthorized: caller lacks administrative privileges to publish timetables'
            USING ERRCODE = '42501';
    END IF;

    SELECT timetable_configuration_id
    INTO v_configuration_id
    FROM public.timetable_generations
    WHERE id = p_generation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation not found: %', p_generation_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_config
    FROM public.timetable_configurations
    WHERE id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Associated timetable configuration not found: %', v_configuration_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_gen
    FROM public.timetable_generations
    WHERE id = p_generation_id
      AND timetable_configuration_id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation changed or no longer exists.'
            USING ERRCODE = 'P0002';
    END IF;

    IF v_gen.status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'Only COMPLETED timetable generations can be published (current status: %)', v_gen.status
            USING ERRCODE = '22000';
    END IF;

    IF NOT v_config.is_active THEN
        RAISE EXCEPTION 'Cannot publish a timetable for an inactive configuration.'
            USING ERRCODE = '22000';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.timetable_entries
        WHERE timetable_generation_id = p_generation_id
    ) THEN
        RAISE EXCEPTION 'Cannot publish a timetable generation with no entries.'
            USING ERRCODE = '22000';
    END IF;

    SELECT name INTO v_section_name
    FROM public.class_sections
    WHERE id = v_config.section_id;

    v_user_id := auth.uid();

    SELECT COALESCE(
        NULLIF(TRIM(COALESCE(first_name, '') || ' ' || COALESCE(last_name, '')), ''),
        email,
        'Administrator'
    )
    INTO v_user_name
    FROM public.profiles
    WHERE id = v_user_id;

    UPDATE public.timetable_generations
    SET is_published = false,
        archived_at = COALESCE(archived_at, NOW()),
        metadata = jsonb_set(
            jsonb_set(COALESCE(metadata, '{}'::jsonb), '{is_published}', 'false'::jsonb, true),
            '{archived_at}', to_jsonb(NOW()::text), true
        )
    WHERE timetable_configuration_id = v_configuration_id
      AND id <> p_generation_id
      AND (
          is_published = true
          OR lower(COALESCE(metadata->>'is_published', 'false')) = 'true'
      );

    GET DIAGNOSTICS v_previous_pub_count = ROW_COUNT;

    UPDATE public.timetable_generations
    SET is_published = true,
        published_at = NOW(),
        published_by = v_user_id,
        archived_at = NULL,
        metadata = jsonb_set(
            jsonb_set(
                jsonb_set(
                    jsonb_set(COALESCE(metadata, '{}'::jsonb), '{is_published}', 'true'::jsonb, true),
                    '{published_at}', to_jsonb(NOW()::text), true
                ),
                '{published_by}', to_jsonb(v_user_id::text), true
            ),
            '{publisher_name}', to_jsonb(COALESCE(v_user_name, 'Administrator')), true
        )
    WHERE id = p_generation_id;

    UPDATE public.timetable_configurations
    SET generation_status = 'PUBLISHED',
        published_generation_id = p_generation_id,
        updated_at = NOW()
    WHERE id = v_configuration_id;

    IF p_notify IS DISTINCT FROM false THEN
        INSERT INTO public.notifications (
            user_id, title, message, type, is_read, action_url, created_at
        )
        SELECT recipients.user_id,
               'Timetable Published',
               'The official timetable for ' || COALESCE(v_section_name, 'your section') || ' has been published.',
               'TIMETABLE_UPDATE'::public.notification_type,
               false,
               '/timetable',
               NOW()
        FROM (
            SELECT DISTINCT s.id AS user_id
            FROM public.students AS s
            WHERE s.current_section_id = v_config.section_id
              AND s.is_active = true
            UNION
            SELECT DISTINCT se.student_id AS user_id
            FROM public.student_enrollments AS se
            WHERE se.section_id = v_config.section_id
              AND se.is_active = true
            UNION
            SELECT DISTINCT f.id AS user_id
            FROM public.faculty AS f
            JOIN public.faculty_subjects AS fs ON fs.faculty_id = f.id
            WHERE fs.section_id = v_config.section_id
        ) AS recipients;

        GET DIAGNOSTICS v_notif_count = ROW_COUNT;
    END IF;

    RETURN jsonb_build_object(
        'generation_id', p_generation_id,
        'configuration_id', v_configuration_id,
        'section_id', v_config.section_id,
        'section_name', v_section_name,
        'published_at', NOW(),
        'published_by', v_user_id,
        'publisher_name', COALESCE(v_user_name, 'Administrator'),
        'superseded_previous_count', v_previous_pub_count,
        'notifications_sent', v_notif_count
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.publish_timetable_generation_atomic(UUID, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.publish_timetable_generation_atomic(UUID, BOOLEAN) TO authenticated, service_role;

-- ------------------------------------------------------------------------------
-- 4. ATOMIC UNPUBLISH RPC
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.unpublish_timetable_generation_atomic(
    p_generation_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_configuration_id UUID;
    v_gen RECORD;
    v_config RECORD;
BEGIN
    IF NOT (public.is_admin() OR public.is_timetable_admin()) THEN
        RAISE EXCEPTION 'Unauthorized: caller lacks administrative privileges to unpublish timetables'
            USING ERRCODE = '42501';
    END IF;

    SELECT timetable_configuration_id
    INTO v_configuration_id
    FROM public.timetable_generations
    WHERE id = p_generation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation not found: %', p_generation_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_config
    FROM public.timetable_configurations
    WHERE id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Associated timetable configuration not found.'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_gen
    FROM public.timetable_generations
    WHERE id = p_generation_id
      AND timetable_configuration_id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation changed or no longer exists.'
            USING ERRCODE = 'P0002';
    END IF;

    UPDATE public.timetable_generations
    SET is_published = false,
        archived_at = NOW(),
        metadata = jsonb_set(
            jsonb_set(COALESCE(metadata, '{}'::jsonb), '{is_published}', 'false'::jsonb, true),
            '{archived_at}', to_jsonb(NOW()::text), true
        )
    WHERE id = p_generation_id;

    UPDATE public.timetable_configurations
    SET generation_status = 'GENERATED',
        published_generation_id = NULL,
        updated_at = NOW()
    WHERE id = v_configuration_id
      AND published_generation_id = p_generation_id;

    RETURN jsonb_build_object(
        'generation_id', p_generation_id,
        'configuration_id', v_configuration_id,
        'is_published', false,
        'archived_at', NOW()
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.unpublish_timetable_generation_atomic(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.unpublish_timetable_generation_atomic(UUID) TO authenticated, service_role;

-- ------------------------------------------------------------------------------
-- 5. ATOMIC DELETE RPC FOR UNPUBLISHED DRAFTS
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.delete_timetable_generation_atomic(
    p_generation_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_configuration_id UUID;
    v_gen RECORD;
    v_config RECORD;
    v_deleted_entries INTEGER := 0;
    v_remaining_generations INTEGER := 0;
BEGIN
    IF NOT (public.is_admin() OR public.is_timetable_admin()) THEN
        RAISE EXCEPTION 'Unauthorized: caller lacks administrative privileges'
            USING ERRCODE = '42501';
    END IF;

    SELECT timetable_configuration_id
    INTO v_configuration_id
    FROM public.timetable_generations
    WHERE id = p_generation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation not found: %', p_generation_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_config
    FROM public.timetable_configurations
    WHERE id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Associated timetable configuration not found.'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_gen
    FROM public.timetable_generations
    WHERE id = p_generation_id
      AND timetable_configuration_id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation changed or no longer exists.'
            USING ERRCODE = 'P0002';
    END IF;

    IF v_gen.is_published = true
       OR lower(COALESCE(v_gen.metadata->>'is_published', 'false')) = 'true'
       OR v_config.published_generation_id = p_generation_id THEN
        RAISE EXCEPTION 'Cannot delete a published timetable. Unpublish it first.'
            USING ERRCODE = '55000';
    END IF;

    DELETE FROM public.timetable_entries
    WHERE timetable_generation_id = p_generation_id;
    GET DIAGNOSTICS v_deleted_entries = ROW_COUNT;

    DELETE FROM public.timetable_generations
    WHERE id = p_generation_id;

    SELECT COUNT(*) INTO v_remaining_generations
    FROM public.timetable_generations
    WHERE timetable_configuration_id = v_configuration_id;

    IF v_remaining_generations = 0 THEN
        UPDATE public.timetable_configurations
        SET generation_status = 'DRAFT',
            published_generation_id = NULL,
            updated_at = NOW()
        WHERE id = v_configuration_id;
    END IF;

    RETURN jsonb_build_object(
        'generation_id', p_generation_id,
        'configuration_id', v_configuration_id,
        'deleted_entries_count', v_deleted_entries,
        'remaining_generations', v_remaining_generations
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.delete_timetable_generation_atomic(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_timetable_generation_atomic(UUID) TO authenticated, service_role;

-- ------------------------------------------------------------------------------
-- 6. ATOMIC DRAFT REPLACEMENT RPC
-- Validates every reference before replacing entries. Any error rolls back the
-- delete and all inserts as one PostgreSQL transaction.
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.update_timetable_draft_atomic(
    p_generation_id UUID,
    p_entries JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_configuration_id UUID;
    v_gen RECORD;
    v_config RECORD;
    v_entry JSONB;
    v_period_id UUID;
    v_subject_id UUID;
    v_faculty_id UUID;
    v_classroom_id UUID;
    v_occurrence_index INTEGER;
    v_session_type TEXT;
    v_is_lab BOOLEAN;
    v_notes TEXT;
    v_updated_count INTEGER := 0;
BEGIN
    IF NOT (public.is_admin() OR public.is_timetable_admin()) THEN
        RAISE EXCEPTION 'Unauthorized: caller lacks administrative privileges to update timetable drafts'
            USING ERRCODE = '42501';
    END IF;

    IF p_entries IS NULL
       OR jsonb_typeof(p_entries) <> 'array'
       OR jsonb_array_length(p_entries) = 0 THEN
        RAISE EXCEPTION 'At least one timetable entry is required.'
            USING ERRCODE = '22000';
    END IF;

    SELECT timetable_configuration_id
    INTO v_configuration_id
    FROM public.timetable_generations
    WHERE id = p_generation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation not found: %', p_generation_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_config
    FROM public.timetable_configurations
    WHERE id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Associated timetable configuration not found.'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_gen
    FROM public.timetable_generations
    WHERE id = p_generation_id
      AND timetable_configuration_id = v_configuration_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timetable generation changed or no longer exists.'
            USING ERRCODE = 'P0002';
    END IF;

    IF v_gen.status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'Only completed timetable generations can be edited.'
            USING ERRCODE = '22000';
    END IF;

    IF v_gen.is_published = true
       OR lower(COALESCE(v_gen.metadata->>'is_published', 'false')) = 'true'
       OR v_config.published_generation_id = p_generation_id THEN
        RAISE EXCEPTION 'Published timetables cannot be modified. Unpublish or create a new draft.'
            USING ERRCODE = '55000';
    END IF;

    -- Validate the complete replacement set before deleting the existing entries.
    FOR v_entry IN SELECT value FROM jsonb_array_elements(p_entries)
    LOOP
        v_period_id := (v_entry->>'timetable_period_id')::UUID;
        v_subject_id := (v_entry->>'subject_id')::UUID;
        v_faculty_id := (v_entry->>'faculty_id')::UUID;
        v_classroom_id := (v_entry->>'classroom_id')::UUID;
        v_occurrence_index := COALESCE((v_entry->>'occurrence_index')::INTEGER, 1);
        v_session_type := UPPER(TRIM(COALESCE(v_entry->>'session_type', 'THEORY')));
        v_is_lab := COALESCE((v_entry->>'is_lab')::BOOLEAN, false);
        v_notes := v_entry->>'notes';

        IF v_occurrence_index <= 0 THEN
            RAISE EXCEPTION 'Occurrence index must be positive.'
                USING ERRCODE = '22003';
        END IF;

        IF v_session_type = 'LAB' THEN
            v_session_type := 'LABORATORY';
        END IF;

        IF v_session_type NOT IN ('THEORY', 'LABORATORY', 'PRACTICAL', 'ELECTIVE', 'PROJECT') THEN
            RAISE EXCEPTION 'Invalid timetable session type: %', v_session_type
                USING ERRCODE = '22000';
        END IF;

        IF NOT EXISTS (
            SELECT 1 FROM public.timetable_periods
            WHERE id = v_period_id
              AND timetable_configuration_id = v_configuration_id
              AND is_active = true
        ) THEN
            RAISE EXCEPTION 'Timetable period does not exist, is inactive, or belongs to another configuration.'
                USING ERRCODE = '23503';
        END IF;

        IF NOT EXISTS (SELECT 1 FROM public.subjects WHERE id = v_subject_id) THEN
            RAISE EXCEPTION 'Referenced subject does not exist.'
                USING ERRCODE = '23503';
        END IF;

        IF NOT EXISTS (SELECT 1 FROM public.faculty WHERE id = v_faculty_id) THEN
            RAISE EXCEPTION 'Referenced faculty does not exist.'
                USING ERRCODE = '23503';
        END IF;

        IF NOT EXISTS (SELECT 1 FROM public.classrooms WHERE id = v_classroom_id) THEN
            RAISE EXCEPTION 'Referenced classroom does not exist.'
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    DELETE FROM public.timetable_entries
    WHERE timetable_generation_id = p_generation_id;

    FOR v_entry IN SELECT value FROM jsonb_array_elements(p_entries)
    LOOP
        v_period_id := (v_entry->>'timetable_period_id')::UUID;
        v_subject_id := (v_entry->>'subject_id')::UUID;
        v_faculty_id := (v_entry->>'faculty_id')::UUID;
        v_classroom_id := (v_entry->>'classroom_id')::UUID;
        v_occurrence_index := COALESCE((v_entry->>'occurrence_index')::INTEGER, 1);
        v_session_type := UPPER(TRIM(COALESCE(v_entry->>'session_type', 'THEORY')));
        v_is_lab := COALESCE((v_entry->>'is_lab')::BOOLEAN, false);
        v_notes := v_entry->>'notes';

        IF v_session_type = 'LAB' THEN
            v_session_type := 'LABORATORY';
        END IF;

        INSERT INTO public.timetable_entries (
            timetable_generation_id,
            section_id,
            subject_id,
            faculty_id,
            classroom_id,
            timetable_period_id,
            occurrence_index,
            session_type,
            is_lab,
            notes
        ) VALUES (
            p_generation_id,
            v_config.section_id,
            v_subject_id,
            v_faculty_id,
            v_classroom_id,
            v_period_id,
            v_occurrence_index,
            v_session_type::public.subject_type_enum,
            v_is_lab,
            v_notes
        );

        v_updated_count := v_updated_count + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'generation_id', p_generation_id,
        'updated_count', v_updated_count
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.update_timetable_draft_atomic(UUID, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_timetable_draft_atomic(UUID, JSONB) TO authenticated, service_role;

COMMIT;

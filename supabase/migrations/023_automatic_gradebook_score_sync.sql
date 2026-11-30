-- Keep each learner's grade-setup score in sync with the released assessments
-- linked to that setup column. Teachers may still verify or manually replace it.

ALTER TABLE public.assignment_groups
ADD COLUMN IF NOT EXISTS max_points NUMERIC(6,2) NOT NULL DEFAULT 5;

ALTER TABLE public.student_gradebook_scores
ADD COLUMN IF NOT EXISTS calculation_source TEXT NOT NULL DEFAULT 'manual',
ADD COLUMN IF NOT EXISTS source_earned NUMERIC(10,2),
ADD COLUMN IF NOT EXISTS source_possible NUMERIC(10,2),
ADD COLUMN IF NOT EXISTS source_assessment_count INTEGER,
ADD COLUMN IF NOT EXISTS verified_at TIMESTAMPTZ,
ADD COLUMN IF NOT EXISTS verified_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'student_gradebook_scores_calculation_source_check'
          AND conrelid = 'public.student_gradebook_scores'::regclass
    ) THEN
        ALTER TABLE public.student_gradebook_scores
        ADD CONSTRAINT student_gradebook_scores_calculation_source_check
        CHECK (calculation_source IN ('manual', 'assessment_sync'));
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.recalculate_student_gradebook_group(
    p_student_id UUID,
    p_assignment_group_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_subject_id UUID;
    v_max_points NUMERIC(6,2);
    v_earned NUMERIC(10,2) := 0;
    v_possible NUMERIC(10,2) := 0;
    v_assessment_count INTEGER := 0;
    v_scaled_score NUMERIC(6,2);
BEGIN
    IF p_student_id IS NULL OR p_assignment_group_id IS NULL THEN
        RETURN;
    END IF;

    SELECT subject_id, GREATEST(COALESCE(max_points, 5), 0.01)
    INTO v_subject_id, v_max_points
    FROM public.assignment_groups
    WHERE id = p_assignment_group_id;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    WITH latest_assignment_submissions AS (
        SELECT DISTINCT ON (assignment.id)
            submission.total_grade AS earned,
            assignment.total_marks AS possible,
            submission.status,
            submission.is_released
        FROM public.assignments AS assignment
        JOIN public.assignment_submissions AS submission
          ON submission.assignment_id = assignment.id
        WHERE assignment.group_id = p_assignment_group_id
          AND assignment.subject_id = v_subject_id
          AND assignment.status = 'published'
          AND COALESCE(assignment.counts_towards_final, TRUE)
          AND submission.student_id = p_student_id
        ORDER BY assignment.id, submission.submitted_at DESC NULLS LAST, submission.id DESC
    ),
    latest_quiz_submissions AS (
        SELECT DISTINCT ON (quiz.id)
            submission.score AS earned,
            COALESCE(NULLIF(submission.total_points, 0), NULLIF(quiz.points_possible, 0)) AS possible,
            submission.status
        FROM public.quizzes AS quiz
        JOIN public.quiz_submissions AS submission
          ON submission.quiz_id = quiz.id
        WHERE quiz.group_id = p_assignment_group_id
          AND quiz.subject_id = v_subject_id
          AND quiz.status = 'published'
          AND COALESCE(quiz.counts_towards_final, TRUE)
          AND submission.student_id = p_student_id
        ORDER BY quiz.id, submission.completed_at DESC NULLS LAST, submission.id DESC
    ),
    completed_results AS (
        SELECT
            LEAST(GREATEST(COALESCE(earned, 0), 0), possible) AS earned,
            possible
        FROM latest_assignment_submissions
        WHERE status = 'graded'
          AND COALESCE(is_released, FALSE)
          AND possible > 0

        UNION ALL

        SELECT
            LEAST(GREATEST(COALESCE(earned, 0), 0), possible) AS earned,
            possible
        FROM latest_quiz_submissions
        WHERE status = 'completed'
          AND possible > 0
    )
    SELECT
        COALESCE(SUM(earned), 0),
        COALESCE(SUM(possible), 0),
        COUNT(*)::INTEGER
    INTO v_earned, v_possible, v_assessment_count
    FROM completed_results;

    IF v_assessment_count = 0 OR v_possible <= 0 THEN
        DELETE FROM public.student_gradebook_scores
        WHERE student_id = p_student_id
          AND assignment_group_id = p_assignment_group_id
          AND calculation_source = 'assessment_sync';
        RETURN;
    END IF;

    v_scaled_score := ROUND(
        LEAST(1, GREATEST(0, v_earned / v_possible)) * v_max_points,
        2
    );

    INSERT INTO public.student_gradebook_scores (
        subject_id,
        assignment_group_id,
        student_id,
        score,
        calculation_source,
        source_earned,
        source_possible,
        source_assessment_count,
        verified_at,
        verified_by,
        updated_at
    ) VALUES (
        v_subject_id,
        p_assignment_group_id,
        p_student_id,
        v_scaled_score,
        'assessment_sync',
        v_earned,
        v_possible,
        v_assessment_count,
        NULL,
        NULL,
        NOW()
    )
    ON CONFLICT (student_id, assignment_group_id)
    DO UPDATE SET
        subject_id = EXCLUDED.subject_id,
        score = EXCLUDED.score,
        calculation_source = EXCLUDED.calculation_source,
        source_earned = EXCLUDED.source_earned,
        source_possible = EXCLUDED.source_possible,
        source_assessment_count = EXCLUDED.source_assessment_count,
        verified_at = NULL,
        verified_by = NULL,
        updated_at = NOW();
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_gradebook_from_assignment_submission()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_old_group_id UUID;
    v_new_group_id UUID;
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.assignment_id IS NOT DISTINCT FROM NEW.assignment_id
       AND OLD.student_id IS NOT DISTINCT FROM NEW.student_id
       AND OLD.total_grade IS NOT DISTINCT FROM NEW.total_grade
       AND OLD.status IS NOT DISTINCT FROM NEW.status
       AND OLD.is_released IS NOT DISTINCT FROM NEW.is_released THEN
        RETURN NEW;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        SELECT group_id INTO v_old_group_id
        FROM public.assignments
        WHERE id = OLD.assignment_id;

        PERFORM public.recalculate_student_gradebook_group(OLD.student_id, v_old_group_id);
    END IF;

    IF TG_OP <> 'DELETE' THEN
        SELECT group_id INTO v_new_group_id
        FROM public.assignments
        WHERE id = NEW.assignment_id;

        IF TG_OP = 'INSERT'
           OR NEW.student_id IS DISTINCT FROM OLD.student_id
           OR v_new_group_id IS DISTINCT FROM v_old_group_id THEN
            PERFORM public.recalculate_student_gradebook_group(NEW.student_id, v_new_group_id);
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_gradebook_from_quiz_submission()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_old_group_id UUID;
    v_new_group_id UUID;
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.quiz_id IS NOT DISTINCT FROM NEW.quiz_id
       AND OLD.student_id IS NOT DISTINCT FROM NEW.student_id
       AND OLD.score IS NOT DISTINCT FROM NEW.score
       AND OLD.total_points IS NOT DISTINCT FROM NEW.total_points
       AND OLD.status IS NOT DISTINCT FROM NEW.status THEN
        RETURN NEW;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        SELECT group_id INTO v_old_group_id
        FROM public.quizzes
        WHERE id = OLD.quiz_id;

        PERFORM public.recalculate_student_gradebook_group(OLD.student_id, v_old_group_id);
    END IF;

    IF TG_OP <> 'DELETE' THEN
        SELECT group_id INTO v_new_group_id
        FROM public.quizzes
        WHERE id = NEW.quiz_id;

        IF TG_OP = 'INSERT'
           OR NEW.student_id IS DISTINCT FROM OLD.student_id
           OR v_new_group_id IS DISTINCT FROM v_old_group_id THEN
            PERFORM public.recalculate_student_gradebook_group(NEW.student_id, v_new_group_id);
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_gradebook_after_assessment_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_student_id UUID;
BEGIN
    IF TG_TABLE_NAME = 'assignments' THEN
        FOR v_student_id IN
            SELECT DISTINCT student_id
            FROM public.assignment_submissions
            WHERE assignment_id = NEW.id
        LOOP
            PERFORM public.recalculate_student_gradebook_group(v_student_id, OLD.group_id);
            IF NEW.group_id IS DISTINCT FROM OLD.group_id THEN
                PERFORM public.recalculate_student_gradebook_group(v_student_id, NEW.group_id);
            END IF;
        END LOOP;
    ELSIF TG_TABLE_NAME = 'quizzes' THEN
        FOR v_student_id IN
            SELECT DISTINCT student_id
            FROM public.quiz_submissions
            WHERE quiz_id = NEW.id
        LOOP
            PERFORM public.recalculate_student_gradebook_group(v_student_id, OLD.group_id);
            IF NEW.group_id IS DISTINCT FROM OLD.group_id THEN
                PERFORM public.recalculate_student_gradebook_group(v_student_id, NEW.group_id);
            END IF;
        END LOOP;
    END IF;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.rescale_automatic_gradebook_scores()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_student_id UUID;
BEGIN
    IF NEW.max_points IS NOT DISTINCT FROM OLD.max_points THEN
        RETURN NEW;
    END IF;

    FOR v_student_id IN
        SELECT student_id
        FROM public.student_gradebook_scores
        WHERE assignment_group_id = NEW.id
          AND calculation_source = 'assessment_sync'
    LOOP
        PERFORM public.recalculate_student_gradebook_group(v_student_id, NEW.id);
    END LOOP;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS assignment_submission_gradebook_sync ON public.assignment_submissions;
CREATE TRIGGER assignment_submission_gradebook_sync
AFTER INSERT OR UPDATE OR DELETE ON public.assignment_submissions
FOR EACH ROW EXECUTE FUNCTION public.sync_gradebook_from_assignment_submission();

DROP TRIGGER IF EXISTS quiz_submission_gradebook_sync ON public.quiz_submissions;
CREATE TRIGGER quiz_submission_gradebook_sync
AFTER INSERT OR UPDATE OR DELETE ON public.quiz_submissions
FOR EACH ROW EXECUTE FUNCTION public.sync_gradebook_from_quiz_submission();

DROP TRIGGER IF EXISTS assignment_gradebook_link_sync ON public.assignments;
CREATE TRIGGER assignment_gradebook_link_sync
AFTER UPDATE OF group_id, subject_id, total_marks, counts_towards_final, status
ON public.assignments
FOR EACH ROW EXECUTE FUNCTION public.sync_gradebook_after_assessment_change();

DROP TRIGGER IF EXISTS quiz_gradebook_link_sync ON public.quizzes;
CREATE TRIGGER quiz_gradebook_link_sync
AFTER UPDATE OF group_id, subject_id, points_possible, counts_towards_final, status
ON public.quizzes
FOR EACH ROW EXECUTE FUNCTION public.sync_gradebook_after_assessment_change();

DROP TRIGGER IF EXISTS assignment_group_score_rescale ON public.assignment_groups;
CREATE TRIGGER assignment_group_score_rescale
AFTER UPDATE OF max_points ON public.assignment_groups
FOR EACH ROW EXECUTE FUNCTION public.rescale_automatic_gradebook_scores();

REVOKE ALL ON FUNCTION public.recalculate_student_gradebook_group(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.recalculate_student_gradebook_group(UUID, UUID) FROM anon, authenticated;

-- Populate automatic scores for assessments that were already graded before this migration.
DO $$
DECLARE
    v_target RECORD;
BEGIN
    FOR v_target IN
        SELECT DISTINCT submission.student_id, assignment.group_id
        FROM public.assignment_submissions AS submission
        JOIN public.assignments AS assignment ON assignment.id = submission.assignment_id
        WHERE assignment.group_id IS NOT NULL

        UNION

        SELECT DISTINCT submission.student_id, quiz.group_id
        FROM public.quiz_submissions AS submission
        JOIN public.quizzes AS quiz ON quiz.id = submission.quiz_id
        WHERE quiz.group_id IS NOT NULL
    LOOP
        PERFORM public.recalculate_student_gradebook_group(v_target.student_id, v_target.group_id);
    END LOOP;
END;
$$;

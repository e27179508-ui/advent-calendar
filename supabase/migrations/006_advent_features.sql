-- Advent feature hardening: immutable task audit trail and report revision snapshots.
-- Existing tables and policies are retained; this migration adds audit triggers only.

CREATE OR REPLACE FUNCTION public.advent_log_task_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_editor uuid;
BEGIN
  v_editor := public.advent_my_participant_id();
  IF TG_OP = 'UPDATE' AND (
    OLD.title IS DISTINCT FROM NEW.title OR
    OLD.description IS DISTINCT FROM NEW.description
  ) THEN
    INSERT INTO public.task_history (
      task_id, editor_id, old_title, old_description, new_title, new_description, changed_at
    ) VALUES (
      NEW.id, v_editor, OLD.title, OLD.description, NEW.title, NEW.description, now()
    );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS advent_task_history_trigger ON public.tasks;
CREATE TRIGGER advent_task_history_trigger
AFTER UPDATE ON public.tasks
FOR EACH ROW EXECUTE FUNCTION public.advent_log_task_changes();

CREATE OR REPLACE FUNCTION public.advent_snapshot_report_revision()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF OLD.content IS DISTINCT FROM NEW.content THEN
    INSERT INTO public.report_revisions(report_id, content, created_at)
    VALUES (OLD.id, OLD.content, now());
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS advent_report_revision_trigger ON public.reports;
CREATE TRIGGER advent_report_revision_trigger
BEFORE UPDATE ON public.reports
FOR EACH ROW EXECUTE FUNCTION public.advent_snapshot_report_revision();

-- Do not allow clients to alter report ownership when updating their own report.
CREATE OR REPLACE FUNCTION public.advent_keep_report_owner()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.participant_id IS DISTINCT FROM OLD.participant_id
     OR NEW.task_id IS DISTINCT FROM OLD.task_id THEN
    RAISE EXCEPTION 'Нельзя менять владельца или задание отчёта';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS advent_report_owner_guard ON public.reports;
CREATE TRIGGER advent_report_owner_guard
BEFORE UPDATE ON public.reports
FOR EACH ROW EXECUTE FUNCTION public.advent_keep_report_owner();

-- Participant-created tasks always enter the moderation queue.
CREATE OR REPLACE FUNCTION public.advent_force_new_task_draft()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.advent_is_organizer() THEN
    NEW.status := 'draft';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS advent_new_task_draft_trigger ON public.tasks;
CREATE TRIGGER advent_new_task_draft_trigger
BEFORE INSERT ON public.tasks
FOR EACH ROW EXECUTE FUNCTION public.advent_force_new_task_draft();

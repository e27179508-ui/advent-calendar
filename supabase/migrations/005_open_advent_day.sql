-- Atomic opening of today's shared Advent task.
-- Run this migration in Supabase SQL Editor.

CREATE OR REPLACE FUNCTION public.open_advent_day()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_timezone text;
  v_today date;
  v_day public.calendar_days%ROWTYPE;
  v_task public.tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR public.advent_my_participant_id() IS NULL THEN
    RAISE EXCEPTION 'Участница не авторизована';
  END IF;

  SELECT timezone
    INTO v_timezone
  FROM public.advent_settings
  WHERE id = 1;

  IF v_timezone IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;

  v_today := (now() AT TIME ZONE v_timezone)::date;

  IF NOT EXISTS (
    SELECT 1 FROM public.advent_settings
    WHERE id = 1 AND v_today BETWEEN start_date AND end_date
  ) THEN
    RAISE EXCEPTION 'Сегодня нет открываемого окна адвента';
  END IF;

  -- Serialize all attempts for this date.
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));

  SELECT *
    INTO v_day
  FROM public.calendar_days
  WHERE calendar_date = v_today;

  IF FOUND THEN
    SELECT * INTO v_task
    FROM public.tasks
    WHERE id = v_day.task_id;

    RETURN jsonb_build_object(
      'calendar_date', v_day.calendar_date,
      'opened_at', v_day.opened_at,
      'original_title', v_day.original_title,
      'original_description', v_day.original_description,
      'task', to_jsonb(v_task)
    );
  END IF;

  -- SKIP LOCKED also prevents two different dates from claiming one task.
  SELECT *
    INTO v_task
  FROM public.tasks
  WHERE status = 'ready'
    AND NOT EXISTS (
      SELECT 1 FROM public.calendar_days cd
      WHERE cd.task_id = tasks.id
    )
  ORDER BY random()
  FOR UPDATE SKIP LOCKED
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Нет доступных заданий. Организатору нужно добавить задания со статусом ready';
  END IF;

  UPDATE public.tasks
  SET status = 'assigned', updated_at = now()
  WHERE id = v_task.id
  RETURNING * INTO v_task;

  INSERT INTO public.calendar_days (
    calendar_date, task_id, opened_at, original_title, original_description
  )
  VALUES (
    v_today, v_task.id, now(), v_task.title, v_task.description
  )
  RETURNING * INTO v_day;

  RETURN jsonb_build_object(
    'calendar_date', v_day.calendar_date,
    'opened_at', v_day.opened_at,
    'original_title', v_day.original_title,
    'original_description', v_day.original_description,
    'task', to_jsonb(v_task)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.open_advent_day() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.open_advent_day() TO authenticated;

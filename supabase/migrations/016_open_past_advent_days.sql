-- 016: let participants open any scheduled day up to the current effective Zurich date.
-- Previously opened days, reports, completions and feedback are preserved.
CREATE OR REPLACE FUNCTION public.open_advent_day_for_date(p_calendar_date date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_timezone text;
  v_today date;
  v_start date;
  v_end date;
  v_day public.calendar_days%ROWTYPE;
  v_task public.tasks%ROWTYPE;
  v_payload jsonb;
  v_creator uuid;
BEGIN
  IF auth.uid() IS NULL OR public.advent_my_participant_id() IS NULL THEN
    RAISE EXCEPTION 'Участница не авторизована';
  END IF;

  SELECT timezone, start_date, end_date
    INTO v_timezone, v_start, v_end
  FROM public.advent_settings
  WHERE id = 1;

  IF v_timezone IS NULL OR v_start IS NULL OR v_end IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;

  v_today := ((now() AT TIME ZONE v_timezone) - interval '2 hours')::date;

  IF p_calendar_date IS NULL OR p_calendar_date < v_start OR p_calendar_date > v_today OR p_calendar_date > v_end THEN
    RAISE EXCEPTION 'Можно открыть только уже наступивший день календаря';
  END IF;

  -- Serialize with schedule edits and all other day openings.
  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || p_calendar_date::text));

  SELECT *
    INTO v_day
  FROM public.calendar_days
  WHERE calendar_date = p_calendar_date;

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

  SELECT task_payload
    INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = p_calendar_date;

  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Задание на этот день ещё не назначено организатором';
  END IF;

  SELECT id INTO v_creator
  FROM public.participants
  WHERE is_organizer = true
  LIMIT 1;

  IF v_creator IS NULL THEN
    RAISE EXCEPTION 'Не найден профиль организатора';
  END IF;

  INSERT INTO public.tasks(
    creator_id, title, description, category, duration_minutes,
    planning, budget, constraints, is_extra, status
  )
  VALUES (
    v_creator,
    v_payload->>'title',
    v_payload->>'description',
    v_payload->>'category',
    NULL,
    coalesce(v_payload->>'planning','spontaneous'),
    coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''),
    coalesce((v_payload->>'is_extra')::boolean,false),
    'assigned'
  )
  RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(
    calendar_date, task_id, opened_at, original_title, original_description
  )
  VALUES (
    p_calendar_date, v_task.id, now(), v_task.title, v_task.description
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

REVOKE ALL ON FUNCTION public.open_advent_day_for_date(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.open_advent_day_for_date(date) TO authenticated;

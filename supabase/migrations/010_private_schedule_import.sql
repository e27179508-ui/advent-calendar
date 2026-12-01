-- Private preassigned Advent schedule. Future task content is not readable through table APIs.
CREATE TABLE IF NOT EXISTS public.advent_private_schedule (
  calendar_date date PRIMARY KEY,
  task_payload jsonb NOT NULL,
  source_ids text[] NOT NULL DEFAULT '{}',
  imported_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.advent_private_schedule ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.advent_private_schedule FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.advent_import_schedule(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_item jsonb;
  v_count integer;
  v_inserted integer := 0;
  v_date date;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может импортировать расписание';
  END IF;
  IF jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) <> 24 THEN
    RAISE EXCEPTION 'Файл должен содержать ровно 24 задания';
  END IF;
  IF EXISTS (SELECT 1 FROM public.calendar_days) THEN
    RAISE EXCEPTION 'Расписание нельзя заменить после открытия первого окошка';
  END IF;
  IF EXISTS (SELECT 1 FROM public.advent_private_schedule) THEN
    RAISE EXCEPTION 'Расписание уже импортировано. Повторный импорт заблокирован';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    IF coalesce(v_item->>'date','') !~ '^2026-12-(0[1-9]|1[0-9]|2[0-4])$'
       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание и категорию каждого задания';
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_count
  FROM jsonb_array_elements(p_items);
  IF v_count <> 24 THEN
    RAISE EXCEPTION 'Даты должны быть уникальными: по одному заданию на каждый день с 1 по 24 декабря';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (v_date, v_item, ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb))));
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object('imported', v_inserted, 'first_date', '2026-12-01', 'last_date', '2026-12-24');
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_count integer; v_opened integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT count(*) INTO v_count FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  RETURN jsonb_build_object('imported', v_count, 'opened', v_opened, 'ready', v_count = 24);
END;
$$;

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
  v_payload jsonb;
  v_creator uuid;
BEGIN
  IF auth.uid() IS NULL OR public.advent_my_participant_id() IS NULL THEN
    RAISE EXCEPTION 'Участница не авторизована';
  END IF;
  SELECT timezone INTO v_timezone FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL THEN RAISE EXCEPTION 'Настройки адвента не найдены'; END IF;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  IF NOT EXISTS (SELECT 1 FROM public.advent_settings WHERE id = 1 AND v_today BETWEEN start_date AND end_date) THEN
    RAISE EXCEPTION 'Сегодня нет открываемого окна адвента';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload FROM public.advent_private_schedule WHERE calendar_date = v_today;
  IF v_payload IS NOT NULL THEN
    SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true ORDER BY created_at LIMIT 1;
    INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
    VALUES (
      v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
      NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
      nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
    ) RETURNING * INTO v_task;
  ELSE
    SELECT * INTO v_task FROM public.tasks
    WHERE status = 'ready' AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.task_id = tasks.id)
    ORDER BY random() FOR UPDATE SKIP LOCKED LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'Для этого дня ещё не импортировано расписание'; END IF;
    UPDATE public.tasks SET status='assigned',updated_at=now() WHERE id=v_task.id RETURNING * INTO v_task;
  END IF;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_import_schedule(jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_schedule_status() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.open_advent_day() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_import_schedule(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_schedule_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.open_advent_day() TO authenticated;

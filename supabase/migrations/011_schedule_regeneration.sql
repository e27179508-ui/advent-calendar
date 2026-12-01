-- Export the complete organizer-visible calendar history and safely replace only unopened dates.
-- Existing opened tasks, reports, completions and feedback are never modified.

CREATE OR REPLACE FUNCTION public.advent_export_calendar_history()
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
  v_opened jsonb;
  v_remaining jsonb;
  v_used jsonb;
  v_counts jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может выгружать историю календаря';
  END IF;

  SELECT timezone, start_date, end_date
    INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL OR v_start IS NULL OR v_end IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;
  v_today := (now() AT TIME ZONE v_timezone)::date;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'date', cd.calendar_date,
      'opened_at', cd.opened_at,
      'title', coalesce(cd.original_title, t.title),
      'description', coalesce(cd.original_description, t.description),
      'category', t.category,
      'source_ids', to_jsonb(coalesce(ps.source_ids, ARRAY[]::text[]))
    ) ORDER BY cd.calendar_date
  ), '[]'::jsonb)
  INTO v_opened
  FROM public.calendar_days cd
  LEFT JOIN public.tasks t ON t.id = cd.task_id
  LEFT JOIN public.advent_private_schedule ps ON ps.calendar_date = cd.calendar_date;

  SELECT coalesce(jsonb_agg(to_jsonb((d::date)::text) ORDER BY d), '[]'::jsonb)
  INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date
  );

  SELECT coalesce(jsonb_agg(DISTINCT source_id), '[]'::jsonb)
  INTO v_used
  FROM public.calendar_days cd
  JOIN public.advent_private_schedule ps ON ps.calendar_date = cd.calendar_date
  CROSS JOIN LATERAL unnest(ps.source_ids) AS u(source_id);

  SELECT jsonb_build_object(
    'small', count(*) FILTER (WHERE t.category = 'small'),
    'call', count(*) FILTER (WHERE t.category = 'call'),
    'quest', count(*) FILTER (WHERE t.category = 'quest'),
    'meeting', count(*) FILTER (WHERE t.category = 'meeting')
  )
  INTO v_counts
  FROM public.calendar_days cd
  LEFT JOIN public.tasks t ON t.id = cd.task_id;

  RETURN jsonb_build_object(
    'version', 1,
    'calendar_year', extract(year FROM v_start)::integer,
    'timezone', v_timezone,
    'today', v_today,
    'generated_at', now(),
    'opened_days', v_opened,
    'remaining_dates', v_remaining,
    'used_source_ids', v_used,
    'opened_category_counts', v_counts
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_replace_remaining_schedule(p_items jsonb)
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
  v_first date;
  v_expected integer;
  v_received integer;
  v_item jsonb;
  v_date date;
  v_inserted integer := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может обновлять расписание';
  END IF;

  -- Serialize imports with the daily opening operation.
  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));

  SELECT timezone, start_date, end_date
    INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL OR v_start IS NULL OR v_end IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  v_first := greatest(v_today, v_start);

  SELECT count(*) INTO v_expected
  FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date
  );

  IF v_expected = 0 THEN
    RAISE EXCEPTION 'Нет оставшихся дней для обновления';
  END IF;
  IF jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'JSON должен содержать массив заданий';
  END IF;
  v_received := jsonb_array_length(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'Ожидается % заданий для оставшихся дат, получено %', v_expected, v_received;
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    IF jsonb_typeof(v_item) <> 'object'
       OR length(coalesce(v_item->>'date','')) <> 10
       OR substring(coalesce(v_item->>'date','') from 5 for 1) <> '-'
       OR substring(coalesce(v_item->>'date','') from 8 for 1) <> '-'
       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = ''
       OR coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting')
       OR jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS s(value) WHERE jsonb_typeof(s.value) <> 'string')
       OR jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean'
       OR coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all')
       OR coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Проверьте дату, название, описание, категорию и типы полей';
    END IF;
    BEGIN
      v_date := (v_item->>'date')::date;
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Некорректная дата в расписании';
    END;
    IF v_date < v_first OR v_date > v_end THEN
      RAISE EXCEPTION 'Дата % не входит в диапазон оставшихся дней', v_date;
    END IF;
    IF EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = v_date) THEN
      RAISE EXCEPTION 'День % уже открыт и не может быть изменён', v_date;
    END IF;
  END LOOP;

  SELECT count(DISTINCT value->>'date') INTO v_received
  FROM jsonb_array_elements(p_items);
  IF v_received <> v_expected THEN
    RAISE EXCEPTION 'В JSON должны быть уникальные даты для каждого оставшегося дня';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM generate_series(v_first::timestamp, v_end::timestamp, interval '1 day') AS g(d)
    WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) x WHERE x.value->>'date' = g.d::date::text)
  ) THEN
    RAISE EXCEPTION 'В JSON отсутствует одна или несколько оставшихся дат';
  END IF;

  -- Keep schedule rows belonging to opened days as the source history.
  DELETE FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := (v_item->>'date')::date;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item,
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened_preserved', (SELECT count(*) FROM public.calendar_days),
    'remaining_dates', v_expected,
    'first_date', v_first,
    'last_date', v_end
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_schedule_status()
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
  v_imported integer;
  v_opened integer;
  v_remaining integer;
  v_scheduled integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  v_today := (now() AT TIME ZONE v_timezone)::date;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date);
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= greatest(v_today, v_start)
    AND ps.calendar_date <= v_end
    AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', v_remaining,
    'ready', v_remaining > 0 AND v_scheduled = v_remaining
  );
END;
$$;

-- Opening a day takes the same global lock, so an import cannot race with a reveal.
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

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));
  PERFORM pg_advisory_xact_lock(hashtext('advent-day-' || v_today::text));
  SELECT * INTO v_day FROM public.calendar_days WHERE calendar_date = v_today;
  IF FOUND THEN
    SELECT * INTO v_task FROM public.tasks WHERE id = v_day.task_id;
    RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
  END IF;

  SELECT task_payload INTO v_payload
  FROM public.advent_private_schedule
  WHERE calendar_date = v_today;
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Расписание на сегодня ещё не импортировано организатором';
  END IF;

  SELECT id INTO v_creator FROM public.participants WHERE is_organizer = true LIMIT 1;
  INSERT INTO public.tasks(creator_id,title,description,category,duration_minutes,planning,budget,constraints,is_extra,status)
  VALUES (
    v_creator, v_payload->>'title', v_payload->>'description', v_payload->>'category',
    NULL, coalesce(v_payload->>'planning','spontaneous'), coalesce(v_payload->>'budget','unknown'),
    nullif(v_payload->>'constraints',''), coalesce((v_payload->>'is_extra')::boolean,false), 'assigned'
  ) RETURNING * INTO v_task;

  INSERT INTO public.calendar_days(calendar_date,task_id,opened_at,original_title,original_description)
  VALUES(v_today,v_task.id,now(),v_task.title,v_task.description) RETURNING * INTO v_day;
  RETURN jsonb_build_object('calendar_date',v_day.calendar_date,'opened_at',v_day.opened_at,'original_title',v_day.original_title,'original_description',v_day.original_description,'task',to_jsonb(v_task));
END;
$$;

REVOKE ALL ON FUNCTION public.advent_export_calendar_history() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_replace_remaining_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_export_calendar_history() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_replace_remaining_schedule(jsonb) TO authenticated;

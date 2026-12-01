-- 013: rolling 24-task calendar with incremental, append-only imports.
-- The first batch starts on the current effective Zurich date. Later batches
-- continue after the last scheduled/opened date. The calendar ends at task 24.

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
  v_last date;
  v_first date;
  v_end date;
  v_received integer;
  v_existing integer;
  v_opened integer;
  v_total integer;
  v_item jsonb;
  v_date date;
  v_inserted integer := 0;
  v_ids text[];
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может обновлять расписание';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));

  SELECT timezone, start_date INTO v_timezone, v_start
  FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL OR v_start IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;
  v_today := ((now() AT TIME ZONE v_timezone) - interval '2 hours')::date;

  IF jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'JSON должен содержать массив заданий';
  END IF;
  v_received := jsonb_array_length(p_items);
  IF v_received < 1 THEN
    RAISE EXCEPTION 'Добавь хотя бы одно уникальное задание';
  END IF;

  SELECT count(*) INTO v_existing FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_total FROM (
    SELECT calendar_date FROM public.advent_private_schedule
    UNION
    SELECT calendar_date FROM public.calendar_days
  ) u;

  IF v_total + v_received > 24 THEN
    RAISE EXCEPTION 'Можно назначить максимум 24 уникальных задания. Уже назначено: %, в этой загрузке: %', v_total, v_received;
  END IF;

  IF v_existing = 0 AND v_opened = 0 THEN
    v_first := v_today;
    v_start := v_today;
  ELSE
    SELECT max(d) INTO v_last FROM (
      SELECT max(calendar_date) AS d FROM public.advent_private_schedule
      UNION ALL
      SELECT max(calendar_date) AS d FROM public.calendar_days
    ) q;
    v_first := greatest(v_today, v_last + 1);
  END IF;
  v_end := v_first + v_received - 1;

  -- Validate every task before writing any rows.
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    IF jsonb_typeof(v_item) <> 'object' THEN
      RAISE EXCEPTION 'Каждое задание должно быть JSON-объектом';
    END IF;
    IF coalesce(v_item->>'title','') = '' OR coalesce(v_item->>'description','') = '' THEN
      RAISE EXCEPTION 'У каждого задания должны быть название и описание';
    END IF;
    IF coalesce(v_item->>'category','') NOT IN ('small','call','quest','meeting') THEN
      RAISE EXCEPTION 'Недопустимая категория задания';
    END IF;
    IF jsonb_typeof(coalesce(v_item->'source_ids','[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'source_ids должен быть массивом';
    END IF;
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(coalesce(v_item->'source_ids','[]'::jsonb)) AS x(value)
      WHERE jsonb_typeof(x.value) <> 'string'
    ) THEN
      RAISE EXCEPTION 'Все source_ids должны быть строками';
    END IF;
    IF jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean' THEN
      RAISE EXCEPTION 'is_extra должен быть логическим значением';
    END IF;
    IF coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all') THEN
      RAISE EXCEPTION 'Недопустимое значение planning';
    END IF;
    IF coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Недопустимое значение budget';
    END IF;
  END LOOP;

  -- Source IDs provide a hard duplicate guard between imports. Semantic
  -- duplicate cleanup is performed before import during task review.
  SELECT array_agg(value) INTO v_ids
  FROM (
    SELECT jsonb_array_elements_text(coalesce(item.value->'source_ids','[]'::jsonb)) AS value
    FROM jsonb_array_elements(p_items) AS item(value)
  ) q;

  IF coalesce(cardinality(v_ids),0) <> (
    SELECT count(DISTINCT x) FROM unnest(coalesce(v_ids,ARRAY[]::text[])) x
  ) THEN
    RAISE EXCEPTION 'В этой загрузке повторяются source_ids';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM unnest(coalesce(v_ids,ARRAY[]::text[])) x
    JOIN public.advent_private_schedule ps ON x = ANY(ps.source_ids)
  ) THEN
    RAISE EXCEPTION 'Некоторые предложения уже использованы в предыдущей загрузке';
  END IF;

  UPDATE public.advent_settings
  SET start_date = v_start, end_date = v_end
  WHERE id = 1;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_date := v_first + v_inserted;
    INSERT INTO public.advent_private_schedule(calendar_date, task_payload, source_ids)
    VALUES (
      v_date,
      v_item || jsonb_build_object('date', v_date::text),
      ARRAY(SELECT jsonb_array_elements_text(coalesce(v_item->'source_ids','[]'::jsonb)))
    );
    v_inserted := v_inserted + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'imported', v_inserted,
    'opened', v_opened,
    'total_scheduled', v_existing + v_inserted,
    'total_unique', v_total + v_inserted,
    'remaining_slots', 24 - v_total - v_inserted,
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
  v_imported integer;
  v_opened integer;
  v_scheduled integer;
  v_total integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может смотреть статус расписания';
  END IF;
  SELECT count(*) INTO v_imported FROM public.advent_private_schedule;
  SELECT count(*) INTO v_opened FROM public.calendar_days;
  SELECT count(*) INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date);
  SELECT count(*) INTO v_total FROM (
    SELECT calendar_date FROM public.advent_private_schedule
    UNION
    SELECT calendar_date FROM public.calendar_days
  ) u;
  RETURN jsonb_build_object(
    'imported', v_imported,
    'opened', v_opened,
    'remaining_scheduled', v_scheduled,
    'remaining_dates', 24 - v_opened,
    'total_unique', v_total,
    'remaining_slots', greatest(0, 24 - v_total),
    'ready', v_total = 24
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_calendar_dates()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_start date;
  v_end date;
BEGIN
  IF auth.uid() IS NULL OR public.advent_my_participant_id() IS NULL THEN
    RAISE EXCEPTION 'Участница не авторизована';
  END IF;

  SELECT start_date INTO v_start FROM public.advent_settings WHERE id = 1;
  SELECT max(d) INTO v_end FROM (
    SELECT max(calendar_date) AS d FROM public.advent_private_schedule
    UNION ALL
    SELECT max(calendar_date) AS d FROM public.calendar_days
  ) q;

  IF v_start IS NULL OR v_end IS NULL OR v_end < v_start THEN
    RETURN '[]'::jsonb;
  END IF;

  RETURN (
    SELECT coalesce(jsonb_agg(to_jsonb(x.calendar_date::text) ORDER BY x.calendar_date), '[]'::jsonb)
    FROM (
      SELECT calendar_date FROM public.advent_private_schedule
      UNION
      SELECT calendar_date FROM public.calendar_days
    ) x
  );
END;
$$;

REVOKE ALL ON FUNCTION public.advent_calendar_dates() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_calendar_dates() TO authenticated;
REVOKE ALL ON FUNCTION public.advent_schedule_status() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_schedule_status() TO authenticated;


-- Export both opened history and unopened scheduled items so later batches can
-- be semantically deduplicated against everything already assigned.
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
  v_scheduled jsonb;
  v_remaining jsonb;
  v_used jsonb;
  v_counts jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может выгружать историю календаря';
  END IF;

  SELECT timezone, start_date, end_date INTO v_timezone, v_start, v_end
  FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL OR v_start IS NULL OR v_end IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;
  v_today := ((now() AT TIME ZONE v_timezone) - interval '2 hours')::date;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'date', cd.calendar_date,
    'opened_at', cd.opened_at,
    'title', coalesce(cd.original_title, t.title),
    'description', coalesce(cd.original_description, t.description),
    'category', t.category,
    'source_ids', to_jsonb(coalesce(ps.source_ids, ARRAY[]::text[]))
  ) ORDER BY cd.calendar_date), '[]'::jsonb)
  INTO v_opened
  FROM public.calendar_days cd
  LEFT JOIN public.tasks t ON t.id = cd.task_id
  LEFT JOIN public.advent_private_schedule ps ON ps.calendar_date = cd.calendar_date;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'date', ps.calendar_date,
    'title', ps.task_payload->>'title',
    'description', ps.task_payload->>'description',
    'category', ps.task_payload->>'category',
    'source_ids', to_jsonb(coalesce(ps.source_ids, ARRAY[]::text[]))
  ) ORDER BY ps.calendar_date), '[]'::jsonb)
  INTO v_scheduled
  FROM public.advent_private_schedule ps
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date
  );

  SELECT coalesce(jsonb_agg(to_jsonb(g.d::date::text) ORDER BY g.d), '[]'::jsonb)
  INTO v_remaining
  FROM generate_series(greatest(v_today, v_start)::timestamp, v_end::timestamp, interval '1 day') AS g(d)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = g.d::date
  );

  SELECT coalesce(jsonb_agg(DISTINCT source_id), '[]'::jsonb)
  INTO v_used
  FROM public.advent_private_schedule ps
  CROSS JOIN LATERAL unnest(ps.source_ids) AS u(source_id);

  SELECT jsonb_build_object(
    'small', count(*) FILTER (WHERE t.category = 'small'),
    'call', count(*) FILTER (WHERE t.category = 'call'),
    'quest', count(*) FILTER (WHERE t.category = 'quest'),
    'meeting', count(*) FILTER (WHERE t.category = 'meeting')
  ) INTO v_counts
  FROM public.calendar_days cd
  LEFT JOIN public.tasks t ON t.id = cd.task_id;

  RETURN jsonb_build_object(
    'version', 2,
    'calendar_year', extract(year FROM v_start)::integer,
    'timezone', v_timezone,
    'today', v_today,
    'generated_at', now(),
    'opened_days', v_opened,
    'scheduled_days', v_scheduled,
    'remaining_dates', v_remaining,
    'used_source_ids', v_used,
    'opened_category_counts', v_counts,
    'target_unique_tasks', 24
  );
END;
$$;

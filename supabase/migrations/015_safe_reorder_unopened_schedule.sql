-- 015: safely reorder only unopened scheduled tasks.
-- Opened calendar_days and all participant activity remain untouched.
CREATE OR REPLACE FUNCTION public.advent_reorder_unopened_schedule(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_timezone text;
  v_today date;
  v_count integer;
  v_opened_count integer;
  v_item jsonb;
  v_old_ids text[];
  v_new_ids text[];
  v_updated integer := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может менять порядок заданий';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('advent-schedule-global'));

  SELECT timezone INTO v_timezone
  FROM public.advent_settings WHERE id = 1;
  IF v_timezone IS NULL THEN
    RAISE EXCEPTION 'Настройки адвента не найдены';
  END IF;
  v_today := ((now() AT TIME ZONE v_timezone) - interval '2 hours')::date;

  IF jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'JSON должен содержать массив заданий';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.advent_private_schedule ps
  WHERE ps.calendar_date >= v_today
    AND NOT EXISTS (
      SELECT 1 FROM public.calendar_days cd
      WHERE cd.calendar_date = ps.calendar_date
    );

  SELECT count(*) INTO v_opened_count
  FROM public.calendar_days;

  IF v_count = 0 THEN
    RAISE EXCEPTION 'Нет неоткрытых заданий на сегодня или будущие даты';
  END IF;
  IF jsonb_array_length(p_items) <> v_count THEN
    RAISE EXCEPTION 'Нужно передать ровно % заданий — по одному на каждую неоткрытую дату', v_count;
  END IF;

  -- Validate every incoming task before making any change.
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    IF jsonb_typeof(v_item) <> 'object'
       OR coalesce(v_item->>'title','') = ''
       OR coalesce(v_item->>'description','') = '' THEN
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
    IF coalesce(v_item->>'planning','spontaneous') NOT IN ('spontaneous','plan_ahead','coordinate_all') THEN
      RAISE EXCEPTION 'Недопустимое значение planning';
    END IF;
    IF coalesce(v_item->>'budget','unknown') NOT IN ('free','under_500','over_500','unknown') THEN
      RAISE EXCEPTION 'Недопустимое значение budget';
    END IF;
    IF jsonb_typeof(coalesce(v_item->'is_extra','false'::jsonb)) <> 'boolean' THEN
      RAISE EXCEPTION 'is_extra должен быть логическим значением';
    END IF;
  END LOOP;

  -- Reordering is allowed only: the incoming source IDs must be exactly the
  -- same set as those already assigned to these unopened dates.
  SELECT array_agg(DISTINCT u.source_id ORDER BY u.source_id) INTO v_old_ids
  FROM public.advent_private_schedule ps
  CROSS JOIN LATERAL unnest(ps.source_ids) AS u(source_id)
  WHERE ps.calendar_date >= v_today
    AND NOT EXISTS (
      SELECT 1 FROM public.calendar_days cd
      WHERE cd.calendar_date = ps.calendar_date
    );

  SELECT array_agg(source_id ORDER BY source_id) INTO v_new_ids
  FROM (
    SELECT jsonb_array_elements_text(coalesce(item->'source_ids','[]'::jsonb)) AS source_id
    FROM jsonb_array_elements(p_items) AS item
  ) q;

  IF coalesce(cardinality(v_new_ids),0) <> (
    SELECT count(DISTINCT source_id)
    FROM (
      SELECT jsonb_array_elements_text(coalesce(item->'source_ids','[]'::jsonb)) AS source_id
      FROM jsonb_array_elements(p_items) AS item
    ) ids
  ) THEN
    RAISE EXCEPTION 'В JSON повторяются source_ids';
  END IF;

  IF coalesce(v_old_ids, ARRAY[]::text[]) IS DISTINCT FROM
     coalesce((SELECT array_agg(DISTINCT x ORDER BY x) FROM unnest(coalesce(v_new_ids, ARRAY[]::text[])) x), ARRAY[]::text[]) THEN
    RAISE EXCEPTION 'Набор source_ids не совпадает с уже назначенными заданиями. Перестановка не выполнена';
  END IF;

  WITH dates AS (
    SELECT ps.calendar_date,
           row_number() OVER (ORDER BY ps.calendar_date) AS ord
    FROM public.advent_private_schedule ps
    WHERE ps.calendar_date >= v_today
      AND NOT EXISTS (
        SELECT 1 FROM public.calendar_days cd
        WHERE cd.calendar_date = ps.calendar_date
      )
  ),
  incoming AS (
    SELECT value AS item, ord
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS x(value, ord)
  )
  UPDATE public.advent_private_schedule ps
  SET task_payload = incoming.item || jsonb_build_object('date', dates.calendar_date::text),
      source_ids = ARRAY(
        SELECT jsonb_array_elements_text(coalesce(incoming.item->'source_ids','[]'::jsonb))
      )
  FROM dates
  JOIN incoming USING (ord)
  WHERE ps.calendar_date = dates.calendar_date
    AND NOT EXISTS (
      SELECT 1 FROM public.calendar_days cd
      WHERE cd.calendar_date = ps.calendar_date
    );

  GET DIAGNOSTICS v_updated = ROW_COUNT;

  IF v_updated <> v_count THEN
    RAISE EXCEPTION 'Обновлено % из % заданий; транзакция отменена', v_updated, v_count;
  END IF;

  RETURN jsonb_build_object(
    'reordered', v_updated,
    'opened_days_preserved', v_opened_count,
    'first_date', (
      SELECT min(calendar_date) FROM public.advent_private_schedule ps
      WHERE ps.calendar_date >= v_today
        AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date)
    ),
    'last_date', (
      SELECT max(calendar_date) FROM public.advent_private_schedule ps
      WHERE ps.calendar_date >= v_today
        AND NOT EXISTS (SELECT 1 FROM public.calendar_days cd WHERE cd.calendar_date = ps.calendar_date)
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.advent_reorder_unopened_schedule(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_reorder_unopened_schedule(jsonb) TO authenticated;

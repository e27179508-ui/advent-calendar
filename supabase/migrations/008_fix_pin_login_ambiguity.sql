-- Fix PL/pgSQL ambiguity: display_name is also an OUT parameter
-- because advent_login_with_pin RETURNS TABLE(..., display_name, ...).

CREATE OR REPLACE FUNCTION public.advent_login_with_pin(p_display_name text, p_pin text)
RETURNS TABLE(participant_id uuid, display_name text, is_organizer boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_person public.participants%ROWTYPE;
  v_attempts integer;
  v_locked_until timestamptz;
  v_rows integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_pin IS NULL OR p_pin !~ '^[0-9]{4}$' THEN
    RAISE EXCEPTION 'Введите PIN из 4 цифры';
  END IF;

  SELECT p.* INTO v_person
  FROM public.participants AS p
  WHERE p.display_name = p_display_name
  FOR UPDATE;

  IF NOT FOUND OR v_person.pin_hash IS NULL THEN
    RAISE EXCEPTION 'Для этой участницы PIN ещё не настроен';
  END IF;

  SELECT a.failed_attempts, a.locked_until
  INTO v_attempts, v_locked_until
  FROM public.participant_pin_attempts AS a
  WHERE a.participant_id = v_person.id
  FOR UPDATE;

  IF v_locked_until IS NOT NULL AND v_locked_until > now() THEN
    RAISE EXCEPTION 'Слишком много попыток. Попробуйте позже';
  END IF;

  IF extensions.crypt(p_pin, v_person.pin_hash) <> v_person.pin_hash THEN
    INSERT INTO public.participant_pin_attempts(participant_id, failed_attempts, locked_until, updated_at)
    VALUES (v_person.id, 1, NULL, now())
    ON CONFLICT (participant_id) DO UPDATE
      SET failed_attempts = public.participant_pin_attempts.failed_attempts + 1,
          locked_until = CASE
            WHEN public.participant_pin_attempts.failed_attempts + 1 >= 5
            THEN now() + interval '15 minutes'
            ELSE NULL
          END,
          updated_at = now();
    RAISE EXCEPTION 'Неверный PIN';
  END IF;

  DELETE FROM public.participant_pin_attempts WHERE participant_id = v_person.id;
  DELETE FROM public.participant_sessions WHERE auth_user_id = auth.uid();

  UPDATE public.participant_sessions
  SET auth_user_id = auth.uid(), linked_at = now()
  WHERE participant_sessions.participant_id = v_person.id;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    INSERT INTO public.participant_sessions(auth_user_id, participant_id)
    VALUES (auth.uid(), v_person.id);
  END IF;

  RETURN QUERY SELECT v_person.id, v_person.display_name, v_person.is_organizer;
END;
$$;

REVOKE ALL ON FUNCTION public.advent_login_with_pin(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_login_with_pin(text, text) TO authenticated;

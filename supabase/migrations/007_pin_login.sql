-- PIN-based participant login. Run once in Supabase SQL Editor.
ALTER TABLE public.participants
  ADD COLUMN IF NOT EXISTS pin_hash text;

ALTER TABLE public.advent_settings
  ADD COLUMN IF NOT EXISTS pin_login_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS public.participant_pin_attempts (
  participant_id uuid PRIMARY KEY REFERENCES public.participants(id) ON DELETE CASCADE,
  failed_attempts integer NOT NULL DEFAULT 0,
  locked_until timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.participant_pin_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.participant_pin_attempts FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.advent_pin_login_enabled()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT coalesce((SELECT pin_login_enabled FROM public.advent_settings WHERE id = 1), false);
$$;

CREATE OR REPLACE FUNCTION public.advent_set_participant_pin(p_display_name text, p_pin text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
  v_count integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может задавать PIN-коды';
  END IF;
  IF p_pin IS NULL OR p_pin !~ '^[0-9]{4}$' THEN
    RAISE EXCEPTION 'PIN должен состоять ровно из 4 цифры';
  END IF;

  SELECT id INTO v_id
  FROM public.participants
  WHERE display_name = p_display_name
  FOR UPDATE;

  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Участница не найдена';
  END IF;

  UPDATE public.participants
  SET pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf', 10))
  WHERE id = v_id;

  DELETE FROM public.participant_pin_attempts WHERE participant_id = v_id;

  SELECT count(*) INTO v_count
  FROM public.participants
  WHERE pin_hash IS NOT NULL;

  IF v_count >= 3 THEN
    UPDATE public.advent_settings SET pin_login_enabled = true WHERE id = 1;
  END IF;
END;
$$;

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

  SELECT * INTO v_person
  FROM public.participants
  WHERE display_name = p_display_name
  FOR UPDATE;

  IF NOT FOUND OR v_person.pin_hash IS NULL THEN
    RAISE EXCEPTION 'Для этой участницы PIN ещё не настроен';
  END IF;

  SELECT failed_attempts, locked_until
  INTO v_attempts, v_locked_until
  FROM public.participant_pin_attempts
  WHERE participant_pin_attempts.participant_id = v_person.id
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

REVOKE ALL ON FUNCTION public.advent_pin_login_enabled() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_set_participant_pin(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_login_with_pin(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_pin_login_enabled() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_set_participant_pin(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_login_with_pin(text, text) TO authenticated;


-- Private, organizer-managed final album. The generated source file is exchanged
-- outside the app; only the organizer can publish the final HTML.
ALTER TABLE public.advent_settings
  ADD COLUMN IF NOT EXISTS album_published boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS album_html text;

CREATE OR REPLACE FUNCTION public.advent_get_album()
RETURNS TABLE(published boolean, html text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.participant_sessions WHERE auth_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  RETURN QUERY
    SELECT coalesce(s.album_published, false),
           CASE WHEN s.album_published OR public.advent_is_organizer()
                THEN s.album_html ELSE NULL END
    FROM public.advent_settings s WHERE s.id = 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.advent_publish_album(p_html text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.advent_is_organizer() THEN
    RAISE EXCEPTION 'Только организатор может публиковать альбом';
  END IF;
  IF p_html IS NULL OR length(p_html) < 40 OR length(p_html) > 2000000
     OR p_html !~* '<html[ >]' THEN
    RAISE EXCEPTION 'Нужен полный HTML-документ размером до 2 МБ';
  END IF;
  UPDATE public.advent_settings
  SET album_html = p_html, album_published = true
  WHERE id = 1;
END;
$$;

REVOKE ALL ON FUNCTION public.advent_get_album() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advent_publish_album(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.advent_get_album() TO authenticated;
GRANT EXECUTE ON FUNCTION public.advent_publish_album(text) TO authenticated;

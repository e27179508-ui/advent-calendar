-- 014: allow the rolling calendar to grow from 1 to 24 scheduled days.
ALTER TABLE public.advent_settings
  DROP CONSTRAINT IF EXISTS advent_settings_check;

ALTER TABLE public.advent_settings
  ADD CONSTRAINT advent_settings_check
  CHECK (
    end_date >= start_date
    AND (end_date - start_date) BETWEEN 0 AND 23
  );

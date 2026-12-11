-- ============================================================
-- Migration 029: Timeline sourcing
-- ============================================================
-- Step 1 of the day-by-day location timeline. Lets any dated fact
-- land on the timeline with a source and a grade, whether the source
-- is an EFTA document or something outside the corpus.
--
--   1. external_sources  -> usable as a general citation record
--                           (archive copy, screenshot, grade, more types)
--   2. entity_sightings  -> external source link, source grade,
--                           date precision/ranges, free-text place,
--                           evidence image, publish gate, more types
--   3. entities          -> birth/death dates with precision
--
-- Additive only: no column is dropped or retyped and no row is rewritten
-- beyond column defaults. Safe to run more than once.
-- Nothing here is exposed publicly: entity_sightings and external_sources
-- stay authenticated-only under their existing RLS policies.
-- Rollback statements are at the bottom of this file.

BEGIN;

-- ============================================================
-- 1. external_sources
-- ============================================================

ALTER TABLE external_sources ADD COLUMN IF NOT EXISTS archive_url TEXT;        -- Wayback / archive.today copy
ALTER TABLE external_sources ADD COLUMN IF NOT EXISTS screenshot_r2_key TEXT;  -- R2 key of a capture of the source
ALTER TABLE external_sources ADD COLUMN IF NOT EXISTS author TEXT;
ALTER TABLE external_sources ADD COLUMN IF NOT EXISTS source_grade TEXT NOT NULL DEFAULT 'unverified';

-- Source grade, shared vocabulary with entity_sightings.source_grade:
--   document   = primary record (EFTA corpus, court filing, flight log, FOIA release)
--   reporting  = published by an outlet with editorial standards
--   unverified = social post, forum thread, independent researcher claim
ALTER TABLE external_sources DROP CONSTRAINT IF EXISTS external_sources_source_grade_check;
ALTER TABLE external_sources ADD CONSTRAINT external_sources_source_grade_check
  CHECK (source_grade IN ('document', 'reporting', 'unverified'));

-- Backfill grade for rows that predate the column, from their type.
UPDATE external_sources
   SET source_grade = CASE
         WHEN source_type IN ('court_record', 'flight_log', 'public_record', 'financial_disclosure') THEN 'document'
         WHEN source_type = 'news_article' THEN 'reporting'
         ELSE 'unverified'
       END
 WHERE source_grade = 'unverified'
   AND source_type IN ('court_record', 'flight_log', 'public_record', 'financial_disclosure', 'news_article');

ALTER TABLE external_sources DROP CONSTRAINT IF EXISTS external_sources_source_type_check;
ALTER TABLE external_sources ADD CONSTRAINT external_sources_source_type_check CHECK (
  source_type IN (
    'wikipedia', 'news_article', 'court_record', 'flight_log',
    'public_record', 'financial_disclosure',
    -- added in 029
    'foia_release', 'government_release', 'book', 'tv_broadcast', 'video',
    'photo_archive', 'social_media', 'independent_research', 'other'
  )
);

-- A source can back facts about many people, so look it up by URL too.
CREATE INDEX IF NOT EXISTS idx_external_sources_url ON external_sources(source_url);

-- ============================================================
-- 2. entity_sightings
-- ============================================================

ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS external_source_id UUID REFERENCES external_sources(id) ON DELETE SET NULL;
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS source_grade TEXT NOT NULL DEFAULT 'document';
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS date_end DATE;                         -- for stays and ranges
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS date_precision TEXT NOT NULL DEFAULT 'day';
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS location_text TEXT;                    -- place as the source states it, when no locations row fits yet
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS page_number INTEGER;                   -- page of document_id carrying the fact
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS image_id UUID REFERENCES document_images(id) ON DELETE SET NULL; -- picture of the evidence
ALTER TABLE entity_sightings ADD COLUMN IF NOT EXISTS is_published BOOLEAN NOT NULL DEFAULT false; -- private first: nothing public until reviewed

ALTER TABLE entity_sightings DROP CONSTRAINT IF EXISTS entity_sightings_source_grade_check;
ALTER TABLE entity_sightings ADD CONSTRAINT entity_sightings_source_grade_check
  CHECK (source_grade IN ('document', 'reporting', 'unverified'));

-- Same vocabulary as events.date_precision. For 'month'/'year' store the
-- first day of the period in `date`; the UI must not render it as day-exact.
ALTER TABLE entity_sightings DROP CONSTRAINT IF EXISTS entity_sightings_date_precision_check;
ALTER TABLE entity_sightings ADD CONSTRAINT entity_sightings_date_precision_check
  CHECK (date_precision IN ('day', 'month', 'year', 'approximate'));

ALTER TABLE entity_sightings DROP CONSTRAINT IF EXISTS entity_sightings_date_range_check;
ALTER TABLE entity_sightings ADD CONSTRAINT entity_sightings_date_range_check
  CHECK (date_end IS NULL OR date_end >= date);

-- Every fact needs a source. NOT VALID: rows that already exist without one
-- are left alone, but every new row (and any later update to an old row)
-- must cite an EFTA document or an external source.
ALTER TABLE entity_sightings DROP CONSTRAINT IF EXISTS entity_sightings_has_source_check;
ALTER TABLE entity_sightings ADD CONSTRAINT entity_sightings_has_source_check
  CHECK (document_id IS NOT NULL OR external_source_id IS NOT NULL) NOT VALID;

ALTER TABLE entity_sightings DROP CONSTRAINT IF EXISTS entity_sightings_sighting_type_check;
ALTER TABLE entity_sightings ADD CONSTRAINT entity_sightings_sighting_type_check CHECK (
  sighting_type IN (
    'flight_departure', 'flight_arrival', 'present_at', 'email_sent_from',
    'court_appearance', 'photo_at', 'financial_transaction', 'phone_call',
    'text_message', 'witness_testimony', 'document_reference', 'residence',
    -- added in 029
    'planned_travel',      -- stated intent to be somewhere; NOT proof of presence
    'meeting',
    'event_attendance',    -- gala, party, conference, funeral
    'public_appearance',   -- speech, broadcast, filming, performance
    'media_sighting'       -- press or paparazzi report placing them somewhere
  )
);

CREATE INDEX IF NOT EXISTS idx_sightings_external_source ON entity_sightings(external_source_id);
CREATE INDEX IF NOT EXISTS idx_sightings_date_location ON entity_sightings(date, location_id); -- day view + co-location

-- ============================================================
-- 3. entities: birth and death
-- ============================================================

ALTER TABLE entities ADD COLUMN IF NOT EXISTS birth_date DATE;
ALTER TABLE entities ADD COLUMN IF NOT EXISTS birth_date_precision TEXT;
ALTER TABLE entities ADD COLUMN IF NOT EXISTS birth_place TEXT;
ALTER TABLE entities ADD COLUMN IF NOT EXISTS death_date DATE;
ALTER TABLE entities ADD COLUMN IF NOT EXISTS death_date_precision TEXT;

ALTER TABLE entities DROP CONSTRAINT IF EXISTS entities_birth_date_precision_check;
ALTER TABLE entities ADD CONSTRAINT entities_birth_date_precision_check
  CHECK (birth_date_precision IS NULL OR birth_date_precision IN ('day', 'month', 'year', 'approximate'));

ALTER TABLE entities DROP CONSTRAINT IF EXISTS entities_death_date_precision_check;
ALTER TABLE entities ADD CONSTRAINT entities_death_date_precision_check
  CHECK (death_date_precision IS NULL OR death_date_precision IN ('day', 'month', 'year', 'approximate'));

ALTER TABLE entities DROP CONSTRAINT IF EXISTS entities_life_dates_check;
ALTER TABLE entities ADD CONSTRAINT entities_life_dates_check
  CHECK (birth_date IS NULL OR death_date IS NULL OR death_date >= birth_date);

-- The timeline's earliest navigable day is min(birth_date).
CREATE INDEX IF NOT EXISTS idx_entities_birth_date ON entities(birth_date) WHERE birth_date IS NOT NULL;

COMMIT;

-- ============================================================
-- ROLLBACK (run manually if needed; loses data in the new columns)
-- ============================================================
-- BEGIN;
-- DROP INDEX IF EXISTS idx_entities_birth_date, idx_sightings_date_location,
--   idx_sightings_external_source, idx_external_sources_url;
-- ALTER TABLE entities
--   DROP CONSTRAINT IF EXISTS entities_life_dates_check,
--   DROP COLUMN IF EXISTS birth_date, DROP COLUMN IF EXISTS birth_date_precision,
--   DROP COLUMN IF EXISTS birth_place, DROP COLUMN IF EXISTS death_date,
--   DROP COLUMN IF EXISTS death_date_precision;
-- ALTER TABLE entity_sightings
--   DROP CONSTRAINT IF EXISTS entity_sightings_has_source_check,
--   DROP CONSTRAINT IF EXISTS entity_sightings_date_range_check,
--   DROP COLUMN IF EXISTS external_source_id, DROP COLUMN IF EXISTS source_grade,
--   DROP COLUMN IF EXISTS date_end, DROP COLUMN IF EXISTS date_precision,
--   DROP COLUMN IF EXISTS location_text, DROP COLUMN IF EXISTS page_number,
--   DROP COLUMN IF EXISTS image_id, DROP COLUMN IF EXISTS is_published;
-- ALTER TABLE external_sources
--   DROP COLUMN IF EXISTS archive_url, DROP COLUMN IF EXISTS screenshot_r2_key,
--   DROP COLUMN IF EXISTS author, DROP COLUMN IF EXISTS source_grade;
-- -- The widened sighting_type / source_type CHECKs can stay; narrowing them
-- -- back fails if any row already uses a new value.
-- COMMIT;

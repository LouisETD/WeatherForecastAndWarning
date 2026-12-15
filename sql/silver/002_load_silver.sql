-- Silver (Clean) load procedures, Bronze -> Silver. Needs SQL Server 2017+ (STRING_AGG, TRIM).
-- One procedure per entity: silver.load_<sourcesystem>_<entity>. Each runs in its own transaction.
-- Load method (README "Medallion layer rules"):
--   incremental:         load_bmkg_cuaca, load_bmkg_peringatan_dini, load_bmkg_peringatan_dini_area
--                        (only Bronze files whose dwh_source_file is not in Silver yet)
--   truncate and insert: load_kaggle_wilayah, load_manual_route_point, load_manual_decision_rule
-- Order matters: wilayah first (route point checks it), alert before alert area.
-- Run 001_create_silver.sql first. Safe to re-run: nothing is loaded twice.

USE WeatherProject;
GO

------------------------------------------------------------------
-- kaggle_wilayah: latest Landing file wins per code
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_kaggle_wilayah
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    TRUNCATE TABLE silver.kaggle_wilayah;

    INSERT INTO silver.kaggle_wilayah (wilayah_code, wilayah_name, wilayah_level, province_code, city_code, district_code, dwh_source_file)
    SELECT wilayah_code,
           wilayah_name,
           CASE LEN(wilayah_code) WHEN 2 THEN 'province' WHEN 5 THEN 'city' WHEN 8 THEN 'district' ELSE 'village' END,
           LEFT(wilayah_code, 2),
           CASE WHEN LEN(wilayah_code) >= 5 THEN LEFT(wilayah_code, 5) END,
           CASE WHEN LEN(wilayah_code) >= 8 THEN LEFT(wilayah_code, 8) END,
           dwh_source_file
    FROM (
        SELECT TRIM(kode) AS wilayah_code, TRIM(nama) AS wilayah_name, dwh_source_file,
               ROW_NUMBER() OVER (PARTITION BY TRIM(kode) ORDER BY file_at DESC, kaggle_wilayah_key DESC) AS rn
        FROM bronze.kaggle_wilayah
    ) w
    WHERE rn = 1
      AND LEN(wilayah_code) IN (2, 5, 8, 13)
      AND wilayah_name <> '';

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- manual_route_point: latest batch only. Bad values fail the load on purpose
-- (seq not numeric, role not allowed, adm4 unknown) because the CSV is edited by hand.
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_manual_route_point
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    TRUNCATE TABLE silver.manual_route_point;

    INSERT INTO silver.manual_route_point (point_seq, point_role, point_name, adm4_code, village_name, district_name, city_name,
                                           batch_id, dwh_source_file)
    SELECT TRY_CAST(TRIM(seq) AS INT), LOWER(TRIM(role)), TRIM(name), TRIM(adm4),
           TRIM(kelurahan), TRIM(kecamatan), TRIM(kota), batch_id, dwh_source_file
    FROM bronze.manual_route_point
    WHERE batch_id = (SELECT TOP 1 batch_id FROM bronze.manual_route_point ORDER BY manual_route_point_key DESC);

    IF NOT EXISTS (SELECT 1 FROM silver.manual_route_point)
        THROW 50001, 'silver.manual_route_point is empty: no route config in Bronze.', 1;

    IF EXISTS (SELECT 1 FROM silver.manual_route_point r
               WHERE NOT EXISTS (SELECT 1 FROM silver.kaggle_wilayah w WHERE w.wilayah_code = r.adm4_code))
        THROW 50002, 'A route point adm4_code is not in silver.kaggle_wilayah. Check config/route_point.csv (and run silver.load_kaggle_wilayah first).', 1;

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- manual_decision_rule: latest batch only; decision text conformed to MOTOR / MOTOR_RAINCOAT / CAR
-- (anything else fails the CHECK on purpose)
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_manual_decision_rule
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    TRUNCATE TABLE silver.manual_decision_rule;

    INSERT INTO silver.manual_decision_rule (rule_id, rule_condition, threshold, recommendation, note, batch_id, dwh_source_file)
    SELECT TRY_CAST(TRIM(rule_id) AS INT), LOWER(TRIM(condition)), TRY_CAST(TRIM(threshold) AS DECIMAL(9,2)),
           CASE UPPER(TRIM(decision))
                WHEN 'MOTOR + JAS HUJAN' THEN 'MOTOR_RAINCOAT'
                WHEN 'MOBIL'             THEN 'CAR'
                ELSE UPPER(TRIM(decision))
           END,
           TRIM(note), batch_id, dwh_source_file
    FROM bronze.manual_decision_rule
    WHERE batch_id = (SELECT TOP 1 batch_id FROM bronze.manual_decision_rule ORDER BY manual_decision_rule_key DESC);

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- bmkg_cuaca (incremental): flatten data -> days -> 3-hour slots, cast types, UTC -> WIB.
-- Dedup: one row per (adm4_code, forecast_at, analysis_date), newest pull wins.
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_bmkg_cuaca
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    ;WITH slot AS (
        SELECT b.adm4 AS adm4_code, b.file_at, b.bmkg_cuaca_key, b.dwh_source_file,
               JSON_VALUE(b.raw_payload, '$.lokasi.lat') AS lat,
               JSON_VALUE(b.raw_payload, '$.lokasi.lon') AS lon,
               s.*
        FROM bronze.bmkg_cuaca b
        CROSS APPLY OPENJSON(b.raw_payload, '$.data') d
        CROSS APPLY OPENJSON(d.value, '$.cuaca') dy
        CROSS APPLY OPENJSON(dy.value) sl
        CROSS APPLY OPENJSON(sl.value) WITH (
            utc_datetime    NVARCHAR(30)  '$.utc_datetime',
            analysis_date   NVARCHAR(30)  '$.analysis_date',
            t               NVARCHAR(20)  '$.t',
            tcc             NVARCHAR(20)  '$.tcc',
            tp              NVARCHAR(20)  '$.tp',
            weather         NVARCHAR(20)  '$.weather',
            weather_desc    NVARCHAR(100) '$.weather_desc',
            weather_desc_en NVARCHAR(100) '$.weather_desc_en',
            wd_deg          NVARCHAR(20)  '$.wd_deg',
            wd              NVARCHAR(10)  '$.wd',
            ws              NVARCHAR(20)  '$.ws',
            hu              NVARCHAR(20)  '$.hu',
            vs              NVARCHAR(20)  '$.vs',
            vs_text         NVARCHAR(50)  '$.vs_text'
        ) s
        WHERE b.dwh_source_file NOT IN (SELECT dwh_source_file FROM silver.bmkg_cuaca)
          AND b.adm4 LIKE '[0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9][0-9][0-9]'
    ),
    typed AS (
        SELECT adm4_code, file_at, bmkg_cuaca_key, dwh_source_file,
               TRY_CONVERT(DATETIME2(0), utc_datetime, 120)  AS forecast_at,
               TRY_CONVERT(DATETIME2(0), analysis_date, 126) AS analysis_date,
               TRY_CAST(lat AS DECIMAL(9,6))                 AS latitude,
               TRY_CAST(lon AS DECIMAL(9,6))                 AS longitude,
               TRY_CAST(t AS DECIMAL(5,1))                   AS temperature_c,
               TRY_CAST(tcc AS DECIMAL(5,1))                 AS cloud_cover_pct,
               TRY_CAST(tp AS DECIMAL(6,2))                  AS precipitation_mm,
               TRY_CAST(weather AS INT)                      AS weather_code,
               weather_desc, weather_desc_en,
               TRY_CAST(wd_deg AS DECIMAL(5,1))              AS wind_dir_deg,
               wd,
               TRY_CAST(ws AS DECIMAL(6,2))                  AS wind_speed_kmh,
               TRY_CAST(hu AS DECIMAL(5,1))                  AS humidity_pct,
               TRY_CAST(vs AS INT)                           AS visibility,
               vs_text
        FROM slot
    ),
    ranked AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY adm4_code, forecast_at, analysis_date
                                     ORDER BY file_at DESC, bmkg_cuaca_key DESC) AS rn
        FROM typed
        WHERE forecast_at IS NOT NULL AND analysis_date IS NOT NULL
    )
    INSERT INTO silver.bmkg_cuaca (adm4_code, forecast_at, analysis_date, forecast_at_wib, latitude, longitude,
                                   temperature_c, cloud_cover_pct, precipitation_mm, weather_code, weather_desc, weather_desc_en,
                                   wind_dir_deg, wind_dir, wind_speed_kmh, humidity_pct, visibility, visibility_text, dwh_source_file)
    SELECT r.adm4_code, r.forecast_at, r.analysis_date, DATEADD(HOUR, 7, r.forecast_at),
           CASE WHEN r.latitude  BETWEEN -90  AND 90  THEN r.latitude  END,
           CASE WHEN r.longitude BETWEEN -180 AND 180 THEN r.longitude END,
           CASE WHEN r.temperature_c  BETWEEN -10 AND 50  THEN r.temperature_c  END,
           CASE WHEN r.cloud_cover_pct BETWEEN 0 AND 100  THEN r.cloud_cover_pct END,
           CASE WHEN r.precipitation_mm >= 0              THEN r.precipitation_mm END,
           r.weather_code, r.weather_desc, r.weather_desc_en,
           CASE WHEN r.wind_dir_deg BETWEEN 0 AND 360     THEN r.wind_dir_deg END,
           r.wd,
           CASE WHEN r.wind_speed_kmh BETWEEN 0 AND 200   THEN r.wind_speed_kmh END,
           CASE WHEN r.humidity_pct BETWEEN 0 AND 100     THEN r.humidity_pct END,
           r.visibility, r.vs_text, r.dwh_source_file
    FROM ranked r
    WHERE r.rn = 1
      AND NOT EXISTS (SELECT 1 FROM silver.bmkg_cuaca s
                      WHERE s.adm4_code = r.adm4_code AND s.forecast_at = r.forecast_at AND s.analysis_date = r.analysis_date);

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- bmkg_peringatan_dini (incremental): parse CAP XML. The <?xml ... encoding?> prolog is cut off first,
-- otherwise NVARCHAR -> XML fails on the UTF-8 declaration. Same alert_id already in Silver = skip.
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_bmkg_peringatan_dini
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    ;WITH XMLNAMESPACES (DEFAULT 'urn:oasis:names:tc:emergency:cap:1.2'),
    cap AS (
        SELECT x.doc, p.cap_id, p.dwh_source_file, p.file_at, p.bmkg_peringatan_dini_key,
               x.doc.value('(/alert/identifier)[1]', 'VARCHAR(100)') AS alert_id
        FROM bronze.bmkg_peringatan_dini p
        CROSS APPLY (SELECT CAST(SUBSTRING(p.raw_payload, CHARINDEX('<alert', p.raw_payload),
                                           DATALENGTH(p.raw_payload) / 2) AS XML) AS doc) x
        WHERE p.doc_type = 'cap'
          AND p.dwh_source_file NOT IN (SELECT dwh_source_file FROM silver.bmkg_peringatan_dini)
    ),
    ranked AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY alert_id ORDER BY file_at DESC, bmkg_peringatan_dini_key DESC) AS rn
        FROM cap
        WHERE alert_id IS NOT NULL
    )
    INSERT INTO silver.bmkg_peringatan_dini (alert_id, cap_id, alert_status, message_type, event_name, event_code, urgency, severity, certainty,
                                             headline, alert_description, area_description,
                                             sent_at, sent_at_wib, effective_at, effective_at_wib, expires_at, expires_at_wib, dwh_source_file)
    SELECT r.alert_id, r.cap_id,
           r.doc.value('(/alert/status)[1]', 'VARCHAR(20)'),
           r.doc.value('(/alert/msgType)[1]', 'VARCHAR(20)'),
           r.doc.value('(/alert/info/event)[1]', 'NVARCHAR(200)'),
           r.doc.value('(/alert/info/eventCode/value)[1]', 'VARCHAR(50)'),
           r.doc.value('(/alert/info/urgency)[1]', 'VARCHAR(20)'),
           r.doc.value('(/alert/info/severity)[1]', 'VARCHAR(20)'),
           r.doc.value('(/alert/info/certainty)[1]', 'VARCHAR(20)'),
           r.doc.value('(/alert/info/headline)[1]', 'NVARCHAR(500)'),
           r.doc.value('(/alert/info/description)[1]', 'NVARCHAR(MAX)'),
           r.doc.value('(/alert/info/area/areaDesc)[1]', 'NVARCHAR(200)'),
           CAST(SWITCHOFFSET(t.sent_ts, '+00:00') AS DATETIME2(0)),      CAST(SWITCHOFFSET(t.sent_ts, '+07:00') AS DATETIME2(0)),
           CAST(SWITCHOFFSET(t.effective_ts, '+00:00') AS DATETIME2(0)), CAST(SWITCHOFFSET(t.effective_ts, '+07:00') AS DATETIME2(0)),
           CAST(SWITCHOFFSET(t.expires_ts, '+00:00') AS DATETIME2(0)),   CAST(SWITCHOFFSET(t.expires_ts, '+07:00') AS DATETIME2(0)),
           r.dwh_source_file
    FROM ranked r
    CROSS APPLY (SELECT TRY_CONVERT(DATETIMEOFFSET, r.doc.value('(/alert/sent)[1]', 'VARCHAR(40)'))            AS sent_ts,
                        TRY_CONVERT(DATETIMEOFFSET, r.doc.value('(/alert/info/effective)[1]', 'VARCHAR(40)')) AS effective_ts,
                        TRY_CONVERT(DATETIMEOFFSET, r.doc.value('(/alert/info/expires)[1]', 'VARCHAR(40)'))   AS expires_ts) t
    WHERE r.rn = 1
      AND NOT EXISTS (SELECT 1 FROM silver.bmkg_peringatan_dini s WHERE s.alert_id = r.alert_id);

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- bmkg_peringatan_dini_area (incremental, child): alerts in Silver that have no polygons yet.
-- CAP polygon "lat,lon lat,lon ..." -> WKT "lon lat, lon lat" -> geography.
-- OPENJSON gives the point order; MakeValid repairs self-touching rings; ReorientObject fixes rings written
-- clockwise (geography would read them as "the whole earth minus the area").
------------------------------------------------------------------
CREATE OR ALTER PROCEDURE silver.load_bmkg_peringatan_dini_area
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    CREATE TABLE #poly (alert_id VARCHAR(100) NOT NULL, polygon_no INT NOT NULL, dwh_source_file VARCHAR(260) NOT NULL, js NVARCHAR(MAX) NOT NULL);

    ;WITH XMLNAMESPACES (DEFAULT 'urn:oasis:names:tc:emergency:cap:1.2')
    INSERT INTO #poly (alert_id, polygon_no, dwh_source_file, js)
    SELECT h.alert_id,
           ROW_NUMBER() OVER (PARTITION BY h.alert_id ORDER BY (SELECT NULL)),
           h.dwh_source_file,
           '[[' + REPLACE(REPLACE(REPLACE(TRIM(REPLACE(REPLACE(REPLACE(
                    n.value('.', 'NVARCHAR(MAX)'), CHAR(13), ' '), CHAR(10), ' '), CHAR(9), ' ')),
                  '  ', ' '), '  ', ' '), ' ', '],[') + ']]'
    FROM silver.bmkg_peringatan_dini h
    JOIN bronze.bmkg_peringatan_dini p ON p.dwh_source_file = h.dwh_source_file
    CROSS APPLY (SELECT CAST(SUBSTRING(p.raw_payload, CHARINDEX('<alert', p.raw_payload),
                                       DATALENGTH(p.raw_payload) / 2) AS XML) AS doc) x
    CROSS APPLY x.doc.nodes('/alert/info/area/polygon') t(n)
    WHERE NOT EXISTS (SELECT 1 FROM silver.bmkg_peringatan_dini_area a WHERE a.alert_id = h.alert_id);

    INSERT INTO silver.bmkg_peringatan_dini_area (alert_id, polygon_no, polygon_geo, dwh_source_file)
    SELECT p.alert_id, p.polygon_no,
           CASE WHEN g.geo.STArea() > 2.55E14 THEN g.geo.ReorientObject() ELSE g.geo END,
           p.dwh_source_file
    FROM #poly p
    CROSS APPLY (
        SELECT 'POLYGON((' + STRING_AGG(JSON_VALUE(pt.value, '$[1]') + ' ' + JSON_VALUE(pt.value, '$[0]'), ',')
                             WITHIN GROUP (ORDER BY CAST(pt.[key] AS INT)) + '))' AS wkt
        FROM OPENJSON(p.js) pt
    ) w
    CROSS APPLY (
        SELECT geography::STGeomFromText(geometry::STGeomFromText(w.wkt, 4326).MakeValid().STAsText(), 4326) AS geo
    ) g;

    DROP TABLE #poly;

    COMMIT TRANSACTION;
END;
GO

------------------------------------------------------------------
-- Run all, in dependency order
------------------------------------------------------------------
EXEC silver.load_kaggle_wilayah;
EXEC silver.load_manual_route_point;
EXEC silver.load_manual_decision_rule;
EXEC silver.load_bmkg_cuaca;
EXEC silver.load_bmkg_peringatan_dini;
EXEC silver.load_bmkg_peringatan_dini_area;
GO

SELECT 'kaggle_wilayah' AS silver_table, COUNT(*) AS row_count FROM silver.kaggle_wilayah
UNION ALL SELECT 'manual_route_point',          COUNT(*) FROM silver.manual_route_point
UNION ALL SELECT 'manual_decision_rule',        COUNT(*) FROM silver.manual_decision_rule
UNION ALL SELECT 'bmkg_cuaca',                  COUNT(*) FROM silver.bmkg_cuaca
UNION ALL SELECT 'bmkg_peringatan_dini',        COUNT(*) FROM silver.bmkg_peringatan_dini
UNION ALL SELECT 'bmkg_peringatan_dini_area',   COUNT(*) FROM silver.bmkg_peringatan_dini_area;
GO

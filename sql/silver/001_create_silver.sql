-- Silver (Clean) layer, SQL Server. Naming and load rules: see README "Naming convention" and "Medallion layer rules".
-- Same table names as Bronze, child table with suffix. Tables, flat, typed, deduplicated.
-- Times: <event>_at = UTC as received, <event>_at_wib = UTC + 7h (Asia/Jakarta, no DST).
-- Idempotent: safe to re-run. Run before 002_load_silver.sql.

USE WeatherProject;
GO

IF SCHEMA_ID('silver') IS NULL EXEC('CREATE SCHEMA silver');
GO

-- Wilayah reference (Kepmendagri 2022). Truncate and insert. Level comes from the code length:
-- 2 province, 5 city, 8 district, 13 village (village code = BMKG adm4_code).
IF OBJECT_ID('silver.kaggle_wilayah') IS NULL
CREATE TABLE silver.kaggle_wilayah (
    wilayah_code     VARCHAR(20)   NOT NULL CONSTRAINT pk_silver_kaggle_wilayah PRIMARY KEY,
    wilayah_name     NVARCHAR(200) NOT NULL,
    wilayah_level    VARCHAR(10)   NOT NULL CONSTRAINT ck_silver_kaggle_wilayah_level CHECK (wilayah_level IN ('province','city','district','village')),
    province_code    VARCHAR(2)    NOT NULL,
    city_code        VARCHAR(5)    NULL,
    district_code    VARCHAR(8)    NULL,
    dwh_source_file  VARCHAR(260)  NOT NULL,
    dwh_loaded_at    DATETIME2(0)  NOT NULL CONSTRAINT df_silver_kaggle_wilayah_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Route points: rows of the latest config batch. Truncate and insert.
IF OBJECT_ID('silver.manual_route_point') IS NULL
CREATE TABLE silver.manual_route_point (
    point_seq        INT           NOT NULL CONSTRAINT pk_silver_manual_route_point PRIMARY KEY,
    point_role       VARCHAR(20)   NOT NULL CONSTRAINT ck_silver_manual_route_point_role CHECK (point_role IN ('origin','via','destination')),
    point_name       NVARCHAR(200) NOT NULL,
    adm4_code        VARCHAR(20)   NOT NULL,
    village_name     NVARCHAR(200) NULL,
    district_name    NVARCHAR(200) NULL,
    city_name        NVARCHAR(200) NULL,
    batch_id         UNIQUEIDENTIFIER NOT NULL,
    dwh_source_file  VARCHAR(260)  NOT NULL,
    dwh_loaded_at    DATETIME2(0)  NOT NULL CONSTRAINT df_silver_manual_route_point_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Decision rules: rows of the latest config batch. Truncate and insert.
-- recommendation is conformed to MOTOR / MOTOR_RAINCOAT / CAR.
IF OBJECT_ID('silver.manual_decision_rule') IS NULL
CREATE TABLE silver.manual_decision_rule (
    rule_id          INT           NOT NULL CONSTRAINT pk_silver_manual_decision_rule PRIMARY KEY,
    rule_condition   VARCHAR(50)   NOT NULL,
    threshold        DECIMAL(9,2)  NOT NULL,
    recommendation   VARCHAR(20)   NOT NULL CONSTRAINT ck_silver_manual_decision_rule_reco CHECK (recommendation IN ('MOTOR','MOTOR_RAINCOAT','CAR')),
    note             NVARCHAR(500) NULL,
    batch_id         UNIQUEIDENTIFIER NOT NULL,
    dwh_source_file  VARCHAR(260)  NOT NULL,
    dwh_loaded_at    DATETIME2(0)  NOT NULL CONSTRAINT df_silver_manual_decision_rule_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Forecast, incremental: one row per village per 3-hour slot per analysis_date.
-- Every analysis_date is kept (revision history); Gold picks the latest.
IF OBJECT_ID('silver.bmkg_cuaca') IS NULL
CREATE TABLE silver.bmkg_cuaca (
    adm4_code        VARCHAR(20)   NOT NULL,
    forecast_at      DATETIME2(0)  NOT NULL,
    analysis_date    DATETIME2(0)  NOT NULL,   -- BMKG model run, as published
    forecast_at_wib  DATETIME2(0)  NOT NULL,
    latitude         DECIMAL(9,6)  NULL,
    longitude        DECIMAL(9,6)  NULL,
    temperature_c    DECIMAL(5,1)  NULL,
    cloud_cover_pct  DECIMAL(5,1)  NULL,
    precipitation_mm DECIMAL(6,2)  NULL,       -- BMKG "tp", mm per 3 hours
    weather_code     INT           NULL,
    weather_desc     NVARCHAR(100) NULL,
    weather_desc_en  NVARCHAR(100) NULL,
    wind_dir_deg     DECIMAL(5,1)  NULL,
    wind_dir         VARCHAR(5)    NULL,
    wind_speed_kmh   DECIMAL(6,2)  NULL,       -- BMKG "ws"; unit km/h assumed, verify against BMKG docs
    humidity_pct     DECIMAL(5,1)  NULL,
    visibility       INT           NULL,       -- BMKG "vs", often null
    visibility_text  NVARCHAR(50)  NULL,
    dwh_source_file  VARCHAR(260)  NOT NULL,
    dwh_loaded_at    DATETIME2(0)  NOT NULL CONSTRAINT df_silver_bmkg_cuaca_loaded DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_silver_bmkg_cuaca PRIMARY KEY (adm4_code, forecast_at, analysis_date)
);
GO

-- Early warning, incremental: one row per CAP alert. Same alert_id = same content (BMKG issues a new id per update).
IF OBJECT_ID('silver.bmkg_peringatan_dini') IS NULL
CREATE TABLE silver.bmkg_peringatan_dini (
    alert_id             VARCHAR(100)  NOT NULL CONSTRAINT pk_silver_bmkg_peringatan_dini PRIMARY KEY,
    cap_id               VARCHAR(50)   NULL,   -- e.g. CJK20261215003
    alert_status         VARCHAR(20)   NULL,
    message_type         VARCHAR(20)   NULL,
    event_name           NVARCHAR(200) NULL,
    event_code           VARCHAR(50)   NULL,
    urgency              VARCHAR(20)   NULL,
    severity             VARCHAR(20)   NULL,
    certainty            VARCHAR(20)   NULL,
    headline             NVARCHAR(500) NULL,
    alert_description    NVARCHAR(MAX) NULL,
    area_description     NVARCHAR(200) NULL,
    sent_at              DATETIME2(0)  NULL,
    sent_at_wib          DATETIME2(0)  NULL,
    effective_at         DATETIME2(0)  NULL,
    effective_at_wib     DATETIME2(0)  NULL,
    expires_at           DATETIME2(0)  NULL,
    expires_at_wib       DATETIME2(0)  NULL,
    dwh_source_file      VARCHAR(260)  NOT NULL,
    dwh_loaded_at        DATETIME2(0)  NOT NULL CONSTRAINT df_silver_bmkg_peringatan_dini_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Warning polygons (child of bmkg_peringatan_dini), incremental: one row per <polygon>, geography lon/lat SRID 4326.
IF OBJECT_ID('silver.bmkg_peringatan_dini_area') IS NULL
CREATE TABLE silver.bmkg_peringatan_dini_area (
    alert_id         VARCHAR(100) NOT NULL,
    polygon_no       INT          NOT NULL,
    polygon_geo      GEOGRAPHY    NOT NULL,
    dwh_source_file  VARCHAR(260) NOT NULL,
    dwh_loaded_at    DATETIME2(0) NOT NULL CONSTRAINT df_silver_bmkg_peringatan_dini_area_loaded DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_silver_bmkg_peringatan_dini_area PRIMARY KEY (alert_id, polygon_no)
);
GO

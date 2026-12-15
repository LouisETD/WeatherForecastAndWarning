-- Bronze (Raw) layer, SQL Server. Append-only: never UPDATE or DELETE.
-- Every row carries its source file and dwh_loaded_at so any load can be audited or replayed.
-- Idempotent: safe to re-run.
-- Run once: paste the whole script into a new query in SSMS and Execute.

USE WeatherProject;
GO

IF SCHEMA_ID('bronze') IS NULL EXEC('CREATE SCHEMA bronze');
GO

-- BMKG forecast: one row per Landing JSON file (one route point, one pull).
IF OBJECT_ID('bronze.bmkg_cuaca') IS NULL
CREATE TABLE bronze.bmkg_cuaca (
    bmkg_cuaca_key          BIGINT IDENTITY(1,1) CONSTRAINT pk_bronze_bmkg_cuaca PRIMARY KEY,
    adm4                    VARCHAR(20)    NOT NULL,
    dwh_source_file         VARCHAR(260)   NOT NULL CONSTRAINT uq_bronze_bmkg_cuaca_file UNIQUE,
    file_at                 DATETIME2(0)   NOT NULL,  -- pull time, parsed from file name
    raw_payload             NVARCHAR(MAX)  NOT NULL CONSTRAINT ck_bronze_bmkg_cuaca_json CHECK (ISJSON(raw_payload) = 1),
    dwh_loaded_at           DATETIME2(0)   NOT NULL CONSTRAINT df_bronze_bmkg_cuaca_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- BMKG early warning: one row per Landing XML file (RSS feed or one CAP alert).
IF OBJECT_ID('bronze.bmkg_peringatan_dini') IS NULL
CREATE TABLE bronze.bmkg_peringatan_dini (
    bmkg_peringatan_dini_key BIGINT IDENTITY(1,1) CONSTRAINT pk_bronze_bmkg_peringatan PRIMARY KEY,
    doc_type                VARCHAR(5)     NOT NULL CONSTRAINT ck_bronze_bmkg_peringatan_type CHECK (doc_type IN ('rss','cap')),
    cap_id                  VARCHAR(50)    NULL,      -- e.g. CJK20261215001; NULL for rss
    dwh_source_file         VARCHAR(260)   NOT NULL CONSTRAINT uq_bronze_bmkg_peringatan_file UNIQUE,
    file_at                 DATETIME2(0)   NOT NULL,
    raw_payload             NVARCHAR(MAX)  NOT NULL,  -- XML kept as text, untouched (XML type would rewrite it)
    dwh_loaded_at           DATETIME2(0)   NOT NULL CONSTRAINT df_bronze_bmkg_peringatan_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Wilayah reference (Kepmendagri 2022): one row per CSV line.
IF OBJECT_ID('bronze.kaggle_wilayah') IS NULL
CREATE TABLE bronze.kaggle_wilayah (
    kaggle_wilayah_key      BIGINT IDENTITY(1,1) CONSTRAINT pk_bronze_kaggle_wilayah PRIMARY KEY,
    kode                    VARCHAR(20)    NOT NULL,
    nama                    NVARCHAR(200)  NULL,
    dwh_source_file         VARCHAR(260)   NOT NULL,
    file_at                 DATETIME2(0)   NOT NULL,
    dwh_loaded_at           DATETIME2(0)   NOT NULL CONSTRAINT df_bronze_kaggle_wilayah_loaded DEFAULT SYSUTCDATETIME()
);
CREATE INDEX ix_bronze_kaggle_wilayah_file ON bronze.kaggle_wilayah (dwh_source_file);
GO

-- Config seed (route points). A new batch is appended only when the CSV content changes.
-- Current version in Silver = rows of the latest batch_id. All values kept as text.
IF OBJECT_ID('bronze.manual_route_point') IS NULL
CREATE TABLE bronze.manual_route_point (
    manual_route_point_key  BIGINT IDENTITY(1,1) CONSTRAINT pk_bronze_manual_route_point PRIMARY KEY,
    batch_id                UNIQUEIDENTIFIER NOT NULL,
    batch_hash              CHAR(64)       NOT NULL,  -- sha256 of the CSV bytes
    seq                     NVARCHAR(20)   NULL,
    role                    NVARCHAR(50)   NULL,
    name                    NVARCHAR(200)  NULL,
    adm4                    NVARCHAR(20)   NULL,
    kelurahan               NVARCHAR(200)  NULL,
    kecamatan               NVARCHAR(200)  NULL,
    kota                    NVARCHAR(200)  NULL,
    dwh_source_file         VARCHAR(260)   NOT NULL,
    dwh_loaded_at           DATETIME2(0)   NOT NULL CONSTRAINT df_bronze_manual_route_point_loaded DEFAULT SYSUTCDATETIME()
);
GO

-- Config seed (decision rules). Same batch logic as route points.
IF OBJECT_ID('bronze.manual_decision_rule') IS NULL
CREATE TABLE bronze.manual_decision_rule (
    manual_decision_rule_key BIGINT IDENTITY(1,1) CONSTRAINT pk_bronze_manual_decision_rule PRIMARY KEY,
    batch_id                UNIQUEIDENTIFIER NOT NULL,
    batch_hash              CHAR(64)       NOT NULL,
    rule_id                 NVARCHAR(20)   NULL,
    condition               NVARCHAR(100)  NULL,
    threshold               NVARCHAR(50)   NULL,
    decision                NVARCHAR(100)  NULL,
    note                    NVARCHAR(500)  NULL,
    dwh_source_file         VARCHAR(260)   NOT NULL,
    dwh_loaded_at           DATETIME2(0)   NOT NULL CONSTRAINT df_bronze_manual_decision_rule_loaded DEFAULT SYSUTCDATETIME()
);
GO

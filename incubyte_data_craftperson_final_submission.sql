-- INCUBYTE DATA CRAFTPERSON ASSESSMENT
-- BigQuery Standard SQL
--
-- IMPORTANT:
-- 1. Replace YOUR_PROJECT.YOUR_DATASET with your actual project and dataset.
-- 2. Confirm the source schemas before running. The assessment's USA source layout
--    includes DOB, although the original USA DDL supplied in the prompt omitted it.
-- 3. The JSON example in Step 8 is illustrative; adjust its JSON paths if your feed differs.
-- 4. This script has been prepared but has not been executed against your BigQuery data.
-- 5. TRUNCATE statements below perform full refreshes and remove existing target/staging rows.

-- ---------------------------------------------------------------------------
-- STEP 1 & 2: Create raw/landing tables
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.raw_ind` (
  ID INT64,
  Name STRING,
  DOB DATE,
  TierCode STRING,
  Enrollment DATE,
  Individual STRING,
  Flight_Date DATE
);

-- Assumption: USA source contains DOB as shown in the assessment's source layout.
CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.raw_usa` (
  ID INT64,
  Name STRING,
  DOB DATE,
  TierCode STRING,
  Enrollment DATE,
  FlightDate DATE
);

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.raw_aus` (
  Unique_ID INT64,
  Member_Name STRING,
  Tier_Type STRING,
  Data_of_Birth DATE,
  Date_of_Enrollment DATE,
  Date_of_Flight DATE
);

-- ---------------------------------------------------------------------------
-- STEP 3: Create standardized staging table
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.staging_member` (
  ID INT64,
  Name STRING,
  DOB DATE,
  TierCode STRING,
  Enrollment DATE,
  Individual STRING,
  Flight_Date DATE,
  Age INT64,
  State_Member BOOL,
  Country STRING
);

-- ---------------------------------------------------------------------------
-- STEP 4: Load all three source countries into staging
-- Age is calculated as completed years, accounting for whether birthday passed.
-- State_Member is TRUE when the flight date is more than 90 days old.
-- ---------------------------------------------------------------------------

TRUNCATE TABLE `YOUR_PROJECT.YOUR_DATASET.staging_member`;

INSERT INTO `YOUR_PROJECT.YOUR_DATASET.staging_member`
  (ID, Name, DOB, TierCode, Enrollment, Individual, Flight_Date,
   Age, State_Member, Country)
SELECT
  ID,
  Name,
  DOB,
  TierCode,
  Enrollment,
  Individual,
  Flight_Date,
  CASE
    WHEN DOB IS NULL THEN NULL
    ELSE DATE_DIFF(CURRENT_DATE(), DOB, YEAR)
         - IF(FORMAT_DATE('%m%d', CURRENT_DATE()) < FORMAT_DATE('%m%d', DOB), 1, 0)
  END AS Age,
  IF(Flight_Date IS NULL, NULL, DATE_DIFF(CURRENT_DATE(), Flight_Date, DAY) > 90)
    AS State_Member,
  'IND' AS Country
FROM `YOUR_PROJECT.YOUR_DATASET.raw_ind`

UNION ALL

SELECT
  ID,
  Name,
  DOB,
  TierCode,
  Enrollment,
  CAST(NULL AS STRING) AS Individual,
  FlightDate AS Flight_Date,
  CASE
    WHEN DOB IS NULL THEN NULL
    ELSE DATE_DIFF(CURRENT_DATE(), DOB, YEAR)
         - IF(FORMAT_DATE('%m%d', CURRENT_DATE()) < FORMAT_DATE('%m%d', DOB), 1, 0)
  END AS Age,
  IF(FlightDate IS NULL, NULL, DATE_DIFF(CURRENT_DATE(), FlightDate, DAY) > 90)
    AS State_Member,
  'USA' AS Country
FROM `YOUR_PROJECT.YOUR_DATASET.raw_usa`

UNION ALL

SELECT
  Unique_ID AS ID,
  Member_Name AS Name,
  Data_of_Birth AS DOB,
  Tier_Type AS TierCode,
  Date_of_Enrollment AS Enrollment,
  CAST(NULL AS STRING) AS Individual,
  Date_of_Flight AS Flight_Date,
  CASE
    WHEN Data_of_Birth IS NULL THEN NULL
    ELSE DATE_DIFF(CURRENT_DATE(), Data_of_Birth, YEAR)
         - IF(FORMAT_DATE('%m%d', CURRENT_DATE()) < FORMAT_DATE('%m%d', Data_of_Birth), 1, 0)
  END AS Age,
  IF(Date_of_Flight IS NULL, NULL,
     DATE_DIFF(CURRENT_DATE(), Date_of_Flight, DAY) > 90) AS State_Member,
  'AUS' AS Country
FROM `YOUR_PROJECT.YOUR_DATASET.raw_aus`;

-- ---------------------------------------------------------------------------
-- STEP 5: Create country-specific target tables
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.target_ind` (
  ID INT64, Name STRING, DOB DATE, TierCode STRING, Enrollment DATE,
  Individual STRING, Flight_Date DATE, Age INT64, State_Member BOOL
);

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.target_usa` (
  ID INT64, Name STRING, DOB DATE, TierCode STRING, Enrollment DATE,
  Flight_Date DATE, Age INT64, State_Member BOOL
);

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.target_aus` (
  ID INT64, Name STRING, DOB DATE, TierCode STRING, Enrollment DATE,
  Flight_Date DATE, Age INT64, State_Member BOOL
);

-- ---------------------------------------------------------------------------
-- STEP 6: Keep the latest record for each member ID
-- Assumption: IDs are globally unique across IND, USA and AUS.
-- If IDs can repeat between countries, partition by (Country, ID) instead.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE TABLE `YOUR_PROJECT.YOUR_DATASET.latest_members` AS
SELECT * EXCEPT(row_num)
FROM (
  SELECT
    *,
    ROW_NUMBER() OVER (
      PARTITION BY ID
      ORDER BY Flight_Date DESC, Enrollment DESC, Country ASC
    ) AS row_num
  FROM `YOUR_PROJECT.YOUR_DATASET.staging_member`
  WHERE ID IS NOT NULL
)
WHERE row_num = 1;

-- ---------------------------------------------------------------------------
-- STEP 7: Load country-specific target tables
-- Full refresh: truncate existing rows before inserting.
-- ---------------------------------------------------------------------------

TRUNCATE TABLE `YOUR_PROJECT.YOUR_DATASET.target_ind`;

INSERT INTO `YOUR_PROJECT.YOUR_DATASET.target_ind`
SELECT ID, Name, DOB, TierCode, Enrollment, Individual,
       Flight_Date, Age, State_Member
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE Country = 'IND';

TRUNCATE TABLE `YOUR_PROJECT.YOUR_DATASET.target_usa`;

INSERT INTO `YOUR_PROJECT.YOUR_DATASET.target_usa`
SELECT ID, Name, DOB, TierCode, Enrollment, Flight_Date, Age, State_Member
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE Country = 'USA';

TRUNCATE TABLE `YOUR_PROJECT.YOUR_DATASET.target_aus`;

INSERT INTO `YOUR_PROJECT.YOUR_DATASET.target_aus`
SELECT ID, Name, DOB, TierCode, Enrollment, Flight_Date, Age, State_Member
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE Country = 'AUS';

-- ---------------------------------------------------------------------------
-- STEP 8: Flatten JSON redemption feed and join to member records
-- Expected example payload:
-- {"member_id":101,"redemptions":[
--   {"redemption_id":5001,"redemption_date":"2026-11-20","points":100},
--   {"redemption_id":5002,"redemption_date":"2026-11-25","points":200}]}
-- Load each source JSON record into raw_redemption_json.payload.
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `YOUR_PROJECT.YOUR_DATASET.raw_redemption_json` (
  payload STRING
);

CREATE OR REPLACE TABLE `YOUR_PROJECT.YOUR_DATASET.redemption_flat` AS
SELECT
  SAFE_CAST(JSON_VALUE(payload, '$.member_id') AS INT64) AS member_id,
  SAFE_CAST(JSON_VALUE(redemption, '$.redemption_id') AS INT64) AS redemption_id,
  SAFE_CAST(JSON_VALUE(redemption, '$.redemption_date') AS DATE) AS redemption_date,
  SAFE_CAST(JSON_VALUE(redemption, '$.points') AS INT64) AS points
FROM `YOUR_PROJECT.YOUR_DATASET.raw_redemption_json`
CROSS JOIN UNNEST(
  IFNULL(
    JSON_QUERY_ARRAY(SAFE.PARSE_JSON(payload), '$.redemptions'),
    ARRAY<JSON>[]
  )
) AS redemption;

CREATE OR REPLACE TABLE `YOUR_PROJECT.YOUR_DATASET.member_redemption` AS
SELECT
  m.ID,
  m.Name,
  m.Country,
  r.redemption_id,
  r.redemption_date,
  r.points
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members` AS m
LEFT JOIN `YOUR_PROJECT.YOUR_DATASET.redemption_flat` AS r
  ON m.ID = r.member_id;

-- ---------------------------------------------------------------------------
-- STEP 9: Data quality validations
-- Each query returns rows that need investigation. Empty results mean no
-- records violated that particular check.
-- ---------------------------------------------------------------------------

-- 9.1 Missing mandatory fields
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE ID IS NULL
   OR Name IS NULL
   OR TierCode IS NULL
   OR Enrollment IS NULL
   OR Flight_Date IS NULL;

-- 9.2 Duplicate member IDs in the latest-member output
SELECT ID, COUNT(*) AS record_count
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
GROUP BY ID
HAVING COUNT(*) > 1;

-- 9.3 Invalid tier codes
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE TierCode IS NOT NULL
  AND TierCode NOT IN ('PLT', 'GLD', 'SLV');

-- 9.4 Future flight dates
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE Flight_Date > CURRENT_DATE();

-- 9.5 Negative ages
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE Age < 0;

-- ---------------------------------------------------------------------------
-- STEP 10: Create final curated member table and run final checks
-- Rows failing mandatory-field, tier, future-flight or negative-age checks
-- are excluded from this curated output. Null Age is allowed if DOB is absent.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE TABLE `YOUR_PROJECT.YOUR_DATASET.final_member` AS
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.latest_members`
WHERE ID IS NOT NULL
  AND Name IS NOT NULL
  AND TierCode IN ('PLT', 'GLD', 'SLV')
  AND Enrollment IS NOT NULL
  AND Flight_Date IS NOT NULL
  AND Flight_Date <= CURRENT_DATE()
  AND (Age IS NULL OR Age >= 0);

-- Final row count
SELECT COUNT(*) AS final_member_count
FROM `YOUR_PROJECT.YOUR_DATASET.final_member`;

-- Final country-wise record count
SELECT Country, COUNT(*) AS member_count
FROM `YOUR_PROJECT.YOUR_DATASET.final_member`
GROUP BY Country
ORDER BY Country;

-- Final duplicate check (should return zero rows if IDs are globally unique)
SELECT ID, COUNT(*) AS record_count
FROM `YOUR_PROJECT.YOUR_DATASET.final_member`
GROUP BY ID
HAVING COUNT(*) > 1;

-- Final sample
SELECT *
FROM `YOUR_PROJECT.YOUR_DATASET.final_member`
ORDER BY Country, ID
LIMIT 100;

-- Run the whole SELECT in a Snowflake DEV worksheet. Read the four fields for 7250382 first. Multiple source rows are shown separately.
-- Source evidence for 05c on package 7328979, catalog 7220050.
-- The two standards are independent. A label found on one cannot establish membership of the other.
WITH standards(standard_id, expected_name, record_role) AS (
    SELECT * FROM VALUES
        ('7250382', 'DT-IA-001.01', '1. Detailed Catalog standard'),
        ('876783',  'DT-IA-001',    '2. Comparison standard')
), fields(field_order, field_name) AS (
    SELECT * FROM VALUES
        (1, 'BASELINE_VERSION_COMBO'), (2, 'BASELINE_VERSION_COMBO_TEXT'),
        (3, 'BASELINE'), (4, 'BASELINE_OLD')
), source_rows AS (
    SELECT r.CONTENT_ID::VARCHAR AS standard_id,
           TRY_PARSE_JSON(r.CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_CONTROL_STANDARDS_RAW r
    JOIN standards s ON r.CONTENT_ID::VARCHAR = s.standard_id
), counts AS (
    SELECT standard_id, COUNT(*) AS raw_rows FROM source_rows GROUP BY standard_id
), observations AS (
    SELECT s.standard_id, s.expected_name, s.record_role, f.field_name, f.field_order,
           COALESCE(c.raw_rows, 0) AS raw_rows, r.doc,
           r.doc:LAST_UPDATED AS source_last_updated,
           AS_VARCHAR(r.doc:CONTROL_STANDARD_NAME) AS actual_name,
           GET(AS_OBJECT(r.doc), f.field_name) AS field_value
    FROM standards s CROSS JOIN fields f
    LEFT JOIN counts c ON c.standard_id = s.standard_id
    LEFT JOIN source_rows r ON r.standard_id = s.standard_id
)
SELECT record_role, standard_id, actual_name, field_name, field_value, source_last_updated, raw_rows,
       CASE WHEN raw_rows = 0 THEN 'RAW_RECORD_MISSING'
            WHEN NOT COALESCE(IS_OBJECT(doc), FALSE) THEN 'UNREADABLE_RAW_OBJECT'
            WHEN TRIM(actual_name) IS DISTINCT FROM expected_name THEN 'REVIEW_STANDARD_NAME'
            WHEN field_value IS NULL THEN 'FIELD_ABSENT'
            WHEN IS_NULL_VALUE(field_value) THEN 'FIELD_NULL'
            WHEN TRIM(AS_VARCHAR(field_value)) = '' THEN 'FIELD_BLANK'
            WHEN ARRAY_SIZE(AS_ARRAY(field_value)) = 0 THEN 'EMPTY_LIST'
            WHEN ARRAY_SIZE(OBJECT_KEYS(AS_OBJECT(field_value))) = 0 THEN 'EMPTY_OBJECT'
            ELSE 'INSPECT_SOURCE_VALUE'
       END AS field_status
FROM observations
ORDER BY record_role, source_last_updated::VARCHAR NULLS LAST, field_order;

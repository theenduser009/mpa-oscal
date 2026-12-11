WITH standard AS (
    SELECT CONTENT_ID, TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_CONTROL_STANDARDS_RAW
    WHERE CONTENT_ID = 876783
),
source_dates AS (
    SELECT CONTENT_ID,
           doc:ARCHER_CONTENT_CONTROL_STANDARDS_LAST_UPDATED AS mapped_timestamp,
           doc:LAST_UPDATED AS fallback_timestamp,
           TRIM(doc:LAST_UPDATED::VARCHAR) AS fallback_text
    FROM standard
)
SELECT s.CONTENT_ID,
       s.mapped_timestamp,
       s.fallback_timestamp,
       CASE
           WHEN (s.mapped_timestamp IS NULL OR IS_NULL_VALUE(s.mapped_timestamp))
                AND REGEXP_LIKE(s.fallback_text, '[0-9]{4}-[0-9]{2}-[0-9]{2}[ Tt][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?')
                AND TRY_TO_TIMESTAMP_NTZ(s.fallback_text, 'AUTO') IS NOT NULL
           THEN UPPER(REPLACE(s.fallback_text, ' ', 'T')) || 'Z'
       END AS expected_from_unzoned_utc_fallback,
       m.METADATA_JSON:"last-modified"::VARCHAR AS saved_last_modified
FROM source_dates s
LEFT JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.DIM_OSCAL_COMPONENT_ELEMENT m
    ON m.SOURCE_RECORD_ID = s.CONTENT_ID::VARCHAR
   AND m.SOURCE_SYSTEM_NAME = 'ARCHER'
   AND m.SOURCE_TABLE_NAME = 'ARCHER_CONTENT_CONTROL_STANDARDS_RAW'
   AND m.ELEMENT_TYPE = 'metadata';

-- DEV, read only. Trace the selected package to candidate plan sources in Archer RAW.
-- A direct record reference or shared finding is a lead for the assessment owner.
-- A same-package OSCAL export alone cannot identify the governing plan.
WITH scope AS (
    SELECT '7325110' AS package_id
), raw_records AS (
    SELECT 'Authorization Package' AS kind, CONTENT_ID::VARCHAR AS record_id,
           TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW
    WHERE CONTENT_ID::VARCHAR = (SELECT package_id FROM scope)
    UNION ALL
    SELECT 'Compliance Engagement', CONTENT_ID::VARCHAR, TRY_PARSE_JSON(CURATED_JSON::VARCHAR)
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_COMPLIANCE_ENGAGEMENTS_RAW
), records AS (
    -- Keep ties so conflicting copies with the same last-update time remain visible.
    SELECT kind, record_id, doc
    FROM raw_records
    QUALIFY DENSE_RANK() OVER (
        PARTITION BY kind, record_id
        ORDER BY TRY_TO_TIMESTAMP_NTZ(doc:LAST_UPDATED::VARCHAR) DESC NULLS LAST
    ) = 1
), refs AS (
    -- Bare integer/string IDs are accepted only in the three named finding fields.
    -- Other fields need an Archer reference object with a ContentId member.
    SELECT DISTINCT r.kind, r.record_id, f.key AS field,
           IS_OBJECT(v.value) AS object_ref,
           CASE WHEN IS_OBJECT(v.value) THEN v.value:ContentId::VARCHAR
                WHEN f.key IN ('FINDINGS','RELATED_FINDINGS','FINDINGS_COMPLIANCE_ENGAGEMENTS')
                 AND TYPEOF(v.value) IN ('INTEGER','VARCHAR') THEN TRIM(v.value::VARCHAR)
           END AS target_id,
           NULLIF(v.value:LevelId::VARCHAR, 'null') AS level_id,
           NULLIF(v.value:ModuleId::VARCHAR, 'null') AS module_id
    FROM records r, LATERAL FLATTEN(INPUT => AS_OBJECT(r.doc)) f,
         LATERAL FLATTEN(INPUT => TO_ARRAY(f.value)) v
    WHERE REGEXP_LIKE(target_id, '[1-9][0-9]*')
), engagements AS (
    SELECT DISTINCT record_id FROM records WHERE kind = 'Compliance Engagement' AND IS_OBJECT(doc)
), engagement_types AS (
    -- Resolve the current Archer type independently of the reference's declared type.
    SELECT c.CONTENT_ID::VARCHAR AS record_id, MIN(c.LEVEL_ID)::VARCHAR AS level_id,
           MIN(l.MODULE_ID)::VARCHAR AS module_id
    FROM engagements e
    JOIN RTX_RAW_DEV.ES_ESC_GRC.ARCHER_META_CONTENT c ON c.CONTENT_ID::VARCHAR = e.record_id
    LEFT JOIN RTX_RAW_DEV.ES_ESC_GRC.ARCHER_META_LEVEL l ON l.LEVEL_ID = c.LEVEL_ID
    GROUP BY c.CONTENT_ID
    HAVING COUNT(DISTINCT c.LEVEL_ID) = 1 AND COUNT(DISTINCT l.MODULE_ID) = 1
       AND COUNT_IF(UPPER(TRIM(l.MODULE_NAME)) = 'COMPLIANCE ENGAGEMENTS'
                 OR UPPER(TRIM(l.LEVEL_NAME)) = 'COMPLIANCE ENGAGEMENTS') = COUNT(*)
), pkg_refs AS (
    SELECT * FROM refs WHERE kind = 'Authorization Package'
), engagement_refs AS (
    SELECT * FROM refs WHERE kind = 'Compliance Engagement'
), evidence AS (
    -- A named but unresolved package reference remains visible with its actual target ID.
    SELECT CASE WHEN e.record_id IS NULL THEN 'UNRESOLVED_PACKAGE_REFERENCE'
                WHEN t.record_id IS NULL THEN 'ENGAGEMENT_ID_MATCH_TYPE_UNVERIFIED'
                WHEN p.level_id IS NOT NULL AND p.level_id <> t.level_id
                  OR p.module_id IS NOT NULL AND p.module_id <> t.module_id THEN 'REFERENCE_TYPE_CONFLICT'
                ELSE 'PACKAGE_TO_ENGAGEMENT' END AS path,
           e.record_id AS engagement_id, p.field AS source_field, p.target_id AS referenced_id,
           p.level_id, p.module_id
    FROM pkg_refs p
    LEFT JOIN engagements e ON e.record_id = p.target_id
    LEFT JOIN engagement_types t ON t.record_id = e.record_id
    WHERE p.object_ref AND (e.record_id IS NOT NULL OR p.field ILIKE '%ASSESSMENT%PLAN%'
                        OR p.field ILIKE '%CAMPAIGN%' OR p.field ILIKE '%ENGAGEMENT%')
    UNION ALL
    SELECT 'ENGAGEMENT_TO_PACKAGE', e.record_id, e.field, e.target_id, e.level_id, e.module_id
    FROM engagement_refs e JOIN scope s ON s.package_id = e.target_id
    WHERE e.object_ref AND (e.level_id IS NULL OR e.level_id = '353')
      AND (e.module_id IS NULL OR e.module_id = '547')
    UNION ALL
    -- Resolve both references against the Findings application. Shared scope is indirect.
    SELECT DISTINCT 'SHARED_FINDING', e.record_id, 'FINDINGS / ' || e.field, p.target_id,
           COALESCE(p.level_id, e.level_id), COALESCE(p.module_id, e.module_id)
    FROM pkg_refs p
    JOIN engagement_refs e ON e.target_id = p.target_id
    JOIN RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_FINDINGS_RAW f ON f.CONTENT_ID::VARCHAR = p.target_id
    WHERE p.field = 'FINDINGS' AND e.field IN ('RELATED_FINDINGS', 'FINDINGS_COMPLIANCE_ENGAGEMENTS')
      AND (p.level_id IS NULL OR p.level_id = '62') AND (e.level_id IS NULL OR e.level_id = '62')
      AND (p.module_id IS NULL OR e.module_id IS NULL OR p.module_id = e.module_id)
), summary AS (
    SELECT COUNT(DISTINCT IFF(path IN ('PACKAGE_TO_ENGAGEMENT','ENGAGEMENT_TO_PACKAGE','SHARED_FINDING'),
                                      engagement_id, NULL)) AS engagement_count,
           COUNT_IF(path IN ('PACKAGE_TO_ENGAGEMENT','ENGAGEMENT_TO_PACKAGE')) AS direct_matches,
           COUNT(*) AS evidence_count,
           ARRAY_AGG(OBJECT_CONSTRUCT('path', path, 'engagement_id', engagement_id,
               'field', source_field, 'referenced_id', referenced_id, 'level_id', level_id,
               'module_id', module_id)) WITHIN GROUP
               (ORDER BY engagement_id, path, source_field, referenced_id, level_id, module_id) AS candidates
    FROM evidence
)
SELECT s.package_id,
       CASE WHEN NOT EXISTS (SELECT 1 FROM records WHERE kind = 'Authorization Package' AND IS_OBJECT(doc))
                THEN 'PACKAGE_MISSING_OR_UNREADABLE'
            WHEN t.engagement_count > 1 THEN 'MULTIPLE_CANDIDATE_ENGAGEMENTS'
            WHEN t.direct_matches > 0 THEN 'DIRECT_CANDIDATE_REVIEW_FIELD'
            WHEN t.engagement_count = 1 THEN 'INDIRECT_CANDIDATE_SHARED_FINDING'
            WHEN t.evidence_count > 0 THEN 'PACKAGE_REFERENCE_REQUIRES_LOOKUP'
            WHEN NOT EXISTS (SELECT 1 FROM records WHERE kind = 'Compliance Engagement' AND IS_OBJECT(doc))
                THEN 'NO_READABLE_ENGAGEMENT_RECORDS'
            ELSE 'NO_CANDIDATE_IN_CHECKED_FIELDS' END AS result,
       t.engagement_count, t.candidates
FROM scope s CROSS JOIN summary t;

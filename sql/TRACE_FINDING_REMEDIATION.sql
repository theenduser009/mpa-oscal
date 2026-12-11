-- Read-only DEV discovery for the three reviewed packages. The selected assessment package is listed first.
-- Start with the package's FINDINGS and POAMS fields. Search only those referenced
-- finding records for explicit Archer links to one of the same package's POA&Ms.
-- Check each supplied ModuleId against the module that owns the target level.
-- The output path identifies the field to open in Archer to confirm its meaning.
WITH scope(priority, package_id) AS (
    SELECT * FROM VALUES (1, '7325110'), (2, '7328979'), (3, '2881874')
), packages AS (
    SELECT CONTENT_ID::VARCHAR AS package_id, COUNT(*) AS copies,
           ANY_VALUE(TRY_PARSE_JSON(CURATED_JSON::VARCHAR)) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW
    WHERE CONTENT_ID::VARCHAR IN (SELECT package_id FROM scope)
    GROUP BY CONTENT_ID
), package_refs AS (
    SELECT DISTINCT p.package_id, k.key::VARCHAR AS kind,
           COALESCE(r.value:ContentId::VARCHAR, AS_VARCHAR(r.value),
                    AS_INTEGER(r.value)::VARCHAR) AS ref_id,
           r.value:LevelId::VARCHAR AS declared_level,
           IFF(IS_NULL_VALUE(r.value:ModuleId), NULL, r.value:ModuleId::VARCHAR) AS declared_module
    FROM packages p, LATERAL FLATTEN(INPUT => AS_OBJECT(p.doc)) k,
         LATERAL FLATTEN(INPUT => TO_ARRAY(k.value)) r
    WHERE p.copies = 1 AND k.key IN ('FINDINGS','POAMS')
), levels AS (
    SELECT c.CONTENT_ID::VARCHAR AS ref_id, COUNT(DISTINCT c.LEVEL_ID) AS level_count,
           MIN(c.LEVEL_ID)::VARCHAR AS resolved_level,
           IFF(COUNT(DISTINCT l.MODULE_ID) = 1, MIN(l.MODULE_ID)::VARCHAR, NULL) AS resolved_module
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_META_CONTENT c
    LEFT JOIN RTX_RAW_DEV.ES_ESC_GRC.ARCHER_META_LEVEL l ON l.LEVEL_ID = c.LEVEL_ID
    WHERE c.CONTENT_ID::VARCHAR IN (SELECT ref_id FROM package_refs)
    GROUP BY c.CONTENT_ID
), verified_refs AS (
    SELECT p.*, l.resolved_level, l.resolved_module
    FROM package_refs p JOIN levels l USING (ref_id)
    WHERE REGEXP_LIKE(p.ref_id, '[1-9][0-9]*') AND l.level_count = 1
      AND (p.declared_level IS NULL OR p.declared_level = l.resolved_level)
      AND (p.declared_module IS NULL OR p.declared_module = l.resolved_module)
      AND (p.kind = 'POAMS' OR l.resolved_level = '62')
), finding_docs AS (
    SELECT CONTENT_ID::VARCHAR AS finding_id, COUNT(*) AS copies,
           ANY_VALUE(TRY_PARSE_JSON(CURATED_JSON::VARCHAR)) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_FINDINGS_RAW
    WHERE CONTENT_ID::VARCHAR IN (SELECT ref_id FROM verified_refs WHERE kind = 'FINDINGS')
    GROUP BY CONTENT_ID
), finding_links AS (
    SELECT DISTINCT f.finding_id, link.path AS ref_path,
           link.value:ContentId::VARCHAR AS target_id,
           link.value:LevelId::VARCHAR AS target_level,
           IFF(IS_NULL_VALUE(link.value:ModuleId), NULL, link.value:ModuleId::VARCHAR) AS target_module
    FROM finding_docs f, LATERAL FLATTEN(INPUT => AS_OBJECT(f.doc), RECURSIVE => TRUE) link
    WHERE f.copies = 1 AND IS_OBJECT(link.value) AND link.value:ContentId IS NOT NULL
), matches AS (
    SELECT DISTINCT f.package_id, f.ref_id AS finding_id, p.ref_id AS poam_id, l.ref_path
    FROM verified_refs f JOIN finding_links l ON l.finding_id = f.ref_id
    JOIN verified_refs p ON p.package_id = f.package_id AND p.ref_id = l.target_id
    WHERE f.kind = 'FINDINGS' AND p.kind = 'POAMS' AND f.ref_id <> p.ref_id
      AND (l.target_level IS NULL OR l.target_level = p.resolved_level)
      AND (l.target_module IS NULL OR l.target_module = p.resolved_module)
), coverage AS (
    SELECT r.package_id,
           COUNT(DISTINCT IFF(r.kind = 'FINDINGS' AND d.copies = 1 AND IS_OBJECT(d.doc), r.ref_id, NULL)) AS readable_findings,
           COUNT(DISTINCT IFF(r.kind = 'POAMS', r.ref_id, NULL)) AS identified_poams
    FROM verified_refs r LEFT JOIN finding_docs d ON d.finding_id = r.ref_id
    GROUP BY r.package_id
)
SELECT s.package_id, m.finding_id, m.poam_id, m.ref_path AS field_on_finding,
       COALESCE(c.readable_findings, 0) AS readable_findings,
       COALESCE(c.identified_poams, 0) AS identified_poams,
       CASE WHEN p.copies > 1 THEN 'MULTIPLE_PACKAGE_ROWS_REVIEW'
            WHEN NOT COALESCE(IS_OBJECT(p.doc), FALSE) THEN 'PACKAGE_MISSING_OR_UNREADABLE'
            WHEN COALESCE(c.readable_findings, 0) = 0 THEN 'NO_UNAMBIGUOUS_READABLE_PACKAGE_FINDING'
            WHEN COALESCE(c.identified_poams, 0) = 0 THEN 'NO_LEVEL_VERIFIED_PACKAGE_POAM'
            WHEN m.finding_id IS NULL THEN 'NO_EXPLICIT_LINK_IN_SCOPED_FINDINGS'
            WHEN COUNT(m.ref_path) OVER (PARTITION BY s.package_id) > 1 THEN 'MULTIPLE_REFERENCE_PATHS_REVIEW_FIELDS'
            ELSE 'EXPLICIT_REFERENCE_REVIEW_FIELD_MEANING' END AS result
FROM scope s LEFT JOIN packages p ON p.package_id = s.package_id
LEFT JOIN coverage c ON c.package_id = s.package_id
LEFT JOIN matches m ON m.package_id = s.package_id
ORDER BY s.priority, m.finding_id, m.poam_id, m.ref_path;

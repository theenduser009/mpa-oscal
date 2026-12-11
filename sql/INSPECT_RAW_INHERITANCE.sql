-- Run this SELECT in DEV. Start with the consumer allocation row.
-- COUNTERPART_ID_PATHS lists scalar fields whose entire value equals the other
-- allocation's Content ID. The field's meaning and any module/level qualifiers
-- determine whether that occurrence represents the Control to Inherit link.
WITH expected(side, package_name) AS (
    SELECT * FROM VALUES
        ('consumer', 'RAY-CUI-ORION-TENS 179 Subnet-TUC'),
        ('provider', 'CORP_CUI_Enterprise Auditing and Accountability (AU)_CCP')
),
package_raw AS (
    SELECT CONTENT_ID::VARCHAR AS package_id, TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW
),
packages AS (
    SELECT DISTINCT e.side, p.package_id, p.doc
    FROM expected e JOIN package_raw p
      ON UPPER(REGEXP_REPLACE(TRIM(p.doc:AUTHORIZATION_PACKAGE_NAME::VARCHAR), '[ _]+', ' ')) =
         UPPER(REGEXP_REPLACE(TRIM(e.package_name), '[ _]+', ' '))
),
owners AS (
    SELECT DISTINCT side, package_id FROM packages
),
allocation_raw AS (
    SELECT CONTENT_ID::VARCHAR AS allocation_id, TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_ALLOCATED_CONTROLS_CONTROL_RAW
),
allocation_owners AS (
    SELECT a.*, COALESCE(GET(AS_OBJECT(f.value), 'ContentId')::VARCHAR,
                         AS_VARCHAR(f.value), AS_INTEGER(f.value)::VARCHAR) AS package_id
    FROM allocation_raw a, LATERAL FLATTEN(INPUT => TO_ARRAY(a.doc:AUTHORIZATION_PACKAGE)) f
    WHERE TRIM(a.doc:CONTROL_NUMBER::VARCHAR) = '03.03.01'
      AND (GET(AS_OBJECT(f.value), 'LevelId') IS NULL OR f.value:LevelId::VARCHAR = '353')
      AND (GET(AS_OBJECT(f.value), 'ModuleId') IS NULL OR f.value:ModuleId::VARCHAR = '547')
),
allocations AS (
    SELECT DISTINCT p.side, p.package_id, a.allocation_id, a.doc
    FROM owners p JOIN allocation_owners a ON a.package_id = p.package_id
),
identity_counts AS (
    SELECT e.side, COUNT(DISTINCT p.package_id) AS packages_found,
           COUNT(DISTINCT a.allocation_id) AS allocations_found,
           MIN(p.package_id) AS package_id, MIN(a.allocation_id) AS allocation_id
    FROM expected e LEFT JOIN owners p ON p.side = e.side
    LEFT JOIN allocations a ON a.side = p.side AND a.package_id = p.package_id
    GROUP BY e.side
),
records AS (
    SELECT side, 'allocation' AS record_type, package_id, allocation_id AS record_id, doc FROM allocations
    UNION ALL
    SELECT side, 'package', package_id, package_id, doc FROM packages
),
contexts AS (
    SELECT s.side, scope.record_type, r.package_id, r.record_id, r.doc,
           other.allocation_id AS counterpart_allocation_id,
           CASE
               WHEN s.packages_found <> 1 OR other.packages_found <> 1 THEN 'CHECK_PACKAGE_COUNT'
               WHEN s.allocations_found <> 1 OR other.allocations_found <> 1 THEN 'CHECK_ALLOCATION_COUNT'
               WHEN s.package_id = other.package_id OR s.allocation_id = other.allocation_id THEN 'CHECK_IDENTITIES'
               ELSE 'READY' END AS scope_status
    FROM identity_counts s JOIN identity_counts other ON other.side <> s.side
    CROSS JOIN (SELECT column1 AS record_type FROM VALUES ('allocation'), ('package')) scope
    LEFT JOIN records r ON r.side = s.side AND r.record_type = scope.record_type
),
-- Flatten each distinct source snapshot independently, including unexpected field names.
details AS (
    SELECT c.*, ARRAY_SORT(ARRAY_COMPACT(ARRAY_AGG(DISTINCT IFF(
               TYPEOF(f.value) IN ('INTEGER', 'DECIMAL', 'VARCHAR')
               AND TRIM(f.value::VARCHAR) = c.counterpart_allocation_id, f.path, NULL)))) AS hit_paths
    FROM contexts c, LATERAL FLATTEN(INPUT => c.doc, RECURSIVE => TRUE, OUTER => TRUE) f
    GROUP BY ALL
)
SELECT side, record_type, package_id, record_id, doc:CONTROL_NUMBER::VARCHAR AS raw_control_number,
       doc:LAST_UPDATED::VARCHAR AS source_last_updated,
       CASE WHEN scope_status <> 'READY' THEN scope_status
            WHEN ARRAY_SIZE(hit_paths) > 0 THEN 'COUNTERPART_ID_FOUND'
            ELSE 'NO_EXACT_COUNTERPART_ID_IN_THIS_RECORD' END AS result,
       IFF(scope_status = 'READY', counterpart_allocation_id, NULL) AS counterpart_allocation_id,
       IFF(scope_status = 'READY', hit_paths, NULL) AS counterpart_id_paths,
       OBJECT_PICK(AS_OBJECT(doc), FILTER(OBJECT_KEYS(AS_OBJECT(doc)),
                   k -> k::VARCHAR ILIKE '%INHERIT%')) AS inheritance_fields,
       doc:IMPLEMENTATION_DETAILS AS implementation_details,
       OBJECT_PICK(AS_OBJECT(doc), FILTER(OBJECT_KEYS(AS_OBJECT(doc)),
                   k -> k::VARCHAR ILIKE '%ASSESS%STATUS%' OR k::VARCHAR ILIKE '%CONTROL%STATUS%')) AS status_fields
FROM details
ORDER BY side, record_type, record_id, source_last_updated;

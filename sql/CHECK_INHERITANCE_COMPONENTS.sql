-- Snowflake DEV. Run the whole SELECT. Each side keeps its own SSP component UUIDs.
-- A matching source ID identifies a candidate. Confirm the Archer field's meaning
-- before using it to bind an allocated control to a component. Nothing is written.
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
targets AS (
    SELECT side, IFF(packages_found = 1, package_id, NULL) AS package_id,
           IFF(packages_found = 1 AND allocations_found = 1, allocation_id, NULL) AS allocation_id
    FROM identity_counts
),
allocation_rows AS (
    SELECT t.*, a.doc
    FROM targets t JOIN allocation_raw a ON a.allocation_id = t.allocation_id
),
allocation_versions AS (
    SELECT a.*, IFF(TRIM(doc:CONTROL_NUMBER::VARCHAR) = '03.03.01'
        AND ARRAY_SIZE(TO_ARRAY(doc:AUTHORIZATION_PACKAGE)) = 1
        AND COALESCE(owner.value:ContentId::VARCHAR, AS_VARCHAR(owner.value),
                     AS_INTEGER(owner.value)::VARCHAR) = package_id
        AND COALESCE(owner.value:LevelId::VARCHAR, '353') = '353'
        AND COALESCE(owner.value:ModuleId::VARCHAR, '547') = '547', 1, 0) AS owner_ok
    FROM allocation_rows a, LATERAL FLATTEN(INPUT => TO_ARRAY(doc:AUTHORIZATION_PACKAGE), OUTER => TRUE) owner
),
scope AS (
    SELECT t.side, t.package_id, t.allocation_id, COUNT(a.allocation_id) AS allocation_rows,
           COALESCE(MIN(a.owner_ok), 0) AS owner_ok,
           COUNT(DISTINCT TO_JSON(a.doc)) AS distinct_source_versions
    FROM targets t LEFT JOIN allocation_versions a ON a.side = t.side
    GROUP BY t.side, t.package_id, t.allocation_id
),
-- Archer reference objects carry ContentId. Only ID-like scalar values from
-- component-related fields are considered. Narrative and status text stay out.
allocation_refs AS (
    SELECT DISTINCT a.side, f.key::VARCHAR AS field_name,
           TRIM(COALESCE(GET(AS_OBJECT(v.value), 'ContentId')::VARCHAR, AS_VARCHAR(v.value), AS_INTEGER(v.value)::VARCHAR)) AS ref_id
    FROM allocation_versions a, LATERAL FLATTEN(INPUT => a.doc) f,
         LATERAL FLATTEN(INPUT => TO_ARRAY(f.value)) v
    WHERE a.owner_ok = 1 AND (v.value:ContentId IS NOT NULL
          OR REGEXP_LIKE(f.key, '.*(COMPONENT|ASSET|SUBSYSTEM|SOFTWARE|HARDWARE|INTERCONNECTION|UUID).*', 'i'))
      AND REGEXP_LIKE(ref_id, '([0-9]+|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})', 'i')
),
-- These six package fields are the current SSP mapper's component sources.
package_refs AS (
    SELECT DISTINCT t.side, f.key::VARCHAR AS package_field,
           TRIM(COALESCE(GET(AS_OBJECT(v.value), 'ContentId')::VARCHAR, AS_VARCHAR(v.value), AS_INTEGER(v.value)::VARCHAR)) AS source_id,
           MD5_BINARY(CONCAT_WS('|', 'v1_registry_path_instance', 'ARCHER',
                      'ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW', t.package_id, 'SSP',
                      'system-security-plan.system-implementation.components[]', source_id)) AS component_key,
           LOWER(UUID_STRING('6ba7b811-9dad-11d1-80b4-00c04fd430c8', CONCAT_WS('|',
                      'v1_registry_path_instance', 'ARCHER', 'ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW',
                      t.package_id, 'SSP', 'system-security-plan.system-implementation.components[]', source_id))) AS expected_uuid
    FROM targets t JOIN package_raw p ON p.package_id = t.package_id,
         LATERAL FLATTEN(INPUT => p.doc) f,
         LATERAL FLATTEN(INPUT => TO_ARRAY(f.value)) v
    WHERE f.key IN ('SUBSYSTEMS','SOFTWARE','HARDWARE','INTERCONNECTIONS',
                    'INTERCONNECTIONS_CONNECTING_INFORMATION_SYSTEM','SAP_INTAKE_FORM_INTERCONNECTIONS')
      AND source_id IS NOT NULL
),
nodes AS (
    SELECT t.side, d.PK_OSCAL_SSP_ELEMENT_HASH AS k, d.ELEMENT_TYPE AS kind,
           LOWER(d.OSCAL_UUID::VARCHAR) AS node_uuid, d.METADATA_JSON AS doc
    FROM targets t JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.DIM_OSCAL_SSP_ELEMENT d
      ON d.SOURCE_RECORD_ID::VARCHAR = t.package_id
    WHERE d.SOURCE_SYSTEM_NAME = 'ARCHER' AND d.SOURCE_TABLE_NAME = 'ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW'
      AND d.ELEMENT_TYPE IN ('system-security-plan','system-implementation','components')
),
edges AS (
    SELECT DISTINCT p.side, p.k AS parent_key, c.k AS child_key
    FROM nodes p JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.FACT_OSCAL_SSP_DEPENDENCY f
      ON f.FK_SOURCE_ELEMENT_HASH = p.k AND LOWER(f.SOURCE_OSCAL_UUID) = p.node_uuid
    JOIN nodes c ON c.side = p.side AND c.k = f.FK_TARGET_ELEMENT_HASH AND LOWER(f.TARGET_OSCAL_UUID) = c.node_uuid
    WHERE f.DEPENDENCY_TYPE IN ('CONTAINS', 'parent_of')
),
roots AS (SELECT * FROM nodes WHERE kind = 'system-security-plan'),
root_counts AS (SELECT side, COUNT(*) AS roots_found FROM roots GROUP BY side),
implementations AS (
    SELECT r.side, i.k, i.doc FROM roots r JOIN edges e ON e.side = r.side AND e.parent_key = r.k
    JOIN nodes i ON i.side = e.side AND i.k = e.child_key AND i.kind = 'system-implementation'
    UNION ALL
    SELECT r.side, NULL, r.doc:"system-implementation" FROM roots r WHERE IS_OBJECT(r.doc:"system-implementation")
),
components AS (
    SELECT i.side, c.k, c.node_uuid, c.doc FROM implementations i
    JOIN edges e ON e.side = i.side AND e.parent_key = i.k
    JOIN nodes c ON c.side = e.side AND c.k = e.child_key AND c.kind = 'components'
    UNION ALL
    SELECT i.side, NULL, NULL, v.value FROM implementations i, LATERAL FLATTEN(INPUT => i.doc:components) v
    WHERE IS_OBJECT(v.value)
),
component_rows AS (
    SELECT c.side, c.k, c.node_uuid, LOWER(AS_VARCHAR(c.doc:uuid)) AS component_uuid,
           AS_VARCHAR(c.doc:type) AS component_type, AS_VARCHAR(c.doc:title) AS component_title,
           p.package_field, p.source_id
    FROM components c LEFT JOIN package_refs p ON p.side = c.side AND
      ((c.k IS NOT NULL AND c.k = p.component_key)
       OR (c.k IS NULL AND LOWER(AS_VARCHAR(c.doc:uuid)) = p.expected_uuid))
),
-- Report all observed reference fields separately so a missing match remains inspectable.
source_fields AS (
    SELECT side, ARRAY_AGG(DISTINCT field_name) WITHIN GROUP (ORDER BY field_name) AS allocation_ref_fields
    FROM allocation_refs GROUP BY side
)
SELECT s.side, s.package_id, s.allocation_id, COALESCE(r.roots_found, 0) AS saved_ssp_roots,
       c.component_uuid, c.component_type, c.component_title, c.package_field, c.source_id AS component_source_content_id,
       a.field_name AS matching_allocation_field, a.ref_id AS matching_reference_id,
       f.allocation_ref_fields,
       CASE WHEN s.package_id IS NULL THEN 'CHECK_PACKAGE_COUNT'
            WHEN s.allocation_id IS NULL THEN 'CHECK_ALLOCATION_COUNT'
            WHEN s.allocation_rows = 0 THEN 'RAW_ALLOCATION_MISSING'
            WHEN s.owner_ok <> 1 THEN 'CHECK_ALLOCATION_OWNER_OR_CONTROL'
            WHEN s.distinct_source_versions <> 1 THEN 'CHECK_MULTIPLE_RAW_ALLOCATION_VERSIONS'
            WHEN COALESCE(r.roots_found, 0) <> 1 THEN 'CHECK_SSP_ROOT_COUNT'
            WHEN c.side IS NULL THEN 'NO_ROOTED_SAVED_COMPONENT'
            WHEN c.component_uuid IS NULL OR NOT REGEXP_LIKE(c.component_uuid,
                  '[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}')
                 OR (c.node_uuid IS NOT NULL AND c.node_uuid <> c.component_uuid) THEN 'CHECK_COMPONENT_PAYLOAD_UUID'
            WHEN a.ref_id IS NULL THEN 'PACKAGE_COMPONENT_ONLY'
            ELSE 'ID_MATCH_CONFIRM_ARCHER_FIELD_MEANING' END AS evidence
FROM scope s LEFT JOIN root_counts r ON r.side = s.side
LEFT JOIN component_rows c ON c.side = s.side
LEFT JOIN allocation_refs a ON a.side = s.side AND (a.ref_id = c.source_id OR LOWER(a.ref_id) = c.component_uuid)
LEFT JOIN source_fields f ON f.side = s.side
ORDER BY s.side, c.component_type, c.component_title, c.component_uuid, c.package_field, a.field_name;

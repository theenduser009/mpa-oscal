-- Snowflake DEV. Run the whole SELECT. One row per package, six fields in RAW_COMPONENT_INPUTS.
-- SOURCE_STATUS evaluates Archer references. STORAGE_STATUS locates the saved SSP objects.
WITH targets(side, package_name) AS (
    SELECT * FROM VALUES
        ('consumer', 'RAY-CUI-ORION-TENS 179 Subnet-TUC'),
        ('provider', 'CORP_CUI_Enterprise Auditing and Accountability (AU)_CCP')
),
raw_packages AS (
    SELECT CONTENT_ID::VARCHAR AS package_id, TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW
),
identities AS (
    SELECT t.side, COUNT(DISTINCT p.package_id) AS matches,
           IFF(COUNT(DISTINCT p.package_id) = 1, MIN(p.package_id), NULL) AS package_id
    FROM targets t LEFT JOIN raw_packages p
      ON UPPER(REGEXP_REPLACE(TRIM(p.doc:AUTHORIZATION_PACKAGE_NAME::VARCHAR), '[ _]+', ' ')) =
         UPPER(REGEXP_REPLACE(TRIM(t.package_name), '[ _]+', ' '))
    GROUP BY t.side
),
fields(field_name) AS (
    SELECT * FROM VALUES ('SUBSYSTEMS'), ('SOFTWARE'), ('HARDWARE'), ('INTERCONNECTIONS'),
        ('INTERCONNECTIONS_CONNECTING_INFORMATION_SYSTEM'), ('SAP_INTAKE_FORM_INTERCONNECTIONS')
),
field_versions AS (
    SELECT DISTINCT i.side, f.field_name, GET(p.doc, f.field_name) AS val,
        CASE WHEN i.package_id IS NULL THEN 'PACKAGE_UNRESOLVED'
             WHEN NOT COALESCE(IS_OBJECT(p.doc), FALSE) THEN 'BAD_PACKAGE_JSON'
             WHEN val IS NULL THEN 'MISSING'
             WHEN IS_NULL_VALUE(val) THEN 'NULL'
             WHEN ARRAY_SIZE(AS_ARRAY(val)) = 0 THEN 'EMPTY_ARRAY'
             WHEN ARRAY_SIZE(OBJECT_KEYS(AS_OBJECT(val))) = 0 THEN 'EMPTY_OBJECT'
             WHEN AS_VARCHAR(val) = '' THEN 'EMPTY_STRING'
             ELSE 'POPULATED' END AS shape
    FROM identities i CROSS JOIN fields f LEFT JOIN raw_packages p ON p.package_id = i.package_id
),
-- The mapper accepts a scalar ID, {ContentId: scalar}, or a list of either.
-- A boolean, nested collection, absent ContentId, or blank/nonfinite ID is invalid.
members AS (
    SELECT v.side, v.field_name, v.shape, v.val,
           IFF(IS_OBJECT(x.value), x.value:ContentId, x.value) AS raw_id,
           REGEXP_REPLACE(raw_id::VARCHAR, '^[[:space:]]+|[[:space:]]+$', '') AS trimmed_id,
           IFF(v.shape = 'POPULATED' AND TYPEOF(raw_id) IN ('VARCHAR','INTEGER','DECIMAL','DOUBLE')
               AND LOWER(trimmed_id) NOT IN ('','nan','inf','+inf','-inf'), trimmed_id, NULL) AS source_id
    FROM field_versions v, LATERAL FLATTEN(INPUT => TO_ARRAY(v.val), OUTER => TRUE) x
),
by_field AS (
    SELECT side, field_name, COUNT(DISTINCT TO_JSON(ARRAY_CONSTRUCT(shape, val))) AS versions,
           COUNT_IF(shape = 'POPULATED' AND source_id IS NULL) AS invalid_members,
           ARRAY_AGG(DISTINCT shape) WITHIN GROUP (ORDER BY shape) AS shapes,
           ARRAY_AGG(DISTINCT source_id) WITHIN GROUP (ORDER BY source_id) AS ids,
           MAX(IFF(shape = 'BAD_PACKAGE_JSON', 1, 0)) AS bad_json
    FROM members GROUP BY side, field_name
),
inputs AS (
    SELECT side, MAX(versions) AS max_versions, MAX(bad_json) AS bad_json,
           SUM(COALESCE(invalid_members, 0)) AS invalid_members, MAX(ARRAY_SIZE(ids)) AS max_ids,
           OBJECT_AGG(field_name, OBJECT_CONSTRUCT('shape',shapes, 'content_ids',ids,
                      'invalid_members',COALESCE(invalid_members,0), 'versions',versions)) AS raw_component_inputs
    FROM by_field GROUP BY side
),
nodes AS (
    SELECT i.side, d.PK_OSCAL_SSP_ELEMENT_HASH AS k, LOWER(d.OSCAL_UUID) AS u,
           d.ELEMENT_TYPE AS kind, d.METADATA_JSON AS doc
    FROM identities i JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.DIM_OSCAL_SSP_ELEMENT d
      ON d.SOURCE_RECORD_ID::VARCHAR = i.package_id
    WHERE d.SOURCE_SYSTEM_NAME = 'ARCHER' AND d.SOURCE_TABLE_NAME = 'ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW'
      AND d.ELEMENT_TYPE IN ('system-security-plan','system-implementation','components')
),
edges AS (
    SELECT DISTINCT p.side, p.k AS parent_key, c.k AS child_key
    FROM nodes p JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.FACT_OSCAL_SSP_DEPENDENCY f
      ON f.FK_SOURCE_ELEMENT_HASH = p.k AND LOWER(f.SOURCE_OSCAL_UUID) = p.u
    JOIN nodes c ON c.side = p.side AND c.k = f.FK_TARGET_ELEMENT_HASH AND LOWER(f.TARGET_OSCAL_UUID) = c.u
    WHERE f.DEPENDENCY_TYPE IN ('CONTAINS','parent_of')
      AND ((p.kind = 'system-security-plan' AND c.kind = 'system-implementation')
        OR (p.kind = 'system-implementation' AND c.kind = 'components'))
),
implementations AS (
    SELECT n.side, n.k, n.doc, e.child_key IS NOT NULL AS rooted, FALSE AS inline_impl
    FROM nodes n LEFT JOIN (SELECT DISTINCT side, child_key FROM edges) e ON e.side = n.side AND e.child_key = n.k
    WHERE n.kind = 'system-implementation'
    UNION ALL
    SELECT side, NULL, doc:"system-implementation", TRUE, TRUE
    FROM nodes WHERE kind = 'system-security-plan' AND IS_OBJECT(doc:"system-implementation")
),
inline_counts AS (
    SELECT m.side, COUNT(*) AS any_inline_components, COUNT_IF(m.rooted) AS rooted_inline_components
    FROM implementations m, LATERAL FLATTEN(INPUT => AS_ARRAY(m.doc:components)) v
    WHERE IS_OBJECT(v.value) GROUP BY m.side
),
dim_stats AS (
    SELECT side, COUNT_IF(kind = 'system-security-plan') AS roots,
           COUNT_IF(kind = 'system-implementation') AS impls, COUNT_IF(kind = 'components') AS components
    FROM nodes GROUP BY side
),
impl_stats AS (
    SELECT side, COUNT_IF(rooted AND NOT inline_impl) AS linked_impls, COUNT_IF(inline_impl) AS inline_impls
    FROM implementations GROUP BY side
),
link_stats AS (
    SELECT m.side, COUNT(DISTINCT e.child_key) AS linked_components FROM implementations m
    JOIN edges e ON e.side = m.side AND e.parent_key = m.k WHERE m.rooted GROUP BY m.side
),
counts AS (
    SELECT i.side, i.matches, i.package_id, COALESCE(d.roots,0) AS roots, COALESCE(d.impls,0) AS dim_impls,
           COALESCE(d.components,0) AS dim_components, COALESCE(m.linked_impls,0) AS linked_impls,
           COALESCE(m.inline_impls,0) AS inline_impls, COALESCE(l.linked_components,0) AS linked_components,
           COALESCE(c.any_inline_components,0) AS any_inline_components,
           COALESCE(c.rooted_inline_components,0) AS rooted_inline_components
    FROM identities i LEFT JOIN dim_stats d ON d.side = i.side LEFT JOIN impl_stats m ON m.side = i.side
    LEFT JOIN link_stats l ON l.side = i.side LEFT JOIN inline_counts c ON c.side = i.side
)
SELECT c.side, c.package_id,
    CASE WHEN c.matches <> 1 THEN 'CHECK_PACKAGE_NAME_MATCH_COUNT'
         WHEN s.bad_json > 0 THEN 'CHECK_RAW_PACKAGE_JSON'
         WHEN s.max_versions > 1 THEN 'CHECK_MULTIPLE_RAW_FIELD_VERSIONS'
         WHEN s.invalid_members > 0 THEN 'CHECK_INVALID_REFERENCE_SHAPE'
         WHEN s.max_ids = 0 THEN 'NO_COMPONENT_REFERENCES_IN_SIX_RAW_FIELDS'
         ELSE 'RAW_COMPONENT_REFERENCES_PRESENT' END AS source_status,
    CASE WHEN c.matches <> 1 THEN 'PACKAGE_UNRESOLVED'
         WHEN c.roots <> 1 THEN 'CHECK_SSP_ROOT_COUNT'
         WHEN c.linked_components + c.rooted_inline_components > 0 THEN 'ROOTED_COMPONENTS_PRESENT'
         WHEN c.dim_impls > 0 AND c.linked_impls + c.inline_impls = 0 THEN 'MISSING_ROOT_TO_IMPLEMENTATION_EDGE'
         WHEN c.dim_components + c.any_inline_components > 0 THEN 'SAVED_COMPONENTS_WITHOUT_ROOTED_PATH'
         WHEN c.dim_impls + c.inline_impls = 0 THEN 'NO_SAVED_SYSTEM_IMPLEMENTATION_OR_COMPONENTS'
         ELSE 'IMPLEMENTATION_PRESENT_WITHOUT_SAVED_COMPONENTS' END AS storage_status,
    CASE
        WHEN source_status LIKE 'CHECK%' THEN 'Inspect the RAW field shapes or versions before selecting a source record.'
        WHEN storage_status = 'ROOTED_COMPONENTS_PRESENT' THEN 'Use the allocation field to verify the implementing component.'
        WHEN storage_status IN ('MISSING_ROOT_TO_IMPLEMENTATION_EDGE','SAVED_COMPONENTS_WITHOUT_ROOTED_PATH')
            THEN 'Trace the saved parent keys from the SSP root through system-implementation to each component.'
        WHEN storage_status IN ('CHECK_SSP_ROOT_COUNT','PACKAGE_UNRESOLVED') THEN 'Verify the saved package root.'
        WHEN source_status = 'NO_COMPONENT_REFERENCES_IN_SIX_RAW_FIELDS'
            THEN 'Identify the system or service responsible for Audit Logs and its Archer source record before creating a component.'
        ELSE 'Preview the component mapping with these RAW reference IDs, then compare its nodes and parent edges to the saved graph.'
    END AS next_action,
    s.raw_component_inputs, c.dim_impls, c.linked_impls, c.inline_impls, c.dim_components,
    c.linked_components, c.any_inline_components, c.rooted_inline_components, c.roots, c.matches AS package_name_matches
FROM counts c JOIN inputs s ON s.side = c.side
ORDER BY c.side;

-- Run this single read-only SELECT in Snowflake DEV. It returns one row per package.
-- FIRST_GAP locates the first missing step from each saved requirement to its UUID.
-- UUID_PRESENT describes one side. Use CHECK_OSCAL_INHERITANCE.sql for the cross-package match.
WITH RECURSIVE
expected(side, package_name) AS (
    SELECT * FROM VALUES
        ('consumer', 'RAY-CUI-ORION-TENS 179 Subnet-TUC'),
        ('provider', 'CORP_CUI_Enterprise Auditing and Accountability (AU)_CCP')
),
raw_packages AS (
    SELECT CONTENT_ID::VARCHAR AS package_id,
           TRY_PARSE_JSON(CURATED_JSON::VARCHAR):AUTHORIZATION_PACKAGE_NAME::VARCHAR AS name
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW
),
packages AS (
    SELECT DISTINCT e.side, p.package_id
    FROM raw_packages p JOIN expected e
      ON UPPER(REGEXP_REPLACE(TRIM(p.name), '[ _]+', ' ')) =
         UPPER(REGEXP_REPLACE(TRIM(e.package_name), '[ _]+', ' '))
),
raw_controls AS (
    SELECT CONTENT_ID::VARCHAR AS allocation_id, TRY_PARSE_JSON(CURATED_JSON::VARCHAR) AS doc
    FROM RTX_RAW_DEV.ES_ESC_GRC.ARCHER_CONTENT_ALLOCATED_CONTROLS_CONTROL_RAW
),
allocation_versions AS (
    SELECT a.allocation_id, TRIM(a.doc:CONTROL_NUMBER::VARCHAR) AS control_number,
           a.doc:AUTHORIZATION_PACKAGE AS owners
    FROM raw_controls a
),
allocations AS (
    SELECT DISTINCT p.side, p.package_id, a.allocation_id
    FROM allocation_versions a, LATERAL FLATTEN(INPUT => TO_ARRAY(a.owners)) f, packages p
    WHERE a.control_number = '03.03.01'
      AND COALESCE(GET(AS_OBJECT(f.value), 'ContentId')::VARCHAR,
                   AS_VARCHAR(f.value), AS_INTEGER(f.value)::VARCHAR) = p.package_id
      AND (GET(AS_OBJECT(f.value), 'LevelId') IS NULL OR f.value:LevelId::VARCHAR = '353')
      AND (GET(AS_OBJECT(f.value), 'ModuleId') IS NULL OR f.value:ModuleId::VARCHAR = '547')
),
allocation_identity AS (
    SELECT a.allocation_id, COUNT(DISTINCT TO_JSON(ARRAY_CONSTRUCT(a.control_number, a.owners))) AS versions,
           MAX(ARRAY_SIZE(TO_ARRAY(a.owners))) AS owner_entries
    FROM allocation_versions a WHERE a.allocation_id IN (SELECT allocation_id FROM allocations)
    GROUP BY a.allocation_id
),
-- Only these OSCAL parent/child combinations can establish this relationship.
members(parent_kind, child_kind, child_path) AS (
    SELECT * FROM VALUES
        ('system-security-plan', 'control-implementation', 'control-implementation'),
        ('control-implementation', 'implemented-requirements', 'implemented-requirements[]'),
        ('implemented-requirements', 'props', 'props[]'),
        ('implemented-requirements', 'statements', 'statements[]'),
        ('implemented-requirements', 'by-components', 'by-components[]'),
        ('statements', 'by-components', 'by-components[]'),
        ('by-components', 'inherited', 'inherited[]'),
        ('by-components', 'export', 'export'),
        ('export', 'provided', 'provided[]')
),
nodes AS (
    SELECT p.side, p.package_id, d.PK_OSCAL_SSP_ELEMENT_HASH AS k,
           d.ELEMENT_TYPE AS kind, d.OSCAL_UUID::VARCHAR AS node_uuid, d.METADATA_JSON AS doc
    FROM packages p JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.DIM_OSCAL_SSP_ELEMENT d
      ON d.SOURCE_RECORD_ID::VARCHAR = p.package_id
    WHERE d.SOURCE_SYSTEM_NAME = 'ARCHER'
      AND d.SOURCE_TABLE_NAME = 'ARCHER_CONTENT_AUTHORIZATION_PACKAGE_RAW'
),
edges AS (
    SELECT parent.side, parent.package_id, parent.k AS parent_key, child.k AS child_key,
           child.kind, child.node_uuid, child.doc, m.child_path
    FROM nodes parent
    JOIN RTX_ENTERPRISESERVICES_DEV.ES_ESC_GRC_CURATED.FACT_OSCAL_SSP_DEPENDENCY f
      ON f.DEPENDENCY_TYPE IN ('CONTAINS', 'parent_of') AND f.FK_SOURCE_ELEMENT_HASH = parent.k
     AND LOWER(f.SOURCE_OSCAL_UUID) = LOWER(parent.node_uuid)
    JOIN nodes child
      ON f.FK_TARGET_ELEMENT_HASH = child.k AND LOWER(f.TARGET_OSCAL_UUID) = LOWER(child.node_uuid)
     AND child.side = parent.side AND child.package_id = parent.package_id
    JOIN members m ON m.parent_kind = parent.kind AND m.child_kind = child.kind
),
-- The finite hierarchy above bounds the walk. Separate saved nodes retain their
-- DIM hash in the address so a sibling requirement or statement cannot match.
walk(side, package_id, k, kind, node_uuid, doc, addr, shape) AS (
    SELECT side, package_id, k, kind, node_uuid, doc, HEX_ENCODE(k)::VARCHAR, kind::VARCHAR
    FROM nodes WHERE kind = 'system-security-plan'
    UNION ALL
    SELECT e.side, e.package_id, e.child_key, e.kind, e.node_uuid, e.doc,
           w.addr || '.' || e.kind || '@' || HEX_ENCODE(e.child_key), w.shape || '.' || e.child_path
    FROM walk w JOIN edges e
      ON w.side = e.side AND w.package_id = e.package_id AND w.k = e.parent_key
),
-- Saved metadata may also keep nested OSCAL objects inline. Preserve each array
-- position in the address; replace only numeric indexes in the structural path.
inline_objects AS (
    SELECT w.side, w.package_id, w.addr, w.shape, x.value AS doc,
           LTRIM(REPLACE(REGEXP_REPLACE(x.path, $$\[['"]([a-z][a-z0-9-]*)['"]\]$$,
                                       $$.\1$$), '..', '.'), '.') AS relative_path
    FROM walk w, LATERAL FLATTEN(INPUT => w.doc, RECURSIVE => TRUE) x
    WHERE IS_OBJECT(x.value)
),
objects AS (
    SELECT side, package_id, addr, shape, doc,
           -- Only a document root receives its DIM UUID during export. A provided
           -- entry must publish its own UUID in its payload.
           IFF(LOWER(AS_VARCHAR(doc:uuid)) = LOWER(node_uuid), LOWER(node_uuid), NULL) AS object_uuid
    FROM walk
    UNION ALL
    SELECT side, package_id, addr || '.' || relative_path,
           shape || '.' || REGEXP_REPLACE(relative_path, $$\[[0-9]+\]$$, '[]'), doc,
           LOWER(AS_VARCHAR(doc:uuid))
    FROM inline_objects
),
requirements AS (
    SELECT * FROM objects
    WHERE shape = 'system-security-plan.control-implementation.implemented-requirements[]'
),
claims AS (
    SELECT r.side, r.package_id, r.addr, r.doc:"control-id"::VARCHAR AS control_id,
           AS_VARCHAR(p.doc:value) AS allocation_id
    FROM requirements r JOIN objects p
      ON p.side = r.side AND p.package_id = r.package_id
     AND STARTSWITH(p.addr, r.addr || '.') AND p.shape = r.shape || '.props[]'
    WHERE p.doc:name::VARCHAR = 'archer-content-id' AND p.doc:ns IS NULL
),
scoped_requirements AS (
    SELECT c.side, c.package_id, c.addr, c.control_id,
           -- The mapper may store the same unnamespaced allocation ID inline
           -- and as a separate prop node. Conflicting or empty claims stay open.
           COUNT(DISTINCT c.allocation_id) + MAX(IFF(c.allocation_id IS NULL, 1, 0)) AS provenance_values
    FROM claims c LEFT JOIN allocations a
      ON a.side = c.side AND a.package_id = c.package_id AND a.allocation_id = c.allocation_id
    GROUP BY c.side, c.package_id, c.addr, c.control_id
    HAVING COUNT(a.allocation_id) > 0
),
package_stats AS (
    SELECT side, COUNT(*) AS packages_found, MIN(package_id) AS package_id FROM packages GROUP BY side
),
allocation_stats AS (
    SELECT a.side, COUNT(*) AS allocations_found, MIN(a.allocation_id) AS allocation_id,
           MAX(IFF(i.versions = 1 AND i.owner_entries = 1, 0, 1)) AS ownership_conflict
    FROM allocations a JOIN allocation_identity i ON i.allocation_id = a.allocation_id GROUP BY a.side
),
root_stats AS (
    SELECT side, COUNT(*) AS roots FROM nodes WHERE kind = 'system-security-plan' GROUP BY side
),
requirement_stats AS (
    SELECT side, COUNT(*) AS linked_requirements, MAX(provenance_values) AS props,
           MIN(control_id) AS saved_control_id
    FROM scoped_requirements GROUP BY side
),
scopes AS (
    SELECT e.side, p.package_id, a.allocation_id, r.saved_control_id,
           CASE
               WHEN COALESCE(p.packages_found, 0) <> 1 THEN 'CHECK_PACKAGE_COUNT'
               WHEN COALESCE(a.allocations_found, 0) <> 1 OR a.ownership_conflict <> 0 THEN 'CHECK_ALLOCATION'
               WHEN COALESCE(s.roots, 0) <> 1 THEN 'CHECK_SSP_ROOT'
               WHEN COALESCE(r.linked_requirements, 0) <> 1 OR r.props <> 1 THEN 'CHECK_REQUIREMENT'
               ELSE 'READY'
           END AS scope_status
    FROM expected e
    LEFT JOIN package_stats p ON p.side = e.side
    LEFT JOIN allocation_stats a ON a.side = e.side
    LEFT JOIN root_stats s ON s.side = e.side
    LEFT JOIN requirement_stats r ON r.side = e.side
),
-- Each observed object must belong to this exact implemented requirement.
observed AS (
    SELECT r.side, o.addr,
           SUBSTR(o.shape, LENGTH(q.shape) + 2) AS relative_path,
           o.doc, o.object_uuid
    FROM scopes s
    JOIN scoped_requirements r ON r.side = s.side AND s.scope_status = 'READY'
    JOIN requirements q ON q.side = r.side AND q.package_id = r.package_id AND q.addr = r.addr
    JOIN objects o ON o.side = q.side AND o.package_id = q.package_id
                  AND STARTSWITH(o.addr, q.addr || '.')
),
native AS (
    SELECT side, addr, relative_path, doc, object_uuid,
           REGEXP_REPLACE(relative_path, $$^statements\[\]\.$$, '') AS component_path
    FROM observed
),
entries AS (
    SELECT side, addr, relative_path, component_path,
           CASE component_path
               WHEN 'by-components[].inherited[]' THEN LOWER(AS_VARCHAR(doc:"provided-uuid"))
               WHEN 'by-components[].export.provided[]' THEN object_uuid
           END AS implementation_ref
    FROM native
),
counts AS (
    SELECT s.side, s.scope_status, s.package_id, s.allocation_id, s.saved_control_id,
           COUNT(DISTINCT IFF(n.relative_path = 'by-components[]', n.addr, NULL)) AS direct_components,
           COUNT(DISTINCT IFF(n.relative_path = 'statements[].by-components[]', n.addr, NULL)) AS statement_components,
           COUNT(DISTINCT IFF(n.component_path = 'by-components[].inherited[]', n.addr, NULL)) AS inherited_entries,
           COUNT(DISTINCT IFF(n.component_path = 'by-components[].export', n.addr, NULL)) AS export_objects,
           COUNT(DISTINCT IFF(n.component_path = 'by-components[].export.provided[]', n.addr, NULL)) AS provided_entries,
           COUNT(DISTINCT IFF(
               n.component_path = IFF(s.side = 'consumer','by-components[].inherited[]','by-components[].export.provided[]')
               AND REGEXP_LIKE(n.implementation_ref, '[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'),
               n.addr, NULL)) AS entries_with_valid_uuid,
           ARRAY_COMPACT(ARRAY_AGG(DISTINCT IFF(
               n.component_path = IFF(s.side = 'consumer','by-components[].inherited[]','by-components[].export.provided[]'),
               n.implementation_ref, NULL))) AS stored_uuids
    FROM scopes s LEFT JOIN entries n ON n.side = s.side
    GROUP BY s.side, s.scope_status, s.package_id, s.allocation_id, s.saved_control_id
)
SELECT side,
       CASE
           WHEN scope_status <> 'READY' THEN scope_status
           WHEN direct_components + statement_components = 0 THEN 'NO_BY_COMPONENT'
           WHEN side = 'consumer' AND inherited_entries = 0 THEN 'NO_INHERITED_ENTRY'
           WHEN side = 'provider' AND export_objects = 0 THEN 'NO_EXPORT'
           WHEN side = 'provider' AND provided_entries = 0 THEN 'NO_PROVIDED_ENTRY'
           WHEN entries_with_valid_uuid = 0 THEN 'NO_VALID_UUID'
           WHEN entries_with_valid_uuid < IFF(side = 'consumer', inherited_entries, provided_entries)
               THEN 'SOME_ENTRIES_LACK_VALID_UUID'
           ELSE 'UUID_PRESENT'
       END AS first_gap,
       IFF(scope_status = 'READY', package_id, NULL) AS package_id,
       IFF(scope_status = 'READY', allocation_id, NULL) AS allocation_id,
       IFF(scope_status = 'READY', saved_control_id, NULL) AS saved_control_id,
       IFF(scope_status = 'READY', direct_components, NULL) AS direct_by_components,
       IFF(scope_status = 'READY', statement_components, NULL) AS statement_by_components,
       IFF(scope_status = 'READY', inherited_entries, NULL) AS inherited_entries,
       IFF(scope_status = 'READY', export_objects, NULL) AS export_objects,
       IFF(scope_status = 'READY', provided_entries, NULL) AS provided_entries,
       IFF(scope_status = 'READY', entries_with_valid_uuid, NULL) AS entries_with_valid_uuid,
       IFF(scope_status = 'READY', stored_uuids, NULL) AS stored_uuids
FROM counts ORDER BY side;

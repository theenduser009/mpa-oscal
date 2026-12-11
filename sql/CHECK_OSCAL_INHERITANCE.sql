-- Run this single read-only SELECT in Snowflake DEV. It returns one row.
-- A UUID edge connects the scoped consumer inherited entry to a provider export.
-- This check does not validate entire SSPs, components, leveraged authorizations,
-- or the identity of the Archer source field. Keep those checks separate.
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
native_entries AS (
    SELECT o.side, o.package_id, o.addr,
           IFF(o.side = 'consumer', LOWER(AS_VARCHAR(o.doc:"provided-uuid")), o.object_uuid) AS provided_uuid
    FROM objects o WHERE (o.shape IN (
        'system-security-plan.control-implementation.implemented-requirements[].by-components[].inherited[]',
        'system-security-plan.control-implementation.implemented-requirements[].statements[].by-components[].inherited[]'
    ) AND o.side = 'consumer')
       OR (o.shape IN (
        'system-security-plan.control-implementation.implemented-requirements[].by-components[].export.provided[]',
        'system-security-plan.control-implementation.implemented-requirements[].statements[].by-components[].export.provided[]'
    ) AND o.side = 'provider')
),
scoped_entries AS (
    SELECT n.* FROM native_entries n JOIN scoped_requirements r
      ON n.side = r.side AND n.package_id = r.package_id AND STARTSWITH(n.addr, r.addr || '.')
),
provider_uuids AS (
    SELECT package_id, provided_uuid, COUNT(*) AS occurrences
    FROM native_entries WHERE side = 'provider' GROUP BY package_id, provided_uuid
),
matches AS (
    SELECT DISTINCT c.provided_uuid, u.occurrences
    FROM scoped_entries c JOIN scoped_entries p ON c.side = 'consumer' AND p.side = 'provider'
         AND c.provided_uuid = p.provided_uuid
    JOIN provider_uuids u ON u.package_id = p.package_id AND u.provided_uuid = p.provided_uuid
    WHERE REGEXP_LIKE(c.provided_uuid,
          '[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}')
),
match_stats AS (
    SELECT COALESCE(COUNT_IF(occurrences > 1), 0) AS repeated,
           COALESCE(COUNT_IF(occurrences = 1), 0) AS unique_matches,
           ARRAY_COMPACT(ARRAY_AGG(IFF(occurrences = 1, provided_uuid, NULL))) AS matched_uuids
    FROM matches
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
entry_stats AS (
    SELECT side, COUNT(*) AS entry_count, ARRAY_AGG(DISTINCT provided_uuid) AS provided_uuids
    FROM scoped_entries GROUP BY side
),
side_stats AS (
    SELECT e.side, COALESCE(p.packages_found, 0) AS packages_found,
           IFF(p.packages_found = 1, p.package_id, NULL) AS package_id,
           COALESCE(a.allocations_found, 0) AS allocations_found,
           IFF(a.allocations_found = 1, a.allocation_id, NULL) AS allocation_id,
           COALESCE(a.ownership_conflict, 0) AS ownership_conflict,
           COALESCE(s.roots, 0) AS roots, COALESCE(r.linked_requirements, 0) AS linked_requirements,
           COALESCE(r.props, 0) AS props, r.saved_control_id, COALESCE(n.entry_count, 0) AS entry_count,
           COALESCE(n.provided_uuids, ARRAY_CONSTRUCT()) AS provided_uuids
    FROM expected e LEFT JOIN package_stats p ON p.side = e.side
    LEFT JOIN allocation_stats a ON a.side = e.side LEFT JOIN root_stats s ON s.side = e.side
    LEFT JOIN requirement_stats r ON r.side = e.side LEFT JOIN entry_stats n ON n.side = e.side
),
comparison AS (
    SELECT CASE
        WHEN c.packages_found = 0 OR p.packages_found = 0 THEN 'PACKAGE_NAME_MISSING'
        WHEN c.packages_found <> 1 OR p.packages_found <> 1 OR c.package_id = p.package_id THEN 'AMBIGUOUS_PACKAGE'
        WHEN c.allocations_found = 0 OR p.allocations_found = 0 THEN 'RAW_ALLOCATION_MISSING'
        WHEN c.allocations_found <> 1 OR p.allocations_found <> 1 OR c.ownership_conflict + p.ownership_conflict > 0
          OR c.allocation_id = p.allocation_id THEN 'AMBIGUOUS_RAW_ALLOCATION'
        WHEN c.roots = 0 OR p.roots = 0 THEN 'SAVED_SSP_MISSING'
        WHEN c.roots <> 1 OR p.roots <> 1 THEN 'AMBIGUOUS_SSP_ROOT'
        WHEN c.linked_requirements = 0 OR p.linked_requirements = 0 THEN 'ROOTED_ALLOCATION_REQUIREMENT_MISSING'
        WHEN c.linked_requirements <> 1 OR p.linked_requirements <> 1 OR c.props <> 1 OR p.props <> 1
          THEN 'AMBIGUOUS_REQUIREMENT_PROVENANCE'
        WHEN c.entry_count = 0 THEN 'CONSUMER_INHERITED_ENTRY_MISSING'
        WHEN p.entry_count = 0 THEN 'PROVIDER_EXPORT_PROVIDED_MISSING'
        WHEN m.repeated > 0 THEN 'AMBIGUOUS_PROVIDER_UUID'
        WHEN m.unique_matches > 0 THEN 'SCOPED_NATIVE_UUID_EDGE_FOUND'
        ELSE 'NO_MATCHING_PROVIDED_UUID' END AS result,
        c.package_id AS consumer_package_id, c.allocation_id AS consumer_allocation_id,
        p.package_id AS provider_package_id, p.allocation_id AS provider_allocation_id,
        c.saved_control_id AS consumer_saved_control, p.saved_control_id AS provider_saved_control,
        c.provided_uuids AS consumer_provided_uuid_refs, p.provided_uuids AS provider_offered_uuids,
        m.matched_uuids,
        OBJECT_CONSTRUCT('packages', c.packages_found, 'allocations', c.allocations_found, 'roots', c.roots,
                         'requirements', c.linked_requirements, 'inherited_entries', c.entry_count) AS consumer_counts,
        OBJECT_CONSTRUCT('packages', p.packages_found, 'allocations', p.allocations_found, 'roots', p.roots,
                         'requirements', p.linked_requirements, 'provided_entries', p.entry_count) AS provider_counts
    FROM side_stats c CROSS JOIN side_stats p CROSS JOIN match_stats m WHERE c.side = 'consumer' AND p.side = 'provider'
)
SELECT comparison.*,
       CASE WHEN result IN ('PACKAGE_NAME_MISSING', 'AMBIGUOUS_PACKAGE', 'RAW_ALLOCATION_MISSING', 'AMBIGUOUS_RAW_ALLOCATION')
                 THEN 'Confirm each exact DEV package name and unique allocation Content ID.'
            WHEN result IN ('SAVED_SSP_MISSING', 'AMBIGUOUS_SSP_ROOT', 'ROOTED_ALLOCATION_REQUIREMENT_MISSING', 'AMBIGUOUS_REQUIREMENT_PROVENANCE')
                 THEN 'Check saved SSP roots, containment edges and the allocation provenance on each requirement.'
            WHEN result = 'SCOPED_NATIVE_UUID_EDGE_FOUND'
                 THEN 'Check the Archer source reference, component bindings and leveraged authorization before accepting end-to-end inheritance.'
            ELSE 'Inspect the consumer inherited entries and provider export.provided entries for these two requirements.' END AS next_action
FROM comparison;

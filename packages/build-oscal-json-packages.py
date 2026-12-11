# Add qa-receipt.json from the previous export ZIP to the mapper notebook’s Files.
# Copy this file into one Snowflake DEV Python cell and run it.
# Read-only export for the seven OSCAL models. Downloads saved data plus a QA receipt.
# Includes the selected Catalog edition, the standalone Control Standard and standards referenced by the saved SSPs.


from collections import defaultdict
from decimal import Decimal
import json
import re
import uuid


# Model and source aliases identify the export route. The notebook supplies its storage bindings.
_EXPORT_ROUTE_KEYS = {
    "catalog": ("source-two-source", "CATALOG", "edition"),
    "profile": ("source-one", "PROFILE", "package"),
    "system-security-plan": ("source-one", "SSP", "package"),
    "component-definition": ("source-two-control-standards", "COMPONENT_DEFINITION", "control-standard"),
    "assessment-plan": ("source-one", "SECURITY_ASSESSMENT_PLAN", "package"),
    "assessment-results": ("source-one", "ASSESSMENT_RESULTS", "package"),
    "plan-of-action-and-milestones": ("source-one", "POAM", "package"),
}


def _public_export_scope():
    """Use the previous export receipt to repeat its local selection."""
    from pathlib import Path

    path = Path("qa-receipt.json")
    if not path.is_file() and globals().get("ROUTES_CONFIG_FILE"):
        path = Path(ROUTES_CONFIG_FILE).with_name("qa-receipt.json")
    if not path.is_file():
        raise FileNotFoundError("Add qa-receipt.json from the previous export ZIP to this notebook's Files, then rerun this cell.")
    with path.open(encoding="utf-8-sig") as handle:
        receipt = json.load(handle)

    def record_id(value):
        if not isinstance(value, (str, int)) or not re.fullmatch(r"[1-9][0-9]*", str(value)):
            raise ValueError("The export receipt contains an invalid source record ID.")
        return str(value)

    packages = receipt.get("selected_package_ids")
    inventory = receipt.get("inventory")
    if not isinstance(packages, list) or not packages or not isinstance(inventory, list):
        raise ValueError("Use qa-receipt.json from the export ZIP. It must include selected_package_ids and inventory.")
    edition_ids = [record_id(row["source_record_id"]) for row in inventory
                   if row.get("scope") == "edition" and row.get("model") == "catalog"]
    standard_ids = [record_id(row["source_record_id"]) for row in inventory
                    if row.get("scope") == "control-standard" and row.get("model") == "component-definition"]
    if len(edition_ids) != 1 or not standard_ids:
        raise ValueError("The receipt must identify one Catalog edition and the standalone Control Standard.")
    # The exporter records the standalone standard first, then adds standards referenced by SSPs.
    roots = {"edition": edition_ids[0], "control-standard": standard_ids[0]}
    return list(dict.fromkeys(record_id(value) for value in packages)), roots


def _public_export_routes():
    routes = globals().get("ROUTES")
    if routes is None:
        config_path = globals().get("ROUTES_CONFIG_FILE", "routes_config.json")
        with open(config_path, encoding="utf-8-sig") as handle:
            config = json.load(handle, object_pairs_hook=_unique_members)
        routes = {}
        for entry in config["routes"]:
            key = (entry["source_key"], entry["model"])
            if key in routes:
                raise ValueError(f"Duplicate route {key!r} in the local configuration.")
            route = dict(entry)
            route.setdefault("source_system", config["source_system"])
            routes[key] = route

    selected = {}
    for model, (source_key, model_key, scope) in _EXPORT_ROUTE_KEYS.items():
        key = (source_key, model_key)
        if key not in routes:
            raise ValueError(f"Missing {key!r} in the notebook's route configuration.")
        route = routes[key]
        for name in ("source_system", "source_identity"):
            if not isinstance(route.get(name), str) or not route[name].strip():
                raise ValueError(f"Missing {name} for {model} in the notebook's route configuration.")
        selected[model] = dict(route, export_scope=scope)
    return selected


# Snapshot of the seven selected routes in profile/structural_registry.json.
# The saved FACT edge identifies the parent. The registry supplies the JSON member and its cardinality.
_CHILD_MEMBERS = {
    "catalog": {
        "metadata": "metadata",
        "groups": "groups[]",
        "controls": "controls[]",
        "back-matter": "back-matter",
    },
    "catalog.metadata": {
        "props": "props[]",
    },
    "catalog.groups[]": {
        "groups": "groups[]",
        "controls": "controls[]",
    },
    "catalog.groups[].groups[]": {
        "groups": "groups[]",
        "controls": "controls[]",
    },
    "catalog.groups[].groups[].groups[]": {
        "controls": "controls[]",
    },
    "catalog.back-matter": {
        "resources": "resources[]",
    },
    "profile": {
        "metadata": "metadata",
    },
    "profile.metadata": {
        "props": "props[]",
    },
    "system-security-plan": {
        "metadata": "metadata",
        "system-characteristics": "system-characteristics",
        "system-implementation": "system-implementation",
        "control-implementation": "control-implementation",
    },
    "system-security-plan.metadata": {
        "document-ids": "document-ids[]",
        "parties": "parties[]",
        "responsible-parties": "responsible-parties[]",
        "roles": "roles[]",
        "props": "props[]",
    },
    "system-security-plan.system-characteristics": {
        "authorization-boundary": "authorization-boundary",
        "props": "props[]",
        "security-impact-level": "security-impact-level",
        "status": "status",
        "system-ids": "system-ids[]",
    },
    "system-security-plan.system-implementation": {
        "components": "components[]",
    },
    "system-security-plan.control-implementation": {
        "implemented-requirements": "implemented-requirements[]",
    },
    "system-security-plan.control-implementation.implemented-requirements[]": {
        "props": "props[]",
    },
    "system-security-plan.system-implementation.components[]": {
        "props": "props[]",
    },
    "component-definition": {
        "metadata": "metadata",
        "components": "components[]",
    },
    "assessment-plan": {
        "tasks": "tasks[]",
        "activities": "local-definitions.activities[]",
    },
    "assessment-plan.tasks[]": {
        "props": "props[]",
    },
    "assessment-plan.local-definitions.activities[]": {
        "props": "props[]",
        "steps": "steps[]",
    },
    "assessment-plan.local-definitions.activities[].steps[]": {
        "props": "props[]",
    },
    "assessment-results": {
        "results": "results[]",
    },
    "assessment-results.results[]": {
        "observations": "observations[]",
        "props": "props[]",
        "findings": "findings[]",
    },
    "assessment-results.results[].findings[]": {
        "props": "props[]",
    },
    "plan-of-action-and-milestones": {
        "poam-items": "poam-items[]",
    },
}


def _document_query(route, count):
    # The mapper stores the source identity on every node. Read only its incident edges.
    dim = route["target_dim"]
    fact = route["target_fact"]
    node_pk = route["target_dim_key"]
    edge_pk = route["target_fact_key"]
    part = r"[A-Z][A-Z0-9_]*"
    for table in (dim, fact):
        if not isinstance(table, str) or not re.fullmatch(rf"{part}\.{part}\.{part}", table):
            raise ValueError("Expected a fully qualified target table in the local route configuration.")
    for column in (node_pk, edge_pk):
        if not isinstance(column, str) or not re.fullmatch(part, column):
            raise ValueError("Expected a key column in the local route configuration.")
    requested = " UNION ALL ".join("SELECT CAST(? AS VARCHAR) AS scope_id" for _ in range(count))
    return f"""WITH requested AS ({requested}),
    doc_nodes AS (
        SELECT q.scope_id, d.{node_pk} AS node_key, d.ELEMENT_TYPE, d.OSCAL_UUID,
               d.METADATA_JSON, d.SOURCE_SYSTEM_NAME, d.SOURCE_TABLE_NAME, d.SOURCE_RECORD_ID
        FROM requested q JOIN {dim} d ON d.SOURCE_RECORD_ID = q.scope_id
        WHERE d.SOURCE_SYSTEM_NAME = ? AND d.SOURCE_TABLE_NAME = ?
    ), node_keys AS (
        SELECT DISTINCT scope_id, node_key FROM doc_nodes
    ), edges AS (
        SELECT {edge_pk} AS edge_key, FK_SOURCE_ELEMENT_HASH AS parent_key,
               FK_TARGET_ELEMENT_HASH AS child_key, SOURCE_OSCAL_UUID AS parent_uuid,
               TARGET_OSCAL_UUID AS child_uuid
        FROM {fact} WHERE DEPENDENCY_TYPE IN ('CONTAINS','parent_of')
    ), incident AS (
        SELECT k.scope_id, e.edge_key FROM node_keys k JOIN edges e ON k.node_key = e.parent_key
        UNION
        SELECT k.scope_id, e.edge_key FROM node_keys k JOIN edges e ON k.node_key = e.child_key
    )
    SELECT n.scope_id, 'NODE' AS row_kind, HEX_ENCODE(n.node_key) AS row_key,
           n.element_type, TO_JSON(n.metadata_json) AS payload_json, n.oscal_uuid AS node_uuid,
           n.source_system_name AS source_system, n.source_table_name AS source_table,
           n.source_record_id, NULL::VARCHAR AS parent_key, NULL::VARCHAR AS child_key,
           NULL::VARCHAR AS parent_uuid, NULL::VARCHAR AS child_uuid
    FROM doc_nodes n
    UNION ALL
    SELECT i.scope_id, 'EDGE', HEX_ENCODE(e.edge_key), NULL, NULL, NULL, NULL, NULL, NULL,
           HEX_ENCODE(e.parent_key), HEX_ENCODE(e.child_key), e.parent_uuid, e.child_uuid
    FROM incident i JOIN edges e ON e.edge_key = i.edge_key"""


def _saved_uuid(value):
    if not isinstance(value, str):
        raise ValueError("Missing saved OSCAL UUID.")
    return str(uuid.UUID(value))


def _unique_members(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON member {key!r} in saved payload.")
        result[key] = value
    return result


def _number_error(value):
    raise ValueError(f"Non-JSON numeric value {value}.")


def _document_json(value):
    # Preserve fixed-point values from Snowflake without converting through a float.
    if isinstance(value, dict):
        return "{" + ",".join(json.dumps(k, ensure_ascii=False) + ":" + _document_json(value[k])
                              for k in sorted(value)) + "}"
    if isinstance(value, list):
        return "[" + ",".join(_document_json(v) for v in value) + "]"
    if isinstance(value, Decimal):
        if not value.is_finite():
            raise ValueError("A non-finite decimal has no JSON representation.")
        return str(value)
    return json.dumps(value, ensure_ascii=False, allow_nan=False)


def document_bytes(doc):
    return (_document_json(doc) + "\n").encode("utf-8")


def _assemble_graph(rows, model, scope_id, route):
    nodes, edges = {}, {}
    roots = []
    for row in rows:
        key = row["ROW_KEY"]
        if row["ROW_KIND"] == "EDGE":
            if not key or key in edges:
                raise ValueError("Missing or duplicate saved edge key.")
            edges[key] = row
            continue
        if row["ROW_KIND"] != "NODE" or not key or key in nodes:
            raise ValueError("Missing or duplicate saved node key or unknown row type.")
        if (row["SOURCE_SYSTEM"] != route["source_system"] or row["SOURCE_TABLE"] != route["source_identity"]
                or str(row["SOURCE_RECORD_ID"]) != scope_id):
            raise ValueError("Containment crosses document owners.")
        payload = json.loads(row["PAYLOAD_JSON"], parse_float=Decimal,
                             parse_constant=_number_error, object_pairs_hook=_unique_members)
        if not isinstance(payload, dict):
            raise ValueError("Saved node payload must be one JSON object.")
        uid = _saved_uuid(row["NODE_UUID"])
        if "uuid" in payload and _saved_uuid(payload["uuid"]) != uid:
            raise ValueError("Payload UUID differs from the saved node UUID.")
        nodes[key] = (row["ELEMENT_TYPE"], uid, payload)
        if row["ELEMENT_TYPE"] == model:
            roots.append(key)
    if len(roots) != 1:
        raise ValueError(f"Expected one saved root, found {len(roots)}.")
    root = roots[0]
    children, parents = defaultdict(list), set()
    for row in edges.values():
        parent, child = row["PARENT_KEY"], row["CHILD_KEY"]
        if parent not in nodes or child not in nodes:
            raise ValueError("A saved containment edge has a missing or external endpoint.")
        if (_saved_uuid(row["PARENT_UUID"]) != nodes[parent][1] or
                _saved_uuid(row["CHILD_UUID"]) != nodes[child][1]):
            raise ValueError("Edge endpoint UUID differs from its node.")
        if child in parents or child == root or child == parent:
            raise ValueError("Duplicate parent or cyclic containment.")
        parents.add(child)
        children[parent].append(child)
    visited, order_paths = set(), set()

    def render(key, path):
        if key in visited:
            raise ValueError("Cyclic containment.")
        visited.add(key)
        _, uid, payload = nodes[key]
        if key == root:
            payload.setdefault("uuid", uid)
        groups = defaultdict(list)
        for child in children[key]:
            child_type = nodes[child][0]
            member = _CHILD_MEMBERS.get(path, {}).get(child_type)
            if member is None:
                raise ValueError(f"The structural registry has no child {child_type!r} under {path}.")
            groups[member].append(child)
        for member, keys in sorted(groups.items()):
            parts = member.split(".")
            child_path = path + "." + member
            target = payload
            for part in parts[:-1]:
                target = target.setdefault(part, {})
                if not isinstance(target, dict):
                    raise ValueError(f"Conflicting container for {path}.{part}.")
            name = parts[-1].removesuffix("[]")
            if parts[-1].endswith("[]"):
                if name in target and (name != "props" or not isinstance(target[name], list)):
                    raise ValueError(f"Conflicting inline and separate collection at {path}.{name}.")
                inline = target.get(name, [])
                if len(keys) > 1 or inline:
                    order_paths.add(child_path)
                target[name] = inline + [render(child, child_path) for child in sorted(keys)]
            else:
                if name in target or len(keys) != 1:
                    raise ValueError(f"Multiple values for singleton {path}.{name}.")
                target[name] = render(keys[0], child_path)
        return payload

    doc = {model: render(root, model)}
    if len(visited) != len(nodes):
        raise ValueError("Saved source rows include disconnected elements.")
    return doc, sorted(order_paths)


def _requirement_standard_ids(props):
    """Read the mapped Archer standard references from one implemented requirement."""
    ids = set()
    if not isinstance(props, list):
        return ids, 1
    unreadable = 0
    for prop in props:
        if not isinstance(prop, dict):
            unreadable += 1
            continue
        if prop.get("ns") != "urn:archer:source:v1" or prop.get("name") != "archer-control-standard-reference":
            continue
        try:
            value = prop.get("value")
            refs = json.loads(value, object_pairs_hook=_unique_members) if isinstance(value, str) else None
        except (ValueError, RecursionError):
            refs = None
        for ref in refs if isinstance(refs, list) else [refs]:
            if isinstance(ref, dict):
                if any(ref.get(k) is not None and str(ref[k]) != v for k, v in (("LevelId", "41"), ("ModuleId", "66"))):
                    unreadable += 1
                    continue
                ref = ref.get("ContentId")
            if type(ref) in (int, str) and re.fullmatch(r"[1-9][0-9]*", str(ref)):
                ids.add(str(ref))
            else:
                unreadable += 1
    return ids, unreadable


def _package_standard_evidence(package_ids, documents):
    """Keep each standard ID tied to the requirement that supplied it."""
    evidence = {}
    for rid in package_ids:
        document = documents.get(f"packages/{rid}/system-security-plan.json")
        if document is None:
            evidence[rid] = None
            continue
        implementation = document["system-security-plan"].get("control-implementation", {})
        requirements = implementation.get("implemented-requirements", []) if isinstance(implementation, dict) else None
        by_standard = defaultdict(list)
        unreadable = 0
        if not isinstance(requirements, list):
            unreadable = 1
            requirements = []
        for index, requirement in enumerate(requirements):
            if not isinstance(requirement, dict):
                unreadable += 1
                continue
            ids, errors = _requirement_standard_ids(requirement.get("props", []))
            unreadable += errors
            for standard_id in ids:
                by_standard[standard_id].append({
                    "requirement_uuid": requirement.get("uuid"),
                    "control_id": requirement.get("control-id"),
                    "requirement_path": f"/system-security-plan/control-implementation/implemented-requirements/{index}",
                })
        evidence[rid] = (by_standard, unreadable)
    return evidence


def _package_component_associations(package_evidence, documents, inventory):
    """Report each package's verified matches and the outcome of every unresolved lookup."""
    source_status = {str(row["source_record_id"]): row["status"] for row in inventory
                     if row["model"] == "component-definition" and row["scope"] == "control-standard"}
    standards = {str(row["source_record_id"]): row["path"] for row in inventory
                 if row["model"] == "component-definition" and row["scope"] == "control-standard"
                 and row["status"] == "EXPORTED" and row.get("path") in documents}
    results = []
    for rid, evidence in package_evidence.items():
        row = dict(model="component-definition", scope="package", source_record_id=str(rid))
        results.append(row)
        if evidence is None:
            row.update(status="SSP_UNAVAILABLE", detail="The package SSP was unavailable for checking standard references.")
            continue
        by_standard, unreadable = evidence
        referenced_ids = sorted(by_standard)
        matches, unresolved = [], []
        for standard_id in referenced_ids:
            if standard_id in standards:
                matches.extend(dict(requirement, standard_source_id=standard_id, component_definition_path=standards[standard_id])
                               for requirement in by_standard[standard_id])
            else:
                unresolved.append({"standard_source_id": standard_id, "status": source_status.get(standard_id, "NOT_QUERIED")})
        row["ssp_path"] = f"packages/{rid}/system-security-plan.json"
        row["checked_standard_ids"] = sorted(by_standard.keys() & source_status.keys())
        row["referenced_standard_ids"] = referenced_ids
        row["unresolved_standard_references"] = unresolved
        if unreadable:
            row["unreadable_reference_count"] = unreadable
        if matches:
            row.update(status="RELATED_STANDARD_MATCH", matches=matches,
                       detail="An SSP requirement references the source Control Standard of an exported Component Definition. This records standard applicability.")
        elif any(item["status"] in {"READ_ERROR", "GRAPH_ERROR"} for item in unresolved):
            row.update(status="DEFINITION_LOOKUP_INCOMPLETE", detail="A read or assembly error prevented checking at least one referenced definition.")
        elif unresolved and all(item["status"] == "NO_SAVED_ROOT" for item in unresolved):
            row.update(status="NO_SAVED_DEFINITION_FOR_REFERENCES", detail="The SSP references these standards. DEV returned no saved Component Definition rows for their source IDs.")
        elif referenced_ids and not standards and not source_status:
            row.update(status="COMPONENT_DEFINITION_UNAVAILABLE", detail="No Component Definition lookup was available for these references.")
        elif unreadable:
            row.update(status="UNREADABLE_STANDARD_REFERENCE", detail="Some saved requirement references could not be read as Control Standard IDs. No readable ID matched an exported definition.")
        elif referenced_ids:
            row.update(status="NO_EXPORTED_STANDARD_MATCH", detail="No exported Component Definition matched a readable reference. See the lookup status for each standard.")
        else:
            row.update(status="NO_SAVED_STANDARD_REFERENCE", detail="The exported SSP has no saved Control Standard reference on its implemented requirements.")
    return results


def _read_document_batch(session, model, requested, documents, inventory, route):
    source = route["source_identity"]
    scope = route["export_scope"]
    by_id = defaultdict(list)
    read_error = None
    try:
        params = [*requested, route["source_system"], source]
        query = session.sql(_document_query(route, len(requested)), params=params)
        for row in query.to_local_iterator():
            by_id[str(row["SCOPE_ID"])].append(row)
    except Exception as exc:
        read_error = {"error_type": type(exc).__name__, "detail": str(exc) or type(exc).__name__}
        query_id = getattr(exc, "sfqid", None) or getattr(exc, "query_id", None)
        if query_id:
            read_error["query_id"] = str(query_id)
    for rid in requested:
        entry = dict(model=model, scope=scope, source_table=source, source_record_id=rid)
        if read_error is not None:
            entry.update(status="READ_ERROR", **read_error)
        elif not by_id[rid]:
            entry.update(status="NO_SAVED_ROOT", detail="No source-scoped DIM row was returned.")
        else:
            try:
                doc, order_paths = _assemble_graph(by_id[rid], model, rid, route)
                if scope == "package":
                    path = f"packages/{rid}/{model}.json"
                elif scope == "edition":
                    path = f"editions/{rid}/{model}.json"
                else:
                    path = f"sources/control-standards/{rid}/{model}.json"
                documents[path] = doc
                entry.update(status="EXPORTED", path=path)
                if order_paths:
                    entry["sibling_order"] = "Inline array order retained. Separate sibling rows use key order; original order is unavailable."
                    entry["order_affected_paths"] = order_paths
            except (ValueError, TypeError, RecursionError) as exc:
                entry.update(status="GRAPH_ERROR", detail=str(exc))
        inventory.append(entry)


def read_documents(session, package_ids, single_source, routes):
    """Read the selected roots, then resolve standards referenced by the package SSPs."""
    ids = list(dict.fromkeys(str(i) for i in package_ids))
    if not ids or any(not re.fullmatch(r"[1-9][0-9]*", i) for i in ids):
        raise ValueError("Supply positive Archer package Content IDs.")
    documents, inventory = {}, []
    for model, route in routes.items():
        scope = route["export_scope"]
        requested = ids if scope == "package" else [single_source[scope]]
        _read_document_batch(session, model, requested, documents, inventory, route)

    evidence = _package_standard_evidence(ids, documents)
    referenced = set()
    for package in evidence.values():
        if package is not None:
            by_standard, _unreadable = package
            referenced.update(by_standard)
    additional = sorted(referenced - {single_source["control-standard"]})
    # Limit the number of bound IDs and graphs held in memory per Snowflake query.
    batch_size = 50
    for start in range(0, len(additional), batch_size):
        _read_document_batch(session, "component-definition", additional[start:start + batch_size],
                             documents, inventory, routes["component-definition"])
    inventory.extend(_package_component_associations(evidence, documents, inventory))
    return documents, inventory

import posixpath
from collections import Counter
from urllib.parse import unquote, urlsplit


def _catalog_control_counts(catalog):
    ids = Counter()
    pending = [catalog]
    while pending:
        node = pending.pop()
        for member in ("groups", "controls"):
            children = node.get(member, [])
            if not isinstance(children, list):
                continue
            for child in children:
                if isinstance(child, dict):
                    pending.append(child)
                    if member == "controls" and isinstance(child.get("id"), str):
                        ids[child["id"]] += 1
    return ids


def _direct_selection(entry, counts):
    """Check literal references in this import. Effective Profile resolution is separate."""
    rules = entry.get("include-controls")
    if set(entry) - {"href", "include-controls"} or not isinstance(rules, list) or not rules:
        return {"status": "PROFILE_RESOLUTION_NEEDED"}
    ids = set()
    for rule in rules:
        if (not isinstance(rule, dict) or set(rule) - {"with-ids", "with-child-controls"}
                or rule.get("with-child-controls", "no") != "no"):
            return {"status": "PROFILE_RESOLUTION_NEEDED"}
        values = rule.get("with-ids")
        if not isinstance(values, list) or not values or not all(isinstance(v, str) and v for v in values):
            return {"status": "PROFILE_RESOLUTION_NEEDED"}
        ids.update(values)
    missing = sorted(x for x in ids if counts[x] == 0)
    duplicates = sorted(x for x in ids if counts[x] > 1)
    return {"status": "DIRECT_ID_MISMATCH" if missing or duplicates else "DIRECT_IDS_MATCH",
            "direct_ids": sorted(ids), "missing_ids": missing, "ambiguous_ids": duplicates}


def _archive_target(source, href):
    if not isinstance(href, str) or not href.strip():
        return "MISSING_HREF", None
    try:
        url = urlsplit(href)
    except ValueError:
        return "INVALID_HREF", None
    path = unquote(url.path)
    if url.scheme or url.netloc or path.startswith("/") or "\\" in path:
        return "EXTERNAL_UNVERIFIED", None
    if url.fragment or url.query or not path:
        return "RESOURCE_REFERENCE_UNRESOLVED", None
    target = posixpath.normpath(posixpath.join(posixpath.dirname(source), path))
    if target == ".." or target.startswith("../"):
        return "OUTSIDE_ARCHIVE", None
    return "LOCAL", target


def review_links(documents):
    """Return one result per saved import. Do not fetch, rewrite, or infer any link."""
    imports = {
        "system-security-plan": ("import-profile", ("profile", "catalog"), False, True),
        "profile": ("imports", ("profile", "catalog"), True, True),
        "assessment-plan": ("import-ssp", ("system-security-plan",), False, True),
        "assessment-results": ("import-ap", ("assessment-plan",), False, True),
        "plan-of-action-and-milestones": ("import-ssp", ("system-security-plan",), False, False),
        "component-definition": ("import-component-definitions", ("component-definition",), True, False),
    }
    results = []
    catalog_cache = {}
    for source, envelope in sorted(documents.items()):
        model = next((key for key in imports if key in envelope), None)
        if model is None or not isinstance(envelope[model], dict):
            continue
        key, expected, array, required = imports[model]
        node = envelope[model]
        if not required and key not in node:
            continue
        members = node.get(key)
        if array and (not isinstance(members, list) or not members):
            results.append({"file": source, "field": key, "status": "MISSING_OR_INVALID_IMPORTS"})
            continue
        for index, entry in enumerate(members if array else [members]):
            href = entry.get("href") if isinstance(entry, dict) else None
            status, target = _archive_target(source, href)
            item = {"file": source, "field": f"{key}[{index}]" if array else key,
                    "href": href, "status": status}
            if target is not None:
                item["target"] = target
                target_doc = documents.get(target)
                if target_doc is None:
                    item["status"] = "TARGET_ABSENT_FROM_ARCHIVE"
                elif not any(isinstance(target_doc.get(k), dict) for k in expected):
                    item["status"] = "WRONG_TARGET_MODEL"
                else:
                    item["status"] = "LOCAL_TARGET_PRESENT"
                    if model == "profile" and "catalog" in target_doc:
                        if target not in catalog_cache:
                            catalog_cache[target] = _catalog_control_counts(target_doc["catalog"])
                        item["selection"] = _direct_selection(entry, catalog_cache[target])
                    elif model == "profile":
                        item["selection"] = {"status": "PROFILE_RESOLUTION_NEEDED"}
            results.append(item)
    return results

import base64
import hashlib
import json
import re
import unicodedata
import zlib

BUNDLE_SCHEMA_SHA256 = "384324105c7a817af0f65b120a963146caa0e0d55d969cf0daf60e063b87a206"
# https://github.com/usnistgov/OSCAL/releases/download/v1.2.3/oscal_complete_schema.json
_BUNDLE_COMPRESSED_SCHEMA = (
    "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"
)

def _bundle_oscal_token(value):
    # ECMAScript Unicode general categories in NIST's OSCAL TokenDatatype.
    return isinstance(value, str) and bool(value) and (
        value[0] == "_" or unicodedata.category(value[0]).startswith("L")
    ) and all(char in ".-_" or unicodedata.category(char)[0] in "LN" for char in value[1:])


def _bundle_pattern_ok(pattern, value):
    if pattern == r"^(\p{L}|_)(\p{L}|\p{N}|[.\-_])*$":
        return _bundle_oscal_token(value)
    # Python and ECMAScript differ on dot, end anchors and whitespace. These
    # substitutions cover each occurrence outside character classes in the
    # ten patterns in the pinned document. Other classes and escapes agree.
    dot = r"[^\n\r\u2028\u2029]"
    nonwhite = r"[^\x09-\x0d\x20\xa0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]"
    if pattern == r"^\S(.*\S)?$":
        return re.fullmatch(nonwhite + "(" + dot + "*" + nonwhite + ")?", value) is not None
    if pattern == "^.+@.+$":
        return re.fullmatch(dot + "+@" + dot + "+", value) is not None
    if pattern == r"^[a-zA-Z][a-zA-Z0-9+\-.]+:.+$":
        return re.fullmatch(r"[a-zA-Z][a-zA-Z0-9+\-.]+:" + dot + "+", value) is not None
    if not (pattern.startswith("^") and pattern.endswith("$")):
        raise ValueError("Unexpected pattern in pinned OSCAL schema")
    return re.fullmatch(pattern[1:-1], value) is not None


def _bundle_errors(error):
    pointer = "".join("/" + str(x).replace("~", "~0").replace("/", "~1") for x in error.absolute_path)
    if error.validator == "required" and isinstance(error.instance, dict):
        for key in error.validator_value:
            if key not in error.instance:
                child = pointer + "/" + key.replace("~", "~0").replace("/", "~1")
                yield {"pointer": child, "keyword": "required", "message": "Required member is absent."}
    elif error.validator == "additionalProperties" and isinstance(error.instance, dict):
        for key in error.instance.keys() - error.schema.get("properties", {}).keys():
            child = pointer + "/" + key.replace("~", "~0").replace("/", "~1")
            yield {"pointer": child, "keyword": "additionalProperties", "message": "Undeclared member."}
    else:
        message = {
            "type": "Expected JSON type " + str(error.validator_value) + "." if error.validator == "type" else "",
            "enum": "Value is outside the allowed set.",
            "minItems": "Array contains fewer items than required.",
            "minimum": "Value is below the minimum.",
            "pattern": "Value does not match the declared OSCAL pattern.",
            "anyOf": "Value does not match any allowed alternative.",
            "oneOf": "Value must match exactly one alternative.",
            "format": "Value does not satisfy the declared format " + str(error.validator_value) + "." if error.validator == "format" else "",
        }.get(error.validator, "Value failed a schema constraint.")
        yield {"pointer": pointer, "keyword": error.validator, "message": message}


# Embedded RFC validators adapted from rfc3986-validator 0.1.1 and
# rfc3339-validator 0.1.4, the optional backends used by python-jsonschema.
# https://github.com/naimetti/rfc3986-validator
# https://github.com/naimetti/rfc3339-validator
# MIT License
#
# Copyright (c) 2019, Nicolas Aimetti
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

_BUNDLE_RFC3986_IPV6 = (
    r"(?:(?:[0-9A-Fa-f]{1,4}:){6}(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9]["
    r"0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))|::(?:[0-9A-Fa-f]{1,4}:){5}(?:[0-9A-Fa-f]{1,"
    r"4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9]["
    r"0-9]?))|(?:[0-9A-Fa-f]{1,4})?::(?:[0-9A-Fa-f]{1,4}:){4}(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2["
    r"0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))|(?:(?:[0-9A-Fa-f]{1,"
    r"4}:)?[0-9A-Fa-f]{1,4})?::(?:[0-9A-Fa-f]{1,4}:){3}(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4]["
    r"0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))|(?:(?:[0-9A-Fa-f]{1,4}:){,"
    r"2}[0-9A-Fa-f]{1,4})?::(?:[0-9A-Fa-f]{1,4}:){2}(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4]["
    r"0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))|(?:(?:[0-9A-Fa-f]{1,4}:){,"
    r"3}[0-9A-Fa-f]{1,4})?::(?:[0-9A-Fa-f]{1,4}:)(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4][0-9]|["
    r"01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))|(?:(?:[0-9A-Fa-f]{1,4}:){,4}[0-9A-Fa-f]{1,"
    r"4})?::(?:[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2["
    r"0-4][0-9]|[01]?[0-9][0-9]?))|(?:(?:[0-9A-Fa-f]{1,4}:){,5}[0-9A-Fa-f]{1,4})?::[0-9A-Fa-f]{1,4}|(?:(?:["
    r"0-9A-Fa-f]{1,4}:){,6}[0-9A-Fa-f]{1,4})?::)"
)


_BUNDLE_RFC3986_AUTHORITY = r"""
    (?:(?:[a-zA-Z0-9_.~\-!$&'()*+,;=:]|%[0-9A-Fa-f]{{2}})*@)? # user info
    (?:
          \[(?:{ip_v6}|[vV][0-9A-Fa-f]+\.[a-zA-Z0-9_.~\-!$&'()*+,;=:]+)\] # IP-literal
        | (?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){{3}}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?) # IPv4
        | (?:[a-zA-Z0-9_.~\-!$&'()*+,;=]|%[0-9A-Fa-f]{{2}})* # reg-name
    ) # host
    (?::[0-9]*)? # port
""".format(ip_v6=_BUNDLE_RFC3986_IPV6,)
# Path char regex rule
_BUNDLE_RFC3986_PCHAR = r"(?:[a-zA-Z0-9_.~\-!$&'()*+,;=:@]|%[0-9A-Fa-f]{2})"
# Query and Fragment rules are exactly the same
_BUNDLE_RFC3986_QUERY = r"(?:[a-zA-Z0-9_.~\-!$&'()*+,;=:@/?]|%[0-9A-Fa-f]{2})*"
# An URI is defined as: scheme ":" hier-part [ "?" query ] [ "#" fragment ]
_BUNDLE_RFC3986_URI = r"""
    [a-zA-Z][a-zA-Z0-9+.-]* #scheme
    :
    (?:
          //
          {authority}
          (?:/{pchar}*)* # path-abempty
        | /(?:{pchar}+ (?:/{pchar}*)*)? # path-absolute
        | {pchar}+ (?:/{pchar}*)*  # path-rootless
        |  # or nothing
    ) # hier-part
    (?:\?{query})? # Query
    (?:\#{fragment})? # Fragment
""".format(
       authority=_BUNDLE_RFC3986_AUTHORITY,
       query=_BUNDLE_RFC3986_QUERY,
       fragment=_BUNDLE_RFC3986_QUERY,
       pchar=_BUNDLE_RFC3986_PCHAR
)

# A relative-ref is defined as: relative-part [ "?" query ] [ "#" fragment ]
_BUNDLE_RFC3986_RELATIVE_REF = r"""
    (?:
          //
          {authority}
          (?:/{pchar}*)* # path-abempty
        | /(?:{pchar}+ (?:/{pchar}*)*)? # path-absolute
        | (?:[a-zA-Z0-9_.~\-!$&'()*+,;=@]|%[0-9A-Fa-f]{{2}})+ (?:/{pchar}*)*  # path-noscheme
        |  # or nothing
    ) # relative-part
    (?:\?{query})? # Query
    (?:\#{fragment})? # Fragment
""".format(
       authority=_BUNDLE_RFC3986_AUTHORITY,
       query=_BUNDLE_RFC3986_QUERY,
       fragment=_BUNDLE_RFC3986_QUERY,
       pchar=_BUNDLE_RFC3986_PCHAR
)
_BUNDLE_ABSOLUTE_URI = re.compile(_BUNDLE_RFC3986_URI, re.VERBOSE)
_BUNDLE_URI_REFERENCE = re.compile(
    f"(?:{_BUNDLE_RFC3986_URI}|{_BUNDLE_RFC3986_RELATIVE_REF})", re.VERBOSE
)
_BUNDLE_RFC3339 = re.compile(
    r"([0-9]{4}-[0-9]{2}-[0-9]{2})[Tt](?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]"
    r"(?:\.[0-9]+)?(?:[Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])"
)


def _bundle_datetime_valid(value):
    from datetime import date

    if not isinstance(value, str):
        return True
    match = _BUNDLE_RFC3339.fullmatch(value)
    if match is None:
        return False
    # Check the actual calendar date, including leap years. The pinned OSCAL
    # schema and jsonschema's RFC 3339 backend both restrict seconds to 00–59.
    try:
        date.fromisoformat(match.group(1))
    except ValueError:
        return False
    return True


def _bundle_format_checker(base):
    """Keep the installed Draft 7 checks and add any missing RFC backends locally."""
    from copy import copy

    checker = copy(base)
    checker.checkers = dict(base.checkers)
    fallbacks = {
        "date-time": _bundle_datetime_valid,
        "uri": lambda value: not isinstance(value, str) or _BUNDLE_ABSOLUTE_URI.fullmatch(value) is not None,
        "uri-reference": lambda value: not isinstance(value, str) or _BUNDLE_URI_REFERENCE.fullmatch(value) is not None,
    }
    for name, validate in fallbacks.items():
        if name not in checker.checkers:
            checker.checks(name)(validate)
    return checker


def check_packaged_schemas(docs):
    """Check each saved document against the embedded NIST OSCAL 1.2.3 JSON Schema."""
    results = {}
    try:
        from importlib.metadata import version
        from jsonschema import Draft7Validator, validators
        from jsonschema.exceptions import ValidationError
        from referencing import Registry
        engine = "jsonschema " + version("jsonschema")
        checker = _bundle_format_checker(Draft7Validator.FORMAT_CHECKER)
        missing_formats = {"date-time", "uri", "uri-reference", "email"} - checker.checkers.keys()
        if missing_formats:
            raise RuntimeError("Missing JSON Schema format checkers: " + ", ".join(sorted(missing_formats)))
        raw = zlib.decompress(base64.b64decode(_BUNDLE_COMPRESSED_SCHEMA, validate=True))
        if hashlib.sha256(raw).hexdigest() != BUNDLE_SCHEMA_SHA256:
            raise RuntimeError("Embedded OSCAL schema failed its SHA-256 check.")
        schema = json.loads(raw)
        branches = {branch["required"][0]: branch for branch in schema["oneOf"]}
        def pattern_keyword(validator, pattern, value, context):
            if isinstance(value, str) and not _bundle_pattern_ok(pattern, value):
                yield ValidationError("Value does not match the declared OSCAL pattern.")
        engine_class = validators.extend(Draft7Validator, validators={"pattern": pattern_keyword})
        root_fields = {k: v for k,v in schema.items() if k != "oneOf"}
    except (ImportError, RuntimeError, ValueError, zlib.error) as exc:
        reason = str(exc)
        return {key: {"status": "NOT_RUN", "reason": reason, "errors": [],
                      "schema_sha256": BUNDLE_SCHEMA_SHA256} for key in docs}
    for key, document in docs.items():
        model = next((name for name in document if name in branches), None)
        result = {"status": "NOT_RUN", "errors": [], "schema_sha256": BUNDLE_SCHEMA_SHA256, "engine": engine}
        results[key] = result
        if model is None or document is None:
            result["reason"] = "Unsupported model label or document unavailable."
            continue
        body = document.get(model)
        metadata = body.get("metadata") if isinstance(body, dict) else None
        declared = metadata.get("oscal-version") if isinstance(metadata, dict) else None
        result["declared_version"] = declared
        if declared and declared != "1.2.3":
            result["reason"] = "Use the schema for the document’s declared OSCAL version."
            continue
        try:
            validator = engine_class(dict(root_fields, **branches[model]), format_checker=checker, registry=Registry())
            observed = set()
            for error in validator.iter_errors(document):
                for item in _bundle_errors(error):
                    signature = (item["pointer"], item["keyword"], item["message"])
                    if signature not in observed:
                        observed.add(signature)
                        result["errors"].append(item)
            result["errors"].sort(key=lambda e: (e["pointer"], e["keyword"]))
            result["status"] = "FAIL" if observed else "PASS"
        except Exception as exc:
            result["reason"] = "Validator could not finish (" + type(exc).__name__ + ")."
    return results

def build_archive(documents, inventory):
    """Package only documents returned by the saved-graph reader."""
    import io
    from collections import Counter
    from datetime import datetime, timezone
    from zipfile import ZipFile, ZIP_DEFLATED

    checks = check_packaged_schemas(documents)
    files = {}
    stream = io.BytesIO()
    with ZipFile(stream, "w", compression=ZIP_DEFLATED) as archive:
        for path, document in sorted(documents.items()):
            content = document_bytes(document)
            archive.writestr(path, content)
            files[path] = {
                "sha256": hashlib.sha256(content).hexdigest(),
                "bytes": len(content),
                "schema": checks[path],
            }
        receipt = {
            "created_utc": datetime.now(timezone.utc).isoformat(),
            "purpose": "Internal review of saved Archer DEV documents",
            "selected_package_ids": list(dict.fromkeys(
                str(row["source_record_id"]) for row in inventory
                if row["scope"] == "package" and row.get("source_record_id")
            )),
            "inventory": inventory,
            "documents_exported": len(files),
            "inventory_counts": dict(Counter(row["status"] for row in inventory)),
            "schema_checked": "NIST OSCAL 1.2.3",
            "files": files,
            "document_links": review_links(documents),
            "historical_baseline_roster_comparison": "Pending an authoritative versioned control roster.",
            "storage_notes": [
                "The exporter reads saved roots in batches. The queries can observe different commit times.",
                "Each package folder contains documents rooted at its Archer authorization package. Records from other Archer sources may require a separate relationship to find.",
                "Each Control Standard has one source folder shared by packages. The inventory traces each package association to its saved SSP requirement.",
                "A document UUID is taken from its saved root. Links are checked relative to their location in this ZIP. A missing local target may be stored elsewhere.",
            ],
        }
        archive.writestr("qa-receipt.json", json.dumps(receipt, indent=2, ensure_ascii=False) + "\n")
    return stream.getvalue(), receipt


def download_archive(content, *, diagnostics_only=False):
    """Offer the same ZIP in Snowflake Streamlit or classic notebook output."""
    name = "archer-oscal-saved-documents.zip"
    label = "Download OSCAL JSON packages"
    if diagnostics_only:
        name = "archer-oscal-export-diagnostics.zip"
        label = "Download export diagnostics"
    try:
        import streamlit as st
        st.download_button(label, content, name, mime="application/zip", key="archer-oscal-saved-documents")
    except Exception:
        from IPython.display import HTML, display
        encoded = base64.b64encode(content).decode("ascii")
        display(HTML(f'<a download="{name}" href="data:application/zip;base64,{encoded}">{label}</a>'))


def run_export():
    from snowflake.snowpark.context import get_active_session
    package_ids, single_source = _public_export_scope()
    routes = _public_export_routes()
    documents, inventory = read_documents(get_active_session(), package_ids, single_source, routes)
    blob, receipt = build_archive(documents, inventory)
    if documents:
        print(f'{len(documents)} saved documents exported. See the receipt for coverage and validation.')
        schema_counts = Counter(file["schema"]["status"] for file in receipt["files"].values())
        print("Schema validation:", ", ".join(f"{schema_counts[key]} {key}" for key in ("PASS", "FAIL", "NOT_RUN")))
        link_counts = Counter(link["status"] for link in receipt["document_links"])
        if link_counts:
            print("Document imports:", ", ".join(f"{count} {key}" for key, count in sorted(link_counts.items())))
    else:
        print("Zero documents exported. The diagnostics ZIP contains the QA receipt only.")
    printed_errors = set()
    for row in inventory:
        summary = [row["scope"], row["source_record_id"], row["model"], row["status"]]
        if "referenced_standard_ids" in row:
            total = len(row["referenced_standard_ids"])
            found = total - len(row["unresolved_standard_references"])
            summary.append(f"({found}/{total} referenced standards exported)")
            if row.get("unreadable_reference_count"):
                summary.append(f"({row['unreadable_reference_count']} unreadable references)")
        print(*summary)
        if row["status"] in {"READ_ERROR", "GRAPH_ERROR"}:
            signature = (row["model"], row.get("query_id"), row["detail"])
            if signature not in printed_errors:
                printed_errors.add(signature)
                print("   ", row.get("error_type", "Graph error"), row["detail"])
                if row.get("query_id"):
                    print("    Snowflake query ID", row["query_id"])
    download_archive(blob, diagnostics_only=not documents)


run_export()

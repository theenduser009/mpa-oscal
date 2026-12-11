# In the same mapper session as the package exporter, use qa-receipt.json from the fresh ZIP.
# Compare source values with saved documents and test candidate changes in memory.
def read_current_receipt():
    import json
    from pathlib import Path

    path = Path("qa-receipt.json")
    if not path.is_file():
        path = Path(globals().get("ROUTES_CONFIG_FILE", "routes_config.json")).with_name("qa-receipt.json")
    with path.open(encoding="utf-8-sig") as handle:
        receipt = json.load(handle)
    if not isinstance(receipt.get("files"), dict) or not receipt["files"]:
        raise ValueError("Use qa-receipt.json from the fresh export ZIP.")
    catalogs = [row for path, row in receipt["files"].items() if path.endswith("/catalog.json")]
    if len(catalogs) != 1 or catalogs[0].get("schema", {}).get("status") != "PASS":
        raise ValueError("Use the fresh receipt in which the reviewed Catalog passed.")
    return receipt


def check_saved_component_timestamps(files):
    from collections import Counter, defaultdict
    import json
    import re
    from snowflake.snowpark.context import get_active_session

    route_key = ('source-two-control-standards', 'COMPONENT_DEFINITION')
    route = ROUTES[route_key]
    config = route['constant_values']
    paths = {}
    for file in files:
        match = re.fullmatch(r'sources/control-standards/([1-9][0-9]*)/component-definition\.json', file)
        if match:
            paths[match[1]] = file
    if not paths:
        raise ValueError('The receipt contains no exported Component Definition files.')

    mapped = {r['SOURCE_FIELD_NAME'] for r in load_mapping_rows(MAPPING_FILE, route_key[0], route.get('csv_encoding', 'utf-8-sig'))
              if r.get('OSCAL_ELEMENT_PATH') == 'component-definition.metadata.last-modified'
              and r.get('OSCAL_MODEL') == route_key[1] and r.get('EXECUTION_STATUS') == 'APPROVED'
              and r.get('TRANSFORM_ID') == 'direct' and r.get('VALUE_SOURCE') == 'FIELD'}
    fallback = config.get('COMPONENT_TIMESTAMP_FALLBACK_FIELD')
    if len(mapped) != 1 or not fallback or config.get('COMPONENT_TIMESTAMP_FALLBACK_TIMEZONE') != 'UTC':
        raise ValueError('Check the single approved direct last-modified mapping and the Component Definition fallback field and UTC timezone in its route.')
    primary, = mapped
    if not all(re.fullmatch(r'[A-Z][A-Z0-9_]*', key) for key in (primary, fallback)):
        raise ValueError('The component timestamp mapping must name top-level source fields.')

    src, dim = route['source_table'], route['target_dim']
    src_id, doc_col = route['source_id_column'], route['source_json_column']
    part = r'[A-Z][A-Z0-9_$]*'
    for table in (src, dim):
        if not re.fullmatch(rf'{part}\.{part}\.{part}', table) or not table.split('.')[0].endswith('_DEV'):
            raise ValueError('Expected fully qualified DEV source and target tables.')
    for column in (src_id, doc_col):
        if not re.fullmatch(part, column):
            raise ValueError('Expected an unquoted mapper source column name.')

    # Multiple source rows are reported separately for review. No source version is guessed.
    query = f'''
        WITH requested AS (
            SELECT value::VARCHAR AS id FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?)))
        ), source_rows AS (
            SELECT r.id, TRY_PARSE_JSON(s.{doc_col}::VARCHAR) AS doc
            FROM requested r JOIN {src} s ON s.{src_id}::VARCHAR = r.id
        ), dates AS (
            SELECT id, COUNT(*) AS source_rows,
                   MIN(AS_VARCHAR(GET(doc, ?))) AS mapped_value,
                   MIN(AS_VARCHAR(GET(doc, ?))) AS fallback_value
            FROM source_rows GROUP BY id
        ), saved AS (
            SELECT r.id, COUNT(*) AS metadata_rows,
                   MIN(AS_VARCHAR(GET(TRY_PARSE_JSON(m.METADATA_JSON::VARCHAR), 'last-modified'))) AS saved_value
            FROM requested r JOIN {dim} m ON m.SOURCE_RECORD_ID = r.id
            WHERE m.SOURCE_SYSTEM_NAME = ? AND m.SOURCE_TABLE_NAME = ? AND m.ELEMENT_TYPE = 'metadata'
            GROUP BY r.id
        )
        SELECT r.id, COALESCE(d.source_rows, 0) AS source_rows,
               d.mapped_value, d.fallback_value,
               COALESCE(s.metadata_rows, 0) AS metadata_rows, s.saved_value
        FROM requested r LEFT JOIN dates d ON d.id = r.id LEFT JOIN saved s ON s.id = r.id
        ORDER BY r.id
    '''
    params = [json.dumps(sorted(paths)), primary, fallback, route['source_system'], route['source_identity']]
    session = get_active_session()
    counts, examples = Counter(), defaultdict(list)
    rows = []
    for row in session.sql(query, params=params).to_local_iterator():
        rid, saved = row['ID'], row['SAVED_VALUE']
        expected, source = None, None
        if row['SOURCE_ROWS'] != 1:
            status = 'SOURCE_RECORD_MISSING' if row['SOURCE_ROWS'] == 0 else 'MULTIPLE_SOURCE_VERSIONS'
        else:
            expected = _native_catalog_timestamp(row['MAPPED_VALUE'])
            source = 'mapped field'
            if not expected or 'T' not in expected:
                expected = _native_catalog_timestamp(row['FALLBACK_VALUE'], assume_utc=True)
                source = 'configured fallback'
            if expected and 'T' not in expected:
                expected = None
            if row['METADATA_ROWS'] != 1:
                status = 'METADATA_ROW_MISSING' if row['METADATA_ROWS'] == 0 else 'MULTIPLE_METADATA_ROWS'
            elif expected is None:
                status = 'NO_USABLE_SOURCE_TIMESTAMP'
            elif saved == expected:
                status = 'SAVED_MATCHES_SOURCE'
            elif saved is None:
                status = 'SAVED_TIMESTAMP_MISSING'
            else:
                status = 'SAVED_TIMESTAMP_DIFFERS'
        counts[status] += 1
        if len(examples[status]) < 3:
            examples[status].append(rid)
        rows.append({'source_record_id': rid, 'status': status, 'expected': expected, 'saved': saved,
                     'source': source})
    if len(rows) != len(paths):
        raise ValueError('The DEV read did not cover every Component Definition in the receipt.')
    print(f'Checked {len(rows)} exported Component Definitions against saved DEV metadata.')
    for status, count in counts.most_common():
        print(f'{status}: {count} (example IDs: {", ".join(examples[status])})')
    return rows


def preview_package_repairs():
    from collections import Counter, defaultdict
    from copy import deepcopy
    from hashlib import sha256
    from inspect import signature
    import re
    from snowflake.snowpark.context import get_active_session

    receipt = read_current_receipt()
    files = receipt["files"]
    totals, findings = defaultdict(Counter), defaultdict(set)
    for path, file in files.items():
        model = path.rsplit("/", 1)[-1].removesuffix(".json")
        schema = file["schema"]
        totals[model][schema["status"]] += 1
        for error in schema.get("errors", []):
            pointer = re.sub(r"/[0-9]+(?=/|$)", "/[]", error["pointer"])
            findings[(model, pointer, error["keyword"], error["message"])].add(path)
    print("Fresh receipt:", receipt.get("created_utc"), "files:", len(files))
    for model, counts in sorted(totals.items()):
        print(model, dict(counts))
    for (model, pointer, rule, message), affected in sorted(
        findings.items(), key=lambda item: (-len(item[1]), item[0])
    ):
        print(f"{len(affected)} file(s) | {pointer} | {rule} | {message}")
    links = Counter(item["status"] for item in receipt.get("document_links", []))
    print("Document links:", dict(links))

    timestamp_rows = check_saved_component_timestamps(files)
    by_id = {row["source_record_id"]: row for row in timestamp_rows}
    session = get_active_session()
    reader_uses_routes = "route" in signature(_read_document_batch).parameters
    routes = _public_export_routes() if reader_uses_routes else {}
    candidates, reasons = {}, {}
    selected = defaultdict(dict)
    for path, file in files.items():
        parts = path.split("/")
        if len(parts) < 3 or file["schema"]["status"] != "FAIL":
            continue
        model = parts[-1].removesuffix(".json")
        if model == "component-definition" and parts[-2] in by_id:
            if by_id[parts[-2]]["status"] != "SAVED_TIMESTAMP_MISSING":
                reasons[path] = by_id[parts[-2]]["status"]
                continue
            selected[model][parts[-2]] = path
        elif model == "assessment-plan" and any(
            error.get("keyword") == "type" and re.fullmatch(r"/assessment-plan/tasks/[0-9]+/remarks", error["pointer"])
            for error in file["schema"].get("errors", [])
        ):
            selected[model][parts[-2]] = path

    for model, requested in selected.items():
        ids = sorted(requested)
        for start in range(0, len(ids), 25):
            batch = ids[start:start + 25]
            docs, inventory = {}, []
            args = (session, model, batch, docs, inventory)
            if reader_uses_routes:
                _read_document_batch(*args, routes[model])
            else:
                _read_document_batch(*args)
            for record_id in batch:
                path = requested[record_id]
                doc = docs.get(path)
                if doc is None:
                    reasons[path] = "SAVED_DOCUMENT_UNAVAILABLE"
                    continue
                if sha256(document_bytes(doc)).hexdigest() != files[path]["sha256"]:
                    reasons[path] = "SAVED_DOCUMENT_CHANGED_SINCE_RECEIPT"
                    continue
                candidate = deepcopy(doc)
                if model == "component-definition":
                    metadata = candidate[model].get("metadata")
                    if not isinstance(metadata, dict) or metadata.get("last-modified") is not None:
                        reasons[path] = "CHECK_SAVED_METADATA"
                        continue
                    metadata["last-modified"] = by_id[record_id]["expected"]
                else:
                    removed = 0
                    for task in candidate[model].get("tasks", []):
                        if isinstance(task, dict) and "remarks" in task and task["remarks"] is None:
                            del task["remarks"]
                            removed += 1
                    if not removed:
                        reasons[path] = "REMARKS_REQUIRES_SOURCE_REVIEW"
                        continue
                candidates[path] = candidate

    results = check_packaged_schemas(candidates) if candidates else {}
    print("Schema results after changing copies in memory:")
    for model in sorted(selected):
        checks = [r for p, r in results.items() if p.endswith("/" + model + ".json")]
        print(model, dict(Counter(r["status"] for r in checks)))
    if reasons:
        print("Skipped proposed changes:", dict(Counter(reasons.values())))
    print("PREVIEW COMPLETE. Saved documents and database rows were only read.")
    return {"receipt_created": receipt.get("created_utc"), "findings": dict(findings),
            "timestamps": timestamp_rows, "preview_schemas": results, "skipped": reasons}


package_repair_review = preview_package_repairs()

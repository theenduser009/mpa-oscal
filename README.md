# Map the Catalog edition’s last-modified timestamp

Edition `7220050` passed the DEV graph check with **1 source record, 5,521 nodes, and 5,520 edges**. Continue with [Step 7](#7-validate-the-preview-catalog-json) to validate the assembled Catalog JSON.

### 1. Copy one row into `mapping.csv`

Open the CSV your notebook loads. In the `source-two-source` route, search for the exact target `catalog.metadata.last-modified`. If you find that target, replace its row with the row below. Otherwise append this row once. The existing `catalog.metadata.props[]` row for `last-updated` has a different purpose and should stay.

```csv
LAST_UPDATED,Catalog - Metadata,catalog.metadata.last-modified,Map the edition content revision time to UTC. Interpret an unzoned value as UTC. Preserve the instant and fractional precision.,APPROVED,date-time-assume-utc,source-two-source,omit,N,FIELD,,,,,,,,,,,,,catalog-edition:metadata:last-modified
```

### 2. Add one line in Python Cell 3

Find `METADATA_TRANSFORM_IDS = {`. If the set does not already contain `date-time-assume-utc`, paste this line immediately below the opening brace.

```python
    "date-time-assume-utc",
```

### 3. Add the timestamp conversion in Python Cell 4

Find `def _metadata_transform(row, value, context):`. Inside that function, paste the block below immediately **above** `if transform == "date":`, at the same indentation. If the `date-time-assume-utc` branch is already there, replace it once. This code uses the UTC-aware `_native_catalog_timestamp` helper you installed for Component Definition.

```python
    if transform == "date-time-assume-utc":
        timestamp = _native_catalog_timestamp(_to_python(value), assume_utc=True)
        if timestamp is None or "T" not in timestamp:
            raise ValueError("Mapped date-time requires a valid timestamp with a date and time")
        if timestamp.endswith("Z"):
            return timestamp
        # Convert whole seconds and carry the original fraction (up to nine digits).
        instant = datetime.datetime.fromisoformat(timestamp[:19] + timestamp[-6:])
        try:
            utc = instant.astimezone(datetime.timezone.utc).replace(tzinfo=None)
        except OverflowError as exc:
            raise ValueError("Mapped date-time is outside the UTC datetime range") from exc
        return utc.isoformat() + timestamp[19:-6] + "Z"
```

### 4. Run the check for edition `7220050`

Save the CSV and both cell edits. Use your existing `source-two-source` / `CATALOG` / `PREVIEW` selection. Run **Cells 1 through 4** in order. Add a separate Python cell directly below Cell 4, paste the entire block below, and run that cell. You can skip Cell 7.

```python
# In the Catalog PREVIEW notebook, run Cells 1 through 4, then this Python cell.
# Only this edition LAST_UPDATED field is interpreted as UTC when it omits a zone.
def _expected_edition_timestamp(raw):
    import datetime as dt
    import re

    if not isinstance(raw, str):
        raise ValueError("The edition has no LAST_UPDATED timestamp string to compare.")
    parts = re.fullmatch(
        r"([0-9]{4}-[0-9]{2}-[0-9]{2})[ Tt]([0-9]{2}:[0-9]{2}:[0-9]{2})"
        r"([.][0-9]{1,9})?([Zz]|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])?", raw.strip(),
    )
    if not parts:
        raise ValueError("Expected a full edition timestamp including seconds.")
    day, clock, fraction, zone = parts.groups()
    offset = "+00:00" if zone is None or zone.upper() == "Z" else zone[:3] + ":" + zone[-2:]
    instant = dt.datetime.fromisoformat(day + "T" + clock + offset).astimezone(dt.timezone.utc)
    # Preserve the source's full fractional precision, including digits beyond microseconds.
    return instant.replace(tzinfo=None).isoformat() + (fraction or "") + "Z"


def check_catalog_edition_last_modified(edition_id):
    route = ("source-two-source", "CATALOG")
    if OSCAL_LOAD_MODE != "PREVIEW" or tuple(SELECTED_ROUTES) != (route,):
        raise ValueError("Select only source-two-source / CATALOG in PREVIEW and run Cells 1 through 4.")

    context, = MAPPING_CONTEXTS
    if context["routing_report"]["STATUS"] != "READY":
        raise ValueError("Cell 3 must report READY for the Catalog mapping.")
    context = dict(context, config=dict(context["config"]))
    config = context["config"]
    _prepare_model_context(context, route[1], config["SOURCE_SYSTEM_NAME"], config["SOURCE_TABLE_NAME"])

    source = SOURCE_INPUTS[route[0]]["source_df"]
    rows = (source.filter(source["SOURCE_RECORD_ID"] == edition_id)
            .select("SOURCE_RECORD_ID", "CURATED_JSON").limit(2).collect())
    if len(rows) != 1:
        raise ValueError(f"Expected one selected source row for edition {edition_id}, found {len(rows)}.")

    document = _metadata_parse(rows[0], context)
    registry_row, = (row for row in _canonical_registry_rows(None, route[1], context)
                     if row["element_path"] == "catalog.metadata")
    instances = _metadata_instances(document, edition_id, registry_row, context)
    if len(instances) != 1:
        raise ValueError(f"Expected one Catalog metadata object, found {len(instances)}.")
    raw = document.get("LAST_UPDATED")
    mapped = instances[0]["payload"].get("last-modified")
    print(f"Edition {edition_id}  LAST_UPDATED = {raw!r}")
    print(f"catalog.metadata.last-modified = {mapped!r}")
    expected = _expected_edition_timestamp(raw)
    if mapped != expected:
        raise ValueError(f"Catalog last-modified differs from the expected UTC timestamp {expected}.")
    print("PASS  Catalog last-modified matches the edition timestamp.")


check_catalog_edition_last_modified("7220050")
```

Look for **`PASS  Catalog last-modified matches the edition timestamp.`** after the two timestamp values. This confirms the in-memory mapping for one edition. The full Catalog preview and validation of a newly saved export are still pending.

### 5. Check the full Catalog preview scope

The DEV checks for edition `7220050` passed for both `oscal-version` and `last-modified`. The final `Z` on the timestamp means UTC. The full Catalog preview and validation of a newly saved export are still pending.

In the same notebook session, run this line in a separate Python cell to see how many editions Cell 2 selected for the full Catalog route. It reads a count already in memory.

```python
print("Catalog editions selected:", SOURCE_INPUTS["source-two-source"]["selection"]["SELECTED_ROWS"])
```

### 6. Preview one Catalog edition

The full Catalog run selected 148 editions. This check builds edition `7220050` with its topics, sections, subsections, and the shared lookups used to resolve control references.

1. In the session where Step 4 passed, run the notebook’s original **Cell 5**, then **Cell 6**. If the session restarted, run original Cells 1 through 4 and the Step 4 timestamp check first.
2. Add a **Python cell immediately below Cell 6**, paste the block below, and run that cell. Skip the original Cell 7 for this check.

```python
import copy
import json


def preview_catalog_edition(edition_id):
    source_key, model = "source-two-source", "CATALOG"
    if OSCAL_LOAD_MODE != "PREVIEW" or tuple(SELECTED_ROUTES) != ((source_key, model),):
        raise ValueError("Select only source-two-source / CATALOG in PREVIEW.")

    original, = MAPPING_CONTEXTS
    context = copy.deepcopy(original)
    config = context["config"]
    if (context["source_key"] != source_key or config["OSCAL_MODEL"] != model
            or context["routing_report"]["STATUS"] != "READY" or not context["mapping_rows"]
            or config.get("EXECUTE_WRITES") is not False):
        raise ValueError("Expected the ready Catalog mapping in a no-write context.")

    source = SOURCE_INPUTS[source_key]
    editions = source["source_df"]
    root = editions.filter(editions["SOURCE_RECORD_ID"] == edition_id)
    rows = root.select("CURATED_JSON").limit(2).collect()
    if len(rows) != 1:
        raise ValueError(f"Expected exactly one source row for edition {edition_id}.")
    raw = _metadata_parse(rows[0], context).get("LAST_UPDATED")
    expected_time = _expected_edition_timestamp(raw)  # Independent comparison from Step 4.

    lookups = source["lookups_by_model"][model]
    joined = lookups["joined_sources"]
    levels = {"topics": None, "sections": "topics", "subsections": "sections"}
    if set(joined) != set(levels):
        raise ValueError("The Catalog child lookups differ from the expected three levels.")
    parents = root.select(root["SOURCE_RECORD_ID"].alias("CONTENT_ID")).distinct()
    scoped = {}
    for level, parent_level in levels.items():
        if lookups["joined_contract"][level].get("parent_binding") != parent_level:
            raise ValueError(f"Unexpected parent binding for {level}.")
        children = joined[level].join(parents, on="CONTENT_ID", how="leftsemi")
        scoped[level] = children
        parents = children.select(children["_SOURCE_RECORD_ID"].alias("CONTENT_ID")).distinct()

    context["lookups"] = dict(lookups, joined_sources=scoped)
    config["EXPECTED_SOURCE_RECORDS"] = 1
    print(f"Building Catalog edition {edition_id}", flush=True)
    nodes, edges = build_oscal_graph(
        root, None, None, model, config["SOURCE_SYSTEM_NAME"], config["SOURCE_TABLE_NAME"],
        context=context,
    )
    print("Checking the edition graph", flush=True)
    counts = _load_graph(nodes, edges, config)
    metadata_rows = (nodes.filter(nodes["ELEMENT_PATH"] == "catalog.metadata")
                     .select("SOURCE_RECORD_ID", "METADATA_JSON").limit(2).collect())
    if len(metadata_rows) != 1 or metadata_rows[0]["SOURCE_RECORD_ID"] != edition_id:
        raise ValueError(f"Expected one Catalog metadata object for edition {edition_id}.")
    metadata = metadata_rows[0]["METADATA_JSON"]
    if isinstance(metadata, str):
        metadata = json.loads(metadata)
    if metadata.get("oscal-version") != "1.2.3" or metadata.get("last-modified") != expected_time:
        raise ValueError(f"Expected OSCAL 1.2.3 and last-modified {expected_time} in the graph.")
    if counts["source_records"] != 1 or context["graph_report"]["LINEAGE_GAPS"] != 0:
        raise ValueError("Check the edition count and the mapping lineage gaps.")
    print(f"PASS  edition {edition_id}  source_records=1  nodes={counts['nodes']}  edges={counts['edges']}")
    return nodes, edges


edition_nodes = edition_edges = None
edition_nodes, edition_edges = preview_catalog_edition("7220050")
```

Look for `PASS  edition 7220050  source_records=1` followed by the node and edge counts. This verifies the graph’s structure and both metadata fields in memory. The shared control lookups still use notebook memory. The check leaves the target tables untouched. Package validation still requires a fresh export.

### 7. Validate the preview Catalog JSON

Use the same notebook session where the edition passed Step 6. This check assembles the Catalog from the preview and applies the exporter's embedded NIST OSCAL 1.2.3 schema.

1. Download the Python file below and upload it to the notebook’s **Files** panel, next to `routes_config.json`. Keep its name `build-oscal-json-packages.py`. [Download the exporter Python file](https://github.com/theenduser009/mpa-oscal/raw/1a6784b2a6679a8965e7057143deca0eecb767cc/packages/build-oscal-json-packages.py)
2. Add a **Python cell directly below the single-edition preview cell**. Paste this block and run only the new cell.

```python
def validate_preview_catalog(nodes, edges):
    import hashlib
    from pathlib import Path

    exporter = Path("build-oscal-json-packages.py")
    if not exporter.is_file():
        raise FileNotFoundError(f"Upload {exporter.name} beside routes_config.json.")
    source = exporter.read_text(encoding="utf-8-sig")
    expected_hash = "b94eca58837e9233f7806e924d84c6bac0fc349d310158dbd31117d34d92bd65"
    if hashlib.sha256(source.encode("utf-8")).hexdigest() != expected_hash:
        raise ValueError("Use the exporter file linked in Step 7.")
    # The pinned file ends by running the saved-data export. Load only its definitions.
    definitions, marker, tail = source.rpartition("\nrun_export()")
    if not marker or tail.strip():
        raise ValueError("Unexpected exporter entry point.")
    helpers = {"__name__": "catalog_preview_helpers"}
    exec(compile(definitions, exporter.name, "exec"), helpers)

    def export_rows():
        for n in nodes.to_local_iterator():
            yield {
                "ROW_KIND": "NODE", "ROW_KEY": n["NODE_KEY"].upper(),
                "ELEMENT_TYPE": n["ELEMENT_TYPE"], "PAYLOAD_JSON": n["METADATA_JSON"],
                "NODE_UUID": n["OSCAL_UUID"], "SOURCE_SYSTEM": n["SOURCE_SYSTEM_NAME"],
                "SOURCE_TABLE": n["SOURCE_TABLE_NAME"], "SOURCE_RECORD_ID": n["SOURCE_RECORD_ID"],
            }
        for e in edges.to_local_iterator():
            if e["DEPENDENCY_TYPE"] != "CONTAINS":
                raise ValueError("Unexpected edge type in the Catalog preview.")
            yield {
                "ROW_KIND": "EDGE", "ROW_KEY": e["EDGE_KEY"].upper(),
                "PARENT_KEY": e["FK_SOURCE_ELEMENT_HASH"].upper(),
                "CHILD_KEY": e["FK_TARGET_ELEMENT_HASH"].upper(),
                "PARENT_UUID": e["SOURCE_OSCAL_UUID"], "CHILD_UUID": e["TARGET_OSCAL_UUID"],
            }

    edition = "7220050"
    path = f"editions/{edition}/catalog.json"
    document, _ = helpers["_assemble_graph"](export_rows(), "catalog", edition)
    report = helpers["check_packaged_schemas"]({path: document})[path]
    print(f"Catalog schema {report['status']}  edition {edition}  OSCAL 1.2.3")
    if report.get("reason"):
        print(report["reason"])
    for error in report["errors"][:5]:
        print(error["pointer"], error["message"])
    return document, report


edition_document = edition_schema_result = None
if globals().get("edition_nodes") is None or globals().get("edition_edges") is None:
    raise ValueError("Run the single-edition preview in Step 6 in this session first.")
edition_document, edition_schema_result = validate_preview_catalog(edition_nodes, edition_edges)
```

Read the line beginning `Catalog schema`. A `PASS` validates this preview document. A `FAIL` prints up to five findings with their JSON paths. A `NOT_RUN` prints the reason the validator could not finish. The check leaves the saved package and DEV tables untouched.

<details>
<summary>Package export and validation tools for later</summary>

[Download the package export notebook](https://raw.githubusercontent.com/theenduser009/mpa-oscal/1a6784b2a6679a8965e7057143deca0eecb767cc/packages/build-oscal-json-packages.ipynb) · [Download the offline package validator](https://github.com/theenduser009/mpa-oscal/raw/1a6784b2a6679a8965e7057143deca0eecb767cc/packages/validate-oscal-export.html)

</details>

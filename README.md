# Map the Catalog edition’s last-modified timestamp

## Package exporter and validator

1. **Snowflake Python cell.** In the mapper notebook, add `qa-receipt.json` from your previous export ZIP to **Files**. Copy the complete Python file into one new **+ Python** cell, run it, and click **Download OSCAL JSON packages**. The cell reads the configured routes and uses the previous receipt to select the same records for a fresh export. [Open the plain Python exporter](packages/build-oscal-json-packages.py)
2. **Offline validator.** Open the HTML file on GitHub and click **Download raw file**. Extract the export ZIP, open the downloaded HTML in your browser, and click **Choose extracted folder**. Select the folder containing `qa-receipt.json`. [Open validate-oscal-export.html](packages/validate-oscal-export.html)

## Check the remaining schema failures

Use the `qa-receipt.json` from the fresh ZIP whose Catalog passed. In the same Snowflake mapper session where the exporter ran, place that receipt in **Files**, copy the Python preview into one new cell, and run it. It groups every recorded schema finding by field and shows the document-link results separately. [Open the repair preview](packages/preview-package-repairs.py)

For Component Definitions with a missing timestamp, the preview compares the saved document with the original source and tests the configured timestamp in a copy. For Assessment Plans with a task remarks type error, it checks whether the saved value is JSON null and tests omitting that optional member. A changed document checksum requires a fresh export. Preview results describe the in-memory copies.

For a confirmed null task remark, the mapper correction is one CSV change. On the approved row targeting `assessment-plan.tasks[].remarks`, change `NULL_POLICY` from `preserve` to `omit`. Review the resulting plan in preview. A populated remark keeps its text.

The reviewed Catalog passed OSCAL 1.2.3 validation in the fresh export and its SHA-256 matched the receipt. [Catalog save procedure](#10-save-reviewed-catalog-edition-7220050)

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

In the same Snowflake session where Step 6 passed, **replace the entire contents of the Step 7 Python cell** with the block below. Use the copy button at the top right of the code block. Run only that cell.

This version includes the Catalog assembly code and the NIST OSCAL 1.2.3 schema. It reads the edition graph already in memory and uses the notebook’s installed Python validator. It requires no exporter upload.

```python
# Step 7. Validate the Catalog graph from Step 6 in this notebook session.
# Includes the package exporter's assembly logic and NIST OSCAL 1.2.3 schema.
def validate_preview_catalog(nodes, edges):
    from collections import defaultdict
    from decimal import Decimal
    import base64
    import hashlib
    import json
    import re
    import unicodedata
    import uuid
    import zlib

    _MODEL_SOURCES = {'catalog': ('CATALOG', 'ARCHER_CONTENT_AUTHORITATIVE_SOURCES_SOURCE_RAW', 'edition')}
    _CHILD_MEMBERS = {'catalog': {'metadata': 'metadata',
                 'groups': 'groups[]',
                 'controls': 'controls[]',
                 'back-matter': 'back-matter'},
     'catalog.metadata': {'props': 'props[]'},
     'catalog.groups[]': {'groups': 'groups[]', 'controls': 'controls[]'},
     'catalog.groups[].groups[]': {'groups': 'groups[]', 'controls': 'controls[]'},
     'catalog.groups[].groups[].groups[]': {'controls': 'controls[]'},
     'catalog.back-matter': {'resources': 'resources[]'}}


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


    def _assemble_graph(rows, model, scope_id):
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
            if (row["SOURCE_SYSTEM"] != "ARCHER" or row["SOURCE_TABLE"] != _MODEL_SOURCES[model][1]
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
        """Check each document against the embedded NIST OSCAL 1.2.3 JSON Schema."""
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
    document, _ = _assemble_graph(export_rows(), "catalog", edition)
    report = check_packaged_schemas({path: document})[path]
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

Look for the line beginning `Catalog schema`. A `PASS` validates this preview document. A `FAIL` prints up to five findings with JSON paths. A `NOT_RUN` prints the reason the schema check could not finish. The check leaves the saved package and DEV tables untouched.

### 8. Run the DEV preflight

In the Snowflake session where Step 7 printed `Catalog schema PASS`, add **one new Python cell below Step 7**. Use the copy button on the block below, paste it into the new cell, and run only that cell. Keep `PREVIEW` selected.

The cell reads the edition and target configuration from your session. It uses temporary staging to compare the edition with DEV and reports the proposed changes. It performs no writes to the target tables.

```python
def preview_catalog_database_changes():
    original, = MAPPING_CONTEXTS
    config = original["config"]
    source_key, model = original["source_key"], config["OSCAL_MODEL"]
    route = (source_key, model)
    if (model != "CATALOG" or OSCAL_LOAD_MODE != "PREVIEW" or config.get("EXECUTE_WRITES") is not False
            or tuple(SELECTED_ROUTES) != (route,)):
        raise ValueError("Use the single Catalog route in PREVIEW for this target comparison.")
    if (globals().get("edition_schema_result") or {}).get("status") != "PASS":
        raise ValueError("This session needs the Catalog schema PASS from Step 7.")
    checked_document = globals().get("edition_document")
    checked_nodes = globals().get("edition_nodes")
    if checked_nodes is None or not isinstance(checked_document, dict) or "catalog" not in checked_document:
        raise ValueError("The validated Catalog preview is missing from this session.")
    roots = (checked_nodes.filter(checked_nodes["ELEMENT_PATH"] == "catalog")
             .select("SOURCE_RECORD_ID").limit(2).collect())
    if len(roots) != 1:
        raise ValueError("Expected one Catalog root from Step 6.")
    edition_id = roots[0]["SOURCE_RECORD_ID"]

    # Validate the exact destinations against the route approved by the notebook.
    _load_effective_route(config, require_write=False, route=original["route"])
    dim, fact = config["TARGET_DIM"].split("."), config["TARGET_FACT"].split(".")
    if (len(dim) != 3 or len(fact) != 3 or dim[:2] != fact[:2]
            or not dim[0].endswith("_DEV") or dim[2] == fact[2]):
        raise ValueError("Expected distinct configured targets in the same DEV schema.")
    print("Catalog route write_allowed:", config["WRITE_ALLOWED"], flush=True)

    source = SOURCE_INPUTS[source_key]
    editions = source["source_df"]
    root = editions.filter(editions["SOURCE_RECORD_ID"] == edition_id)
    if root.count() != 1:
        raise ValueError(f"Expected exactly one source row for edition {edition_id}.")

    lookups = source["lookups_by_model"][model]
    levels = {"topics": None, "sections": "topics", "subsections": "sections"}
    if set(lookups["joined_sources"]) != set(levels):
        raise ValueError("The Catalog child lookups differ from those checked in Step 6.")
    parents = root.select(root["SOURCE_RECORD_ID"].alias("CONTENT_ID")).distinct()
    scoped_children = {}
    for level, parent_level in levels.items():
        if lookups["joined_contract"][level].get("parent_binding") != parent_level:
            raise ValueError(f"Unexpected parent binding for {level}.")
        children = lookups["joined_sources"][level].join(parents, on="CONTENT_ID", how="leftsemi")
        scoped_children[level] = children
        parents = children.select(children["_SOURCE_RECORD_ID"].alias("CONTENT_ID")).distinct()

    scoped_source = dict(
        source,
        source_df=root,
        selection=dict(source["selection"], SELECTED_ROWS=1),
        lookups_by_model={model: dict(lookups, joined_sources=scoped_children)},
    )
    print(f"Comparing edition {edition_id} with DEV", flush=True)
    try:
        graphs, report = run_oscal_pipeline({source_key: scoped_source}, [original], load_mode="PREVIEW")
    except PipelineError as exc:
        failure = exc.report
        print("DEV preflight stopped:", failure.get("error_message") or failure["status"])
        details = failure.get("load_error", {}).get("preflight_details")
        if details:
            print("Preflight details:", details)
        raise
    group, = report["groups"]
    load = group["load"]
    if (report["status"] != "PREVIEW_COMPLETE" or report["writes_executed"] is not False
            or load["status"] != "PREVIEW_PASSED_NO_TARGET_DML" or load["storage_verified"] is not True
            or load["pre_write_validation_passed"] is not True or load["source_records"] != 1
            or load["target_dml_attempted"] is not False or load["lineage_gaps"] != 0):
        raise ValueError(f"Catalog storage preflight did not pass: {load['status']}.")

    graph = graphs[route]
    candidate, schema = validate_preview_catalog(graph["nodes"], graph["edges"])
    if schema["status"] != "PASS" or candidate != checked_document:
        raise ValueError("The staged Catalog differs from the validated edition or failed schema validation.")

    print(f"DEV preflight PASS  edition {edition_id}  source_records=1")
    for kind, name in (("D", "DIM"), ("F", "FACT")):
        counts = load["expected_changes"][kind]
        print(f"{name}  inserts={counts['INSERTS']}  updates={counts['UPDATES']}  unchanged={counts['UNCHANGED']}")
    print("Property retirements:", load["approved_retirement"])
    print("Identity migrations:", load["identity_migration"])
    return graph, load


edition_target_graph = edition_target_preflight = None
edition_target_graph, edition_target_preflight = preview_catalog_database_changes()
```

Look for `Catalog route write_allowed`, `DEV preflight PASS`, and the `DIM` and `FACT` change counts. The last two lines report any property retirements and identity migrations. If the comparison stops, the `DEV preflight stopped` message identifies the loader error.

### 9. Review the proposed Catalog changes

In the same Snowflake session where Step 8 passed, **add one Python cell immediately below Step 8**. Copy the block below, paste it into that cell, and run only that cell. Keep `PREVIEW` selected.

This read-only comparison uses the edition and destinations selected in Step 8. It groups updated nodes by Catalog path and changed JSON fields, and shows the paths for inserted nodes and relationships. It checks the totals against Step 8 before printing them.

```python
def catalog_review_rows(graph, cfg):
    from snowflake.snowpark.functions import call_function, col

    nodes = graph["nodes"].select_expr(
        "UPPER(NODE_KEY) AS KEY_TEXT", "ELEMENT_PATH AS LOCATION",
        "PARSE_JSON(METADATA_JSON) AS PROPOSED", "ELEMENT_TYPE AS NEW_TYPE",
        "REPLACE(OSCAL_UUID, '-', '') AS NEW_UUID", "SOURCE_RECORD_ID AS NEW_OWNER",
        "SOURCE_SYSTEM_NAME AS NEW_SYSTEM", "SOURCE_TABLE_NAME AS NEW_SOURCE",
    )
    saved = session.table(cfg["TARGET_DIM"]).select(
        call_function("HEX_ENCODE", col(cfg["DIM_PK_COLUMN"])).alias("SAVED_KEY"),
        col("METADATA_JSON").alias("SAVED"), col("ELEMENT_TYPE").alias("OLD_TYPE"),
        col("OSCAL_UUID").alias("OLD_UUID"), col("SOURCE_RECORD_ID").alias("OLD_OWNER"),
        col("SOURCE_SYSTEM_NAME").alias("OLD_SYSTEM"), col("SOURCE_TABLE_NAME").alias("OLD_SOURCE"),
    )
    paired = nodes.join(saved, nodes["KEY_TEXT"] == saved["SAVED_KEY"], how="left")
    operation = """CASE WHEN SAVED_KEY IS NULL THEN 'INSERTS'
        WHEN NEW_TYPE IS DISTINCT FROM OLD_TYPE OR NEW_UUID IS DISTINCT FROM OLD_UUID
          OR NEW_OWNER IS DISTINCT FROM OLD_OWNER OR NEW_SYSTEM IS DISTINCT FROM OLD_SYSTEM
          OR NEW_SOURCE IS DISTINCT FROM OLD_SOURCE THEN 'IDENTITY_CHANGED'
        WHEN PROPOSED IS DISTINCT FROM SAVED THEN 'UPDATES' ELSE 'UNCHANGED' END"""
    paired = paired.select_expr("KEY_TEXT", "LOCATION", "PROPOSED", "SAVED", operation + " AS OPERATION")

    changed_keys = """FILTER(ARRAY_DISTINCT(ARRAY_CAT(OBJECT_KEYS(PROPOSED), OBJECT_KEYS(SAVED))),
        k -> GET(PROPOSED, k::VARCHAR) IS DISTINCT FROM GET(SAVED, k::VARCHAR))"""
    labels = f"""TRANSFORM({changed_keys}, k -> k::VARCHAR || CASE
        WHEN GET(SAVED, k::VARCHAR) IS NULL THEN ' (added)'
        WHEN GET(PROPOSED, k::VARCHAR) IS NULL THEN ' (removed)'
        WHEN IS_ARRAY(GET(SAVED, k::VARCHAR)) AND IS_ARRAY(GET(PROPOSED, k::VARCHAR))
         AND ARRAY_SIZE(ARRAY_EXCEPT(AS_ARRAY(GET(SAVED, k::VARCHAR)), AS_ARRAY(GET(PROPOSED, k::VARCHAR)))) = 0
         AND ARRAY_SIZE(ARRAY_EXCEPT(AS_ARRAY(GET(PROPOSED, k::VARCHAR)), AS_ARRAY(GET(SAVED, k::VARCHAR)))) = 0
        THEN ' (array order only)' ELSE '' END)"""
    node_rows = paired.select_expr(
        "'D' AS KIND", "OPERATION", "KEY_TEXT", "LOCATION",
        f"IFF(OPERATION='UPDATES', TO_JSON(ARRAY_SORT({labels})), '[]') AS DETAIL",
        "NULL::VARCHAR AS DESTINATION",
    )

    edges = graph["edges"].select_expr(
        "UPPER(EDGE_KEY) AS KEY_TEXT", "UPPER(FK_SOURCE_ELEMENT_HASH) AS LOCATION",
        "UPPER(FK_TARGET_ELEMENT_HASH) AS DESTINATION", "DEPENDENCY_TYPE AS NEW_TYPE",
        "REPLACE(SOURCE_OSCAL_UUID, '-', '') AS NEW_PARENT", "REPLACE(TARGET_OSCAL_UUID, '-', '') AS NEW_CHILD",
    )
    saved = session.table(cfg["TARGET_FACT"]).select(
        call_function("HEX_ENCODE", col(cfg["FACT_PK_COLUMN"])).alias("SAVED_KEY"),
        call_function("HEX_ENCODE", col("FK_SOURCE_ELEMENT_HASH")).alias("OLD_FROM"),
        call_function("HEX_ENCODE", col("FK_TARGET_ELEMENT_HASH")).alias("OLD_TO"),
        col("DEPENDENCY_TYPE").alias("OLD_TYPE"), col("SOURCE_OSCAL_UUID").alias("OLD_PARENT"),
        col("TARGET_OSCAL_UUID").alias("OLD_CHILD"),
    )
    paired = edges.join(saved, edges["KEY_TEXT"] == saved["SAVED_KEY"], how="left")
    operation = """CASE WHEN SAVED_KEY IS NULL THEN 'INSERTS'
        WHEN LOCATION IS DISTINCT FROM OLD_FROM OR DESTINATION IS DISTINCT FROM OLD_TO
          OR NEW_TYPE IS DISTINCT FROM OLD_TYPE OR NEW_PARENT IS DISTINCT FROM OLD_PARENT
          OR NEW_CHILD IS DISTINCT FROM OLD_CHILD THEN 'UPDATES' ELSE 'UNCHANGED' END"""
    edge_rows = paired.select_expr("'F' AS KIND", operation + " AS OPERATION", "KEY_TEXT",
                                   "LOCATION", "NULL::VARCHAR AS DETAIL", "DESTINATION")
    return node_rows.union_all(edge_rows)


def summarize_catalog_review(rows, expected):
    import json
    from collections import Counter

    totals = {"D": Counter(), "F": Counter()}
    summaries = Counter()
    node_paths, inserted_edges = {}, []
    for row in rows:
        kind, op = row["KIND"], row["OPERATION"]
        if op not in ("INSERTS", "UPDATES", "UNCHANGED"):
            raise ValueError("A saved identity has changed. Refresh the Step 8 comparison.")
        totals[kind][op] += 1
        if kind == "D":
            node_paths[row["KEY_TEXT"]] = row["LOCATION"]
            if op == "INSERTS":
                summaries[("inserted node", row["LOCATION"], "")] += 1
            elif op == "UPDATES":
                fields = json.loads(row["DETAIL"])
                if not fields:
                    raise ValueError("Could not identify a changed field for an updated node.")
                summaries[("updated node", row["LOCATION"], ", ".join(fields))] += 1
        elif op == "INSERTS":
            inserted_edges.append((row["LOCATION"], row["DESTINATION"]))
        elif op == "UPDATES":
            raise ValueError("A saved relationship changed. Refresh the Step 8 comparison.")

    if any(totals[k][op] != expected[k][op] for k in totals for op in ("INSERTS", "UPDATES", "UNCHANGED")):
        raise ValueError("Current counts differ from Step 8. Rerun Step 8 before reviewing changes.")
    for parent, child in inserted_edges:
        summaries[("inserted edge", node_paths[parent], node_paths[child])] += 1
    for (kind, path, detail), count in summaries.most_common():
        print(count, kind, path, detail)
    print("DEV change review matches the Step 8 counts.")


def review_catalog_preview():
    graph = globals().get("edition_target_graph")
    report = globals().get("edition_target_preflight")
    if (not graph or not report or OSCAL_LOAD_MODE != "PREVIEW"
            or report.get("status") != "PREVIEW_PASSED_NO_TARGET_DML"
            or report.get("source_records") != 1 or report.get("writes_executed") is not False):
        raise ValueError("Run Step 8 in this PREVIEW session first.")
    ctx = graph["context"]
    cfg = ctx["config"]
    original, = MAPPING_CONTEXTS
    if (cfg["OSCAL_MODEL"] != "CATALOG" or cfg["EXECUTE_WRITES"] is not False
            or tuple(SELECTED_ROUTES) != ((ctx["source_key"], "CATALOG"),)
            or any(cfg[key] != original["config"][key]
                   for key in ("TARGET_DIM", "TARGET_FACT", "DIM_PK_COLUMN", "FACT_PK_COLUMN"))
            or any(not cfg[key].split(".")[0].endswith("_DEV") for key in ("TARGET_DIM", "TARGET_FACT"))):
        raise ValueError("Use the same DEV Catalog route as Step 8.")
    for field in ("approved_retirement", "identity_migration"):
        if report[field]["nodes"] or report[field]["edges"]:
            raise ValueError("Review the planned retirements or migrations separately.")
    summarize_catalog_review(catalog_review_rows(graph, cfg).to_local_iterator(), report["expected_changes"])


review_catalog_preview()
```

Start with the `updated node` line that has the largest count. The last line confirms that the current counts match the preflight. Review the reported changes before committing the edition.

### 10. Save reviewed Catalog edition 7220050

Use the same Snowflake notebook session that passed Steps 7–9. This cell expects the original Cell 6 loader to have its `check_before_commit` hook installed and the original Cell 1 to have reloaded `run.mode` as `COMMIT` for the reviewed DEV Catalog route.

Copy the entire Python block below into **one new Python cell immediately below Step 9**. Run **only that new cell, once**. The write is scoped to the reviewed changes for edition `7220050`.

```python
def save_reviewed_catalog_edition():
    import json
    from collections import Counter
    from inspect import signature

    edition = "7220050"
    expected = {"D": {"INSERTS": 1, "UPDATES": 899, "UNCHANGED": 4621},
                "F": {"INSERTS": 1, "UPDATES": 0, "UNCHANGED": 5519}}
    graph_size = {"source_records": 1, "nodes": 5521, "edges": 5520}
    group = "catalog.groups[]"
    subgroup = group + ".groups[]"
    leaf = subgroup + ".groups[]"
    meta = "catalog.metadata"
    prop = meta + ".props[]"
    approved = {
        ("updated node", "catalog.controls[]", "props"): 528,
        ("updated node", leaf, "props"): 216,
        ("updated node", leaf + ".controls[]", "props"): 117,
        ("updated node", subgroup, "props"): 27,
        ("updated node", group, "props"): 8,
        ("updated node", prop, "value"): 1,
        ("updated node", leaf, "parts, props"): 1,
        ("updated node", meta, "last-modified (added), oscal-version (added)"): 1,
        ("inserted node", prop, ""): 1,
        ("inserted edge", meta, prop): 1,
    }

    graph = globals().get("edition_target_graph")
    preview = globals().get("edition_target_preflight")
    document = globals().get("edition_document")
    if not graph or not preview or not document:
        raise ValueError("Use the live session containing the reviewed edition.")
    ctx = graph["context"]
    config = ctx["config"]
    route = (ctx["source_key"], "CATALOG")
    if (OSCAL_LOAD_MODE != "COMMIT" or tuple(SELECTED_ROUTES) != (route,)
            or ROUTES.get(route) != ctx["route"] or config["OSCAL_MODEL"] != route[1]
            or config["EXPECTED_SOURCE_RECORDS"] != 1 or config.get("EXECUTE_WRITES") is not False
            or config.get("VERIFIED") is not True or config.get("WRITE_ALLOWED") is not True
            or config.get("LINEAGE_GAP_COUNT") != 0
            or any(not config[k].split(".")[0].endswith("_DEV") for k in ("TARGET_DIM", "TARGET_FACT"))):
        raise ValueError("Expected COMMIT mode and the same write-enabled DEV Catalog route.")
    _load_effective_route(config, require_write=True, route=ctx["route"])
    if "check_before_commit" not in signature(validate_and_load_oscal).parameters:
        raise ValueError("Install the before-commit check and run the original Cell 6.")
    if (preview.get("status") != "PREVIEW_PASSED_NO_TARGET_DML" or preview.get("writes_executed") is not False
            or preview.get("expected_changes") != expected or any(preview.get(k) != v for k, v in graph_size.items())
            or any(any(preview[k].values()) for k in ("approved_retirement", "identity_migration"))):
        raise ValueError("Step 8 no longer matches the reviewed edition.")

    def same_document(left, right):
        if type(left) is not type(right):
            return False
        if isinstance(left, dict):
            return left.keys() == right.keys() and all(same_document(left[k], right[k]) for k in left)
        if isinstance(left, list):
            return len(left) == len(right) and all(same_document(a, b) for a, b in zip(left, right))
        return left == right

    def verify_prepared(prepared):
        def require(ok, code):
            if not ok:
                raise LoadError(code)

        names = prepared["names"]
        require(prepared["graph"] == graph_size and prepared["changes"] == expected, "EDITION_CHANGE_COUNTS_DIFFER")
        require("M" not in names and not any(prepared["retirement_counts"].values())
                and not any(prepared.get("identity_migration", {}).values()), "EDITION_MIGRATION_OR_RETIREMENT")
        nodes, edges = session.table(names["N"]), session.table(names["E"])
        ids = nodes.select("SOURCE_RECORD_ID").distinct().limit(2).collect()
        require(len(ids) == 1 and ids[0]["SOURCE_RECORD_ID"] == edition, "EDITION_SCOPE_CHANGED")
        candidate, schema = validate_preview_catalog(nodes, edges)
        require(schema["status"] == "PASS" and same_document(candidate, document), "EDITION_DOCUMENT_CHANGED")

        # Read the candidate and baseline frozen for this transaction.
        baseline = dict(config, TARGET_DIM=names["BD"], TARGET_FACT=names["BF"])
        comparison = catalog_review_rows({"nodes": nodes, "edges": edges}, baseline)
        paths, new_edges = {}, []
        totals = {"D": Counter(), "F": Counter()}
        groups = Counter()
        for row in comparison.to_local_iterator():
            kind, op = row["KIND"], row["OPERATION"]
            require(kind in totals and op in expected[kind], "EDITION_IDENTITY_OR_OPERATION_CHANGED")
            totals[kind][op] += 1
            if kind == "D":
                path = row["LOCATION"]
                paths[row["KEY_TEXT"]] = path
                if op == "UPDATES":
                    fields = ", ".join(sorted(json.loads(row["DETAIL"])))
                    groups["updated node", path, fields] += 1
                elif op == "INSERTS":
                    groups["inserted node", path, ""] += 1
            elif op == "INSERTS":
                new_edges.append((row["LOCATION"], row["DESTINATION"]))
        for parent, child in new_edges:
            require(parent in paths and child in paths, "EDITION_EDGE_ENDPOINT_CHANGED")
            groups["inserted edge", paths[parent], paths[child]] += 1
        require(all(totals[k][op] == n for k, counts in expected.items() for op, n in counts.items())
                and groups == approved, "EDITION_REVIEW_CHANGED")
        print("Verified the approved edition and change groups before target writes.", flush=True)

    receipts = globals().setdefault("catalog_single_edition_receipts", {})
    key = (edition, config["RUN_ID"])
    if key in receipts:
        if receipts[key].get("status") == "COMMITTED_AND_VERIFIED":
            print("Previously saved in this session:", edition, "COMMITTED_AND_VERIFIED")
            return receipts[key]
        raise ValueError("This save was already attempted. Reconcile its receipt before retrying.")
    receipts[key] = {"status": "SAVE_STARTED"}
    try:
        saved = validate_and_load_oscal(
            graph["nodes"], graph["edges"], dict(config, EXECUTE_WRITES=True),
            check_before_commit=verify_prepared,
        )
    except LoadError as error:
        receipts[key] = dict(error.details)
        print("Save stopped:", error.code, "phase:", error.details.get("phase"),
              "persisted:", error.details.get("persisted"), flush=True)
        raise
    receipts[key] = saved
    if (saved["status"] != "COMMITTED_AND_VERIFIED" or saved["committed"] is not True
            or saved["persisted"] is not True or saved["expected_changes"] != expected):
        receipts[key] = dict(saved, status="SAVE_RECEIPT_INCONSISTENT")
        raise RuntimeError("Inspect the save receipt before any retry.")
    print(f"COMMITTED_AND_VERIFIED  edition {edition}  nodes={saved['nodes']}  edges={saved['edges']}")
    return saved


catalog_edition_save = save_reviewed_catalog_edition()
```

A successful database readback prints `COMMITTED_AND_VERIFIED  edition 7220050  nodes=5521  edges=5520`. After the attempt, restore `run.mode` to `PREVIEW`, save the config, and run only the original Cell 1. If the session disconnects or the commit outcome is unclear, check the stored edition and receipt before retrying.

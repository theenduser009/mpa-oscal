# Map the Catalog edition’s last-modified timestamp

Use this page in your existing Snowflake mapper notebook. The Catalog version check already passed for edition `7220050`. The next check is whether Archer’s `LAST_UPDATED` appears as `catalog.metadata.last-modified` in UTC.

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

<details>
<summary>Package export and validation tools for later</summary>

[Download the package export notebook](https://raw.githubusercontent.com/theenduser009/mpa-oscal/1a6784b2a6679a8965e7057143deca0eecb767cc/packages/build-oscal-json-packages.ipynb) · [Download the offline package validator](https://github.com/theenduser009/mpa-oscal/raw/1a6784b2a6679a8965e7057143deca0eecb767cc/packages/validate-oscal-export.html)

</details>

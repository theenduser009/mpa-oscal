# Apply the Component Definition UTC fix in Snowflake DEV

Open your existing seven-cell mapper notebook. This update uses UTC for Control Standards’ `LAST_UPDATED` fallback when the source timestamp has no offset.

## 1. Edit Cell 4

[Open the two replacement functions as a Python file](cell-4-utc-functions.py). In Snowflake, find the cell that defines `_native_catalog_timestamp`.

Find `def _native_catalog_timestamp(` and replace that entire function with this block.

```python
def _native_catalog_timestamp(value, *, assume_utc=False):
    """Normalize a date or timestamp, preserving offsets and fractional precision."""
    if not isinstance(value, str):
        return None
    match = re.fullmatch(
        r"(?P<date>[0-9]{4}-[0-9]{2}-[0-9]{2})"
        r"(?:[Tt ](?P<hour>[0-9]{2}):(?P<minute>[0-9]{2}):(?P<second>[0-9]{2})"
        r"(?P<fraction>\.[0-9]{1,9})?(?P<zone>[Zz]|[+-][0-9]{2}:?[0-9]{2})?)?",
        value.strip(),
    )
    if match is None:
        return None
    date = match["date"]
    try:
        datetime.date.fromisoformat(date)
    except ValueError:
        return None
    if match["hour"] is None:
        return date
    zone = match["zone"]
    if zone is None:
        if not assume_utc:
            return None
        zone = "Z"
    hour, minute, second = (match[part] for part in ("hour", "minute", "second"))
    if int(hour) > 23 or int(minute) > 59 or int(second) > 59:
        return None
    if zone.upper() == "Z":
        zone = "Z"
    else:
        if int(zone[1:3]) > 23 or int(zone[-2:]) > 59:
            return None
        zone = f"{zone[:3]}:{zone[-2:]}"
    return f"{date}T{hour}:{minute}:{second}{match['fraction'] or ''}{zone}"
```

In the same cell, find `def _enrich_component_projection_metadata(` and replace that entire function with this block.

```python
def _enrich_component_projection_metadata(payload, source_obj, source_id, context):
    if not _component_preview_text(payload.get("title"), single_line=True):
        payload.pop("title", None)
    timestamp = _native_catalog_timestamp(payload.pop("last-modified", None))
    if not timestamp or "T" not in timestamp:
        fallback = context["config"].get("COMPONENT_TIMESTAMP_FALLBACK_FIELD")
        if fallback:
            timestamp = _native_catalog_timestamp(
                resolve_json_path(source_obj, fallback),
                assume_utc=context["config"].get("COMPONENT_TIMESTAMP_FALLBACK_TIMEZONE") == "UTC",
            )
    if timestamp and "T" in timestamp:
        payload["last-modified"] = timestamp
    entry = context["projected_components"].get(source_id)
    if entry is not None:
        if entry["roles"]:
            payload["roles"] = [{"id": role_id, "title": title} for role_id, title in sorted(entry["roles"].items())]
        if entry["parties"]:
            payload["parties"] = list(entry["parties"].values())
    if not {"title", "last-modified", "version", "oscal-version"}.issubset(payload):
        context["graph_report"]["COMPONENT_DEFINITION_MAPPING"]["missing_document_metadata"] += 1
```

## 2. Edit routes_config.json

Find the route with `source_key` equal to `source-two-control-standards` and `model` equal to `COMPONENT_DEFINITION`. Inside its `constant_values`, replace the existing `COMPONENT_TIMESTAMP_FALLBACK_FIELD` line with these two entries. Keep a trailing comma on the second entry if another entry follows it.

```json
"COMPONENT_TIMESTAMP_FALLBACK_FIELD": "LAST_UPDATED",
"COMPONENT_TIMESTAMP_FALLBACK_TIMEZONE": "UTC"
```

For this DEV preview, set that route’s `write_allowed` to `false`. At the top of the file, replace the **value** of `"run"` with this object.

```json
{
  "source_keys": ["source-two-control-standards"],
  "models": ["COMPONENT_DEFINITION"],
  "mode": "PREVIEW"
}
```

## 3. Run the preview

Save Cell 4 and the updated `routes_config.json` in the notebook. Run Cells 1 through 7 in order. Look for `PREVIEW_COMPLETE` in Cell 7. For example, a fallback of `2026-01-20 12:34:56.789` should produce `2026-01-20T12:34:56.789Z` in `metadata.last-modified`.

Preview runs in memory. After the updated mapping is saved through the DEV load, compare `EXPECTED_FROM_UNZONED_UTC_FALLBACK` and `SAVED_LAST_MODIFIED` for the test standard, then re-export the ZIP and validate it. [Copy the read-only verification SQL](../sql/CHECK_COMPONENT_LAST_MODIFIED.sql)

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

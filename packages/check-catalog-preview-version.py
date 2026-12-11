# In a fresh Catalog PREVIEW session, run Cells 1 through 4, then this Python cell.
# Read one selected edition and use Cell 4 to project its Catalog metadata.
def check_catalog_edition_version(edition_id):
    route = ("source-two-source", "CATALOG")
    if OSCAL_LOAD_MODE != "PREVIEW" or tuple(SELECTED_ROUTES) != (route,):
        raise ValueError("Select only source-two-source / CATALOG in PREVIEW and run Cells 1 through 4.")

    context, = MAPPING_CONTEXTS
    if context["routing_report"]["STATUS"] != "READY":
        raise ValueError("Cell 3 must report READY for the Catalog mapping.")
    # Isolate the mapper's per-run counters from the notebook's compiled context.
    context = dict(context, config=dict(context["config"]))
    config = context["config"]
    _prepare_model_context(context, route[1], config["SOURCE_SYSTEM_NAME"], config["SOURCE_TABLE_NAME"])

    source = SOURCE_INPUTS[route[0]]["source_df"]
    rows = (source.filter(source["SOURCE_RECORD_ID"] == edition_id)
            .select("SOURCE_RECORD_ID", "CURATED_JSON").limit(2).collect())
    if len(rows) != 1:
        raise ValueError(f"Expected one selected source row for edition {edition_id}, found {len(rows)}.")

    source_document = _metadata_parse(rows[0], context)
    registry_row, = (r for r in _canonical_registry_rows(None, route[1], context)
                     if r["element_path"] == "catalog.metadata")
    instances = _metadata_instances(source_document, edition_id, registry_row, context)
    if len(instances) != 1:
        raise ValueError(f"Expected one Catalog metadata object, found {len(instances)}.")
    version = instances[0]["payload"].get("oscal-version")
    if version != "1.2.3":
        raise ValueError(f"Edition {edition_id} produced catalog.metadata.oscal-version={version!r}; expected '1.2.3'.")
    print(f"PASS  edition {edition_id}  catalog.metadata.oscal-version = {version}")


check_catalog_edition_version("7220050")

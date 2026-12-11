# Run in a Python cell after Cell 7 of the Component Definition preview.
route = ("source-two-control-standards", "COMPONENT_DEFINITION")
preview_nodes = MODEL_GRAPHS[route]["nodes"]

preview_nodes.filter(
    "SOURCE_RECORD_ID = '876783' AND ELEMENT_PATH = 'component-definition.metadata'"
).select_expr(
    "SOURCE_RECORD_ID",
    """PARSE_JSON(METADATA_JSON):"last-modified"::VARCHAR AS LAST_MODIFIED""",
).show()

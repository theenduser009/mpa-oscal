# In the existing mapper Cell 4, replace each function with the matching definition below.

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

# Map the Catalog edition revision timestamp

On the Archer Authoritative Source edition, `LAST_UPDATED` records the last change to the edition content. An edition timestamp without an offset is UTC. This rule maps that value to `catalog.metadata.last-modified`. The existing `last-updated` property also retains the source text.

Use the Catalog `PREVIEW` selection that passed the version check. Apply these three small edits to the files your notebook currently uses.

### 1. Add the timestamp mapping to mapping.csv

Search for the exact target `catalog.metadata.last-modified` on the `source-two-source` route. If that mapping already exists, update it to the rule below. Otherwise append this single data row, in the existing 23-column order. The edition’s `OSCAL_VERSION` row has already passed its check.

```csv
LAST_UPDATED,Catalog - Metadata,catalog.metadata.last-modified,Map the edition content revision time to UTC. Interpret an unzoned value as UTC. Preserve the instant and fractional precision.,APPROVED,date-time-assume-utc,source-two-source,omit,N,FIELD,,,,,,,,,,,,,catalog-edition:metadata:last-modified
```

### 2. Register the transform in Python Cell 3

Find `METADATA_TRANSFORM_IDS = {`. Add this line immediately after the opening brace, inside the set.

```python
    "date-time-assume-utc",
```

### 3. Add the transform to Python Cell 4

Inside `def _metadata_transform(row, value, context):`, find the line `    if transform == "date":`. Insert this block immediately **above** that line at the same indentation. It uses the timestamp parser installed for the Component Definition UTC fix.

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

Missing values follow the CSV’s omit policy. The transform outputs UTC with a final `Z`. It honors any explicit source offset and preserves all fractional digits. A populated date without a time, or an invalid timestamp, raises a mapping error.

### Verify one edition in Snowflake

Save the CSV and the two Python cells. With `source-two-source` and `CATALOG` selected in `PREVIEW`, run Cells 1 through 4. Paste the [read-only Python check](check-catalog-preview-last-modified.py) into a separate Python cell below Cell 4 and run just that cell. It prints the source and mapped timestamps for edition `7220050`. A match prints the following line.

```text
PASS  Catalog last-modified matches the edition timestamp.
```

This run checks one edition’s in-memory projection. A full Catalog preview, a DEV save and validation of a regenerated export are separate steps.

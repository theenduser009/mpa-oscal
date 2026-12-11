# Mapping changes for the OSCAL export

Apply these edits to the files your Snowflake notebook loads. Start with the Component Definition route in DEV Preview. Compare entries by source key, model and target path so an existing mapping is only edited once.

## Component Definition

In `routes_config.json`, find the route with `source_key` = `source-two-control-standards` and `model` = `COMPONENT_DEFINITION`. Under its existing `constant_values`, keep `COMPONENT_TIMESTAMP_FALLBACK_FIELD` set to `LAST_UPDATED` and add `COMPONENT_TIMESTAMP_FALLBACK_TIMEZONE` with the string value `UTC` if absent. The updated Cell 4 reads that setting when the fallback timestamp lacks an offset. Use the [two Cell 4 replacements and exact DEV Preview settings](component-last-modified-utc.md). The prior ZIP requires a new export after the corrected mapping is saved in DEV.

## Findings on the other six models

| Model | What the validation report shows | What to change or confirm |
| --- | --- | --- |
| Catalog | Missing `metadata.oscal-version` and `metadata.last-modified`. | On the edition route (`source-two-source`, `CATALOG`), check for `OSCAL_VERSION` = `1.2.3` in `constant_values`. In `mapping.csv`, map that config value to `catalog.metadata.oscal-version` if the row is absent. For `last-modified`, confirm which timestamp represents an edition revision and its timezone. The UTC confirmation covered Control Standards. |
| Profile | Missing `imports`, `metadata.title`, `metadata.last-modified` and `metadata.version`. | Map the profile title, revision timestamp and document version. Build each import from the intended catalog edition and the applicable control selection. `metadata.version` describes the document revision. The schema version belongs in `metadata.oscal-version`. |
| System Security Plan | Missing `import-profile`. `metadata.published` and `metadata.last-modified` fail the OSCAL date-time checks. | Resolve the profile for the package, then write its import href. Check the two SSP timestamp inputs and their timezone before formatting them. |
| Assessment Plan | Missing `metadata`, `import-ssp` and `reviewed-controls`. One package also has a non-string `tasks[0].remarks`. | Populate document metadata, link the governing SSP, and map the controls in scope for this assessment. Inspect the task remarks source and emit its actual text when present. |
| Assessment Results | Missing `metadata`, `import-ap` and the first result’s `title`, `description` and `start` in the displayed sample. | Map document metadata and the recorded assessment details. Use the plan or revision the assessor actually used for `import-ap.href`. The Archer field or selection rule is still open. |
| Plan of Action and Milestones | Missing `metadata` and `poam-items`. | Map document metadata and actual remediation records. If a package has no items, report that condition in the export receipt. An empty or invented item cannot establish a remediation record. |

## Catalog version mapping

If your `mapping.csv` uses the same 23 columns as the Git copy and the edition route has no row for this target, append the row below. If a row already writes this path on the same route, review it for `VALUE_SOURCE=CONFIG` before adding anything.

```csv
OSCAL_VERSION,Catalog - Metadata,catalog.metadata.oscal-version,Version of the target OSCAL model.,APPROVED,direct,source-two-source,omit,N,CONFIG,,,,,,,,,,,,,catalog-edition:metadata:oscal-version
```

The row compiled locally and produced `catalog.metadata.oscal-version` = `1.2.3` on a test edition. To verify it in DEV, select `source-two-source` and `CATALOG` in a separate Preview run. The Component Definition Preview exercises its own route.

## Check the complete findings

The earlier validator counted all schema findings but saved only the first five per document. Download the [updated offline validator](validate-oscal-export.html), open it locally, select the same extracted export folder, and click **Validate export**, then **Download validation report**. Check each file’s `findings` array in `oscal-schema-results.json`. Its length should match `finding_count`. The page still displays five examples per file.

The receipt also recorded nine missing hrefs and three missing or invalid profile import lists across the three packages. Validate these links against their intended targets after the source relationships are mapped.

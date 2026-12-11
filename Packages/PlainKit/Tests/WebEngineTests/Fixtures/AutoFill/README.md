# AutoFill detection corpus

Forms written for this repo in the shape real checkouts have (their field names, ids, labels,
placeholders and `autocomplete` use), not copies of any site's page. Each field says what the
classifier must answer in `data-expect`: a kind (`AutoFillKind`), or `-` for a field Plain must
leave alone. `AutoFillCorpusTests` loads each in a web view, lets the engine's script describe the
fields, and counts the answers.

# taskrunner

A minimal task runner that reads a YAML config and executes registered tasks.

## Config format

The config parser (`config/internal/yaml`) reads flat YAML, one
`key: value` per line. A key is letters, digits and underscores, and the
value must not be empty. Blank lines and lines starting with `#` are
skipped. Leading whitespace is ignored, so an indented `key: value` reads
as a top-level key. Any other line is an error ("malformed YAML"),
including a key with a hyphen and the parent line of a nested block
(`runner:` has no value).

# Quill-YAML

YAML 1.2 support for quill, using the core schema.

## Usage

```kestrel
import quill.yaml.(Yaml, toYaml, fromYaml)

let config = try fromYaml[Config]("name: app\nports: [80, 443]\n");
let text = try toYaml(config);
let docs = try parseYamlDocuments(stream);   // several `---` documents
```

- Reads block and flow collections; plain, quoted and block (`|`, `>`, with
  chomping and indentation indicators) scalars; anchors and aliases; comments;
  explicit `? key` entries with scalar keys; and `---` / `...` markers.
- Plain scalars resolve by the YAML 1.2 core schema: `null`, `~` and empty are
  null, only `true` / `false` are booleans (so `on` and `yes` stay strings),
  `0o` and `0x` are integers, and `.inf` / `.nan` are floats. Quoted scalars are
  always strings.
- Mappings keep their key order. Duplicate keys are an error.
- Not supported, each with an error naming it: collections or aliases as keys,
  `?` inside flow mappings, and tags other than the core `!!str`, `!!int`,
  `!!float`, `!!bool`, `!!null`, `!!seq` and `!!map`. `<<` merge keys (YAML 1.1)
  are ordinary keys.
- Nesting is capped at 512 levels, and aliases may copy in at most 1,000,000
  values in total, so alias "bombs" fail instead of exhausting memory.
- Encoding writes block style with 2-space indentation and quotes a string only
  when it would otherwise read back differently.
- Content type: `application/yaml`

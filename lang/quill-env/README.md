# Quill-Env

`.env` (dotenv) file support for quill.

## Usage

```kestrel
import quill.env.(Env, fromEnv)

let v = try Env.decode("PORT=8080\nexport NAME=\"my app\" # comment\n");
// .Obj(["PORT": .Text("8080"), "NAME": .Text("my app")])
```

- `#` comments, `export ` prefixes, unquoted (trimmed), `'single'` (literal) and
  `"double"` (escaped, multiline) values.
- A repeated key keeps its last value.
- `${VAR}` references are left as written; the parser never reads the process
  environment.
- Encoding writes `KEY=value` lines and double-quotes values that need it.

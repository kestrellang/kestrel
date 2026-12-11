# Quill-Form

`application/x-www-form-urlencoded` support for quill: HTML form bodies and
URL query strings.

## Usage

```kestrel
import quill.form.(Form, fromForm, toForm)

let v = try Form.decode("q=kestrel+lang&tag=a&tag=b");
// .Obj(["q": .Str("kestrel lang"), "tag": .Arr([.Str("a"), .Str("b")])])

let search = try fromForm[Search]("q=birds&tag=hawk");
let body = try toForm(search);
```

- A form decodes to a flat object of strings; a repeated key becomes an array.
- Values stay strings: a form carries no types.
- Encoding accepts strings, numbers, booleans and arrays of them; `.Null` is
  omitted. Everything but `A-Z a-z 0-9 * - . _` is percent-encoded, and spaces
  become `+`.
- Content type: `application/x-www-form-urlencoded`

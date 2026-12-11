# Quill-Form

`application/x-www-form-urlencoded` support for quill: HTML form bodies and
URL query strings.

## Usage

```kestrel
import quill.form.(Form, fromForm, toForm)

let v = try Form.decode("q=kestrel+lang&tag=a&tag=b");
// .Obj(["q": .Text("kestrel lang"), "tag": .Arr([.Text("a"), .Text("b")])])

let search = try fromForm[Search]("q=birds&tag=hawk");
let body = try toForm(search);
```

- A form decodes to a flat object of untyped `.Text`; a repeated key becomes an
  array.
- A form carries no types, so `.Text` becomes what the target field asks for:
  `page=2` fills an `Int64`, and `zip=02139` stays `"02139"` in a `String`.
- Encoding accepts strings, numbers, booleans and arrays of them; `.Null` is
  omitted. Everything but `A-Z a-z 0-9 * - . _` is percent-encoded, and spaces
  become `+`.
- Content type: `application/x-www-form-urlencoded`

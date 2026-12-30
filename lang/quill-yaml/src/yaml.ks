/// YAML 1.2 for the quill framework.
///
/// `Yaml` decodes one document with the core schema and encodes in block
/// style. Mappings keep their key order. `toYaml` and `fromYaml` combine
/// (de)serialization and encoding; `parseYamlDocuments` reads a stream
/// of several `---`-separated documents.
///
/// # Examples
///
/// ```
/// let v = try Yaml.decode("name: app\nports: [80, 443]\n");
/// let config = try fromYaml[Config](text);
/// let text = try toYaml(config);
/// ```

module quill.yaml

import quill.value.(Value)
import quill.error.(SerializeError, DeserializeError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.yaml.parser.(parseYaml)
import quill.yaml.emitter.(emitYaml)

/// YAML as a quill `Format`.
public struct Yaml: Format {
    /// YAML is text.
    type Encoded = String

    /// Encodes a `Value` as one block-style document. Never fails.
    public static func encode(value: Value) -> String throws SerializeError {
        emitYaml(value)
    }

    /// Decodes a single YAML document.
    ///
    /// # Errors
    ///
    /// Throws a `.Syntax` `DeserializeError` for malformed YAML, an
    /// unsupported feature, or more than one document.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseYaml(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `"application/yaml"` (RFC 9512).
    public static func contentType() -> String { "application/yaml" }
}

/// Serializes any `Serialize` value as a YAML document.
public func toYaml[T](value: T) -> String throws SerializeError where T: Serialize {
    emitYaml(try value.toValue())
}

/// Parses one YAML document and deserializes it as `T`.
public func fromYaml[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Yaml.decode(source))
}

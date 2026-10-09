/// JSON value types a [JsonProperty] can describe.
enum JsonPropertyType {
  /// A JSON number.
  number,

  /// A JSON array.
  array,

  /// A JSON string.
  string,

  /// A JSON object.
  object,

  /// A JSON boolean.
  boolean,
}

/// The schema flavour a provider accepts.
enum SchemaDialect {
  /// Gemini responseJsonSchema: uppercase type names, no additionalProperties.
  gemini,

  /// Anthropic output_config json_schema: lowercase, additionalProperties:false.
  claude,

  /// OpenAI strict json_schema: like claude plus minimum/maximum.
  openaiStrict,

  /// OpenAI-compatible endpoints (Lyceum etc.): like claude, no min/max.
  compat,
}

String _typeName(JsonPropertyType type, SchemaDialect d) =>
    d == SchemaDialect.gemini ? type.name.toUpperCase() : type.name;

Map<String, dynamic> _objectSchema(
  Map<String, JsonProperty> properties,
  List<String>? requiredProperties,
  SchemaDialect d,
) {
  final result = <String, dynamic>{
    'type': _typeName(JsonPropertyType.object, d),
    'properties': properties.map((k, v) => MapEntry(k, v.toSchema(d))),
    'required': requiredProperties ?? properties.keys.toList(),
  };
  if (d != SchemaDialect.gemini) {
    result['additionalProperties'] = false;
  }
  return result;
}

/// One named property of a structured output schema.
abstract class JsonProperty {
  /// The property name (the JSON key).
  final String name;

  /// The JSON type of the property.
  final JsonPropertyType type;

  /// Creates a property with [name] and [type].
  JsonProperty(this.name, this.type);

  /// Renders this property's schema in dialect [d].
  Map<String, dynamic> toSchema(SchemaDialect d);

  /// API-compatible shorthand: gemini dialect when [isGemini], claude otherwise.
  Map<String, dynamic> toJson({bool isGemini = false}) =>
      toSchema(isGemini ? SchemaDialect.gemini : SchemaDialect.claude);
}

/// A string property.
class StringProperty extends JsonProperty {
  /// Creates a string property named [name].
  StringProperty(String name) : super(name, JsonPropertyType.string);

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) => {'type': _typeName(type, d)};
}

/// A number property; [minimum]/[maximum] are only emitted in openaiStrict.
class NumberProperty extends JsonProperty {
  /// Optional lower bound (openaiStrict only).
  final num? minimum;

  /// Optional upper bound (openaiStrict only).
  final num? maximum;

  /// Creates a number property named [name].
  NumberProperty(String name, {this.minimum, this.maximum}) : super(name, JsonPropertyType.number);

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) {
    final result = <String, dynamic>{'type': _typeName(type, d)};
    if (d == SchemaDialect.openaiStrict) {
      if (minimum != null) result['minimum'] = minimum;
      if (maximum != null) result['maximum'] = maximum;
    }
    return result;
  }
}

/// A boolean property.
class BooleanProperty extends JsonProperty {
  /// Creates a boolean property named [name].
  BooleanProperty(String name) : super(name, JsonPropertyType.boolean);

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) => {'type': _typeName(type, d)};
}

/// An array property of primitives or objects.
class ArrayProperty extends JsonProperty {
  /// The type of each item.
  final JsonPropertyType itemsType;

  /// Item properties when [itemsType] is object.
  final Map<String, JsonProperty>? objectProperties;

  /// Required item keys; null means all keys of [objectProperties].
  final List<String>? requiredItemProperties;

  /// Creates an array property named [name].
  ArrayProperty(String name, {required this.itemsType, this.objectProperties, this.requiredItemProperties})
    : super(name, JsonPropertyType.array);

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) {
    final result = <String, dynamic>{'type': _typeName(type, d)};
    final props = objectProperties;
    if (itemsType == JsonPropertyType.object && props != null) {
      result['items'] = _objectSchema(props, requiredItemProperties, d);
    } else {
      result['items'] = {'type': _typeName(itemsType, d)};
    }
    return result;
  }
}

/// An object property with nested [properties].
class ObjectProperty extends JsonProperty {
  /// The nested properties, keyed by name.
  final Map<String, JsonProperty> properties;

  /// Required keys; null means all keys of [properties].
  final List<String>? requiredProperties;

  /// Creates an object property named [name].
  ObjectProperty(String name, {required this.properties, this.requiredProperties})
    : super(name, JsonPropertyType.object);

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) => _objectSchema(properties, requiredProperties, d);
}

/// Renders the root object schema of a structured call: all [props] required,
/// additionalProperties:false in every dialect except gemini.
Map<String, dynamic> renderRootSchema(List<JsonProperty> props, SchemaDialect d) {
  final result = <String, dynamic>{
    'type': _typeName(JsonPropertyType.object, d),
    'properties': {for (final p in props) p.name: p.toSchema(d)},
    'required': props.map((p) => p.name).toList(),
  };
  if (d != SchemaDialect.gemini) {
    result['additionalProperties'] = false;
  }
  return result;
}

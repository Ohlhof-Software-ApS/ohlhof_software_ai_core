import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:test/test.dart';

void main() {
  final array = ArrayProperty(
    'items',
    itemsType: JsonPropertyType.object,
    objectProperties: {
      'title': StringProperty('title'),
      'tags': ArrayProperty('tags', itemsType: JsonPropertyType.string),
    },
  );
  final flag = BooleanProperty('ok');
  final score = NumberProperty('score', minimum: 0, maximum: 1);
  final obj = ObjectProperty(
    'meta',
    properties: {'a': StringProperty('a'), 'b': NumberProperty('b')},
    requiredProperties: const ['a'],
  );

  for (final d in [SchemaDialect.gemini, SchemaDialect.claude, SchemaDialect.compat, SchemaDialect.openaiStrict]) {
    group(d.name, () {
      test('array of objects with nested array', () {
        expect(array.toSchema(d), {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'title': {'type': 'string'},
              'tags': {
                'type': 'array',
                'items': {'type': 'string'},
              },
            },
            'required': ['title', 'tags'],
            'additionalProperties': false,
          },
        });
      });
      test('primitives', () {
        expect(flag.toSchema(d), {'type': 'boolean'});
        if (d == SchemaDialect.openaiStrict) {
          expect(score.toSchema(d), {'type': 'number', 'minimum': 0, 'maximum': 1});
        } else {
          expect(score.toSchema(d), {'type': 'number'});
        }
      });
      test('object with explicit required', () {
        expect(obj.toSchema(d), {
          'type': 'object',
          'properties': {
            'a': {'type': 'string'},
            'b': {'type': 'number'},
          },
          'required': ['a'],
          'additionalProperties': false,
        });
      });
    });
  }

  test('toJson(isGemini) renders standard lowercase Gemini 4 JSON Schema', () {
    expect(flag.toJson(isGemini: true), {'type': 'boolean'});
    expect(flag.toJson(), {'type': 'boolean'});
  });

  group('renderRootSchema', () {
    final props = <JsonProperty>[StringProperty('summary'), flag];
    for (final d in [SchemaDialect.gemini, SchemaDialect.claude]) {
      test(d.name, () {
        expect(renderRootSchema(props, d), {
          'type': 'object',
          'properties': {
            'summary': {'type': 'string'},
            'ok': {'type': 'boolean'},
          },
          'required': ['summary', 'ok'],
          'additionalProperties': false,
        });
      });
    }
  });
}

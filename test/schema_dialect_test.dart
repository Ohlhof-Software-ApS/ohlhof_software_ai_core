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

  group('gemini', () {
    const d = SchemaDialect.gemini;
    test('array of objects with nested array', () {
      expect(array.toSchema(d), {
        'type': 'ARRAY',
        'items': {
          'type': 'OBJECT',
          'properties': {
            'title': {'type': 'STRING'},
            'tags': {
              'type': 'ARRAY',
              'items': {'type': 'STRING'},
            },
          },
          'required': ['title', 'tags'],
        },
      });
    });
    test('primitives', () {
      expect(flag.toSchema(d), {'type': 'BOOLEAN'});
      expect(score.toSchema(d), {'type': 'NUMBER'});
    });
    test('object with explicit required', () {
      expect(obj.toSchema(d), {
        'type': 'OBJECT',
        'properties': {
          'a': {'type': 'STRING'},
          'b': {'type': 'NUMBER'},
        },
        'required': ['a'],
      });
    });
  });

  for (final d in [SchemaDialect.claude, SchemaDialect.compat, SchemaDialect.openaiStrict]) {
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

  test('toJson(isGemini) matches the API helper', () {
    expect(flag.toJson(isGemini: true), {'type': 'BOOLEAN'});
    expect(flag.toJson(), {'type': 'boolean'});
  });

  group('renderRootSchema', () {
    final props = <JsonProperty>[StringProperty('summary'), flag];
    test('gemini', () {
      expect(renderRootSchema(props, SchemaDialect.gemini), {
        'type': 'OBJECT',
        'properties': {
          'summary': {'type': 'STRING'},
          'ok': {'type': 'BOOLEAN'},
        },
        'required': ['summary', 'ok'],
      });
    });
    test('claude', () {
      expect(renderRootSchema(props, SchemaDialect.claude), {
        'type': 'object',
        'properties': {
          'summary': {'type': 'string'},
          'ok': {'type': 'boolean'},
        },
        'required': ['summary', 'ok'],
        'additionalProperties': false,
      });
    });
  });
}

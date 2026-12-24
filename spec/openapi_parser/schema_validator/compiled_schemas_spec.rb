require_relative '../../spec_helper'

RSpec.describe OpenAPIParser::SchemaValidator::CompiledSchemas do
  let(:openapi_version) { '3.0.3' }
  let(:root) do
    OpenAPIParser.parse({
      'openapi' => openapi_version,
      'paths' => {},
      'components' => {
        'schemas' => {
          'Node' => {
            'type' => 'object',
            'required' => ['id'],
            'additionalProperties' => false,
            'properties' => {
              'id' => {'type' => 'integer', 'minimum' => 1},
              'ratio' => {'type' => 'number'},
              'done' => {'type' => 'boolean'},
              'note' => {'type' => 'string', 'nullable' => true},
              'name' => {'type' => 'string'},
              'at' => {'type' => 'string', 'format' => 'date-time'},
              'either' => {'oneOf' => [{'type' => 'integer'}, {'type' => 'boolean'}]},
              'tags' => {'type' => 'array', 'maxItems' => 2, 'items' => {'type' => 'string', 'enum' => %w[a b]}},
              'children' => {'type' => 'array', 'items' => {'$ref' => '#/components/schemas/Node'}},
              'counts' => {'type' => 'object', 'additionalProperties' => {'type' => 'integer'}},
            },
          },
        },
      },
    }, strict_reference_validation: true)
  end
  let(:schema) { root.components.schemas['Node'] }

  def result_of
    [:valid, yield]
  rescue OpenAPIParser::OpenAPIError => e
    [e.class, e.message]
  end

  # The validators without the compiled schemas.
  def validate_with_validators(value, options)
    coerced, err = OpenAPIParser::SchemaValidator.new(value, schema, options).validate_schema(value, schema)
    raise err if err

    coerced
  end

  values = [
    {'id' => 1},
    {'id' => 1, 'note' => nil, 'ratio' => 1, 'done' => false, 'name' => 'x', 'tags' => ['a'], 'counts' => {'x' => 1}},
    {'id' => '1', 'ratio' => '1.5', 'done' => 'true', 'at' => '2026-01-02T03:04:05Z', 'either' => '1', 'counts' => {'x' => '2'}},
    {'id' => 1, 'children' => [{'id' => 2, 'children' => [{'id' => '3'}]}]},
    {'id' => 1, 'children' => [{'id' => '2', 'children' => [{'id' => 0}]}]},
    {'id' => 1, 'discriminator' => 'x'},
    {'id' => 1, 'other' => 'x'},
    {'id' => 1, 'name' => nil},
    {'id' => 1, 'tags' => %w[a b a]},
    {'id' => 1, 'tags' => ['c']},
    {'id' => 1, 'at' => 'yesterday'},
    {'id' => 1, 'either' => 'x'},
    {'id' => 1.0},
    {'name' => 'x'},
    [],
    nil,
  ].freeze

  [
    {},
    {coerce_value: true},
    {coerce_value: true, datetime_coerce_class: DateTime},
    {datetime_coerce_class: DateTime},
  ].each do |options|
    %w[3.0.3 3.1.0].each do |version|
      context "with #{options} in OpenAPI #{version}" do
        let(:openapi_version) { version }

        values.each do |value|
          it "gives the result of the validators for #{value.inspect}" do
            options_object = OpenAPIParser::SchemaValidator::Options.new(**options)
            expected_input = Marshal.load(Marshal.dump(value))
            input = Marshal.load(Marshal.dump(value))

            expected = result_of { validate_with_validators(expected_input, options_object) }
            expect(result_of { OpenAPIParser::SchemaValidator.validate(input, schema, options_object) }).to eq expected
            expect(input).to eq expected_input
          end
        end
      end
    end
  end

  it 'keeps a loaded document dumpable' do
    options = OpenAPIParser::SchemaValidator::Options.new
    OpenAPIParser::SchemaValidator.validate({'id' => 1}, schema, options)

    loaded = Marshal.load(Marshal.dump(root)).components.schemas['Node']
    expect(OpenAPIParser::SchemaValidator.validate({'id' => 1}, loaded, options)).to eq({'id' => 1})
  end
end

class OpenAPIParser::SchemaValidator
  # Checks values with a lambda for each schema instead of a validator for each value.
  #
  # The lambdas only walk through objects and arrays and accept a value whose class is all
  # its schema asks for. The validators check everything else, so the meaning of the other
  # keywords stays in one place. The lambdas return INVALID without a reason: the caller
  # validates the value again with the validators, which build the error.
  #
  # A value stays unchanged until all of it is valid. Then the coerced values are written.
  class CompiledSchemas
    INVALID = Object.new.freeze

    # Keywords that no validator reads.
    ANNOTATIONS = %w[title description default example examples deprecated readOnly writeOnly xml externalDocs].freeze
    # The keywords the lambdas handle. A schema with any other keyword goes to the validators.
    KEYWORDS = {
      'object' => %w[type nullable properties required additionalProperties],
      'array' => %w[type nullable items minItems maxItems],
      'string' => %w[type nullable format enum pattern minLength maxLength],
      'boolean' => %w[type nullable format enum],
      'integer' => %w[type nullable format enum minimum maximum exclusiveMinimum exclusiveMaximum multipleOf],
      'number' => %w[type nullable format enum minimum maximum exclusiveMinimum exclusiveMaximum multipleOf],
    }.transform_values { |keywords| (keywords + ANNOTATIONS).freeze }.freeze

    # @param [Boolean] coerce_value
    def initialize(coerce_value)
      @coerce_value = coerce_value
      @checks = {}.compare_by_identity
      @root_checks = {}.compare_by_identity
      @mutex = Mutex.new
    end

    # Lambdas cannot be dumped, so a loaded document compiles its schemas again.
    def marshal_dump
      @coerce_value
    end

    def marshal_load(coerce_value)
      initialize(coerce_value)
    end

    # @param [Object] value
    # @param [OpenAPIParser::Schemas::Schema] schema
    # @param [OpenAPIParser::SchemaValidator] validator
    # @return [Object] coerced or original value, or INVALID
    def validate(value, schema, validator)
      check = @mutex.synchronize { @root_checks.fetch(schema) { @root_checks[schema] = root_check(schema) } }
      return INVALID unless check

      changes = []
      result = check.call(value, validator, changes)
      return INVALID if INVALID.equal?(result)

      changes.each { |container, key, coerced| container[key] = validator.adopt(container[key], coerced) }
      result
    end

    private

      # @return [Proc, nil] nil when the validators check the whole value anyway
      def root_check(schema)
        check_for(schema) if %w[object array].include?(compiled_type(schema))
      end

      # @return [Proc] takes a value, the validator and the list of changes to make when the
      #   whole value is valid, and returns the coerced value or INVALID
      def check_for(schema)
        @checks.fetch(schema) do
          check = nil
          # A schema can contain itself, so its children may need the check before it exists.
          @checks[schema] = ->(value, validator, changes) { check.call(value, validator, changes) }
          @checks[schema] = check = build_check(schema)
        end
      end

      def build_check(schema)
        case (type = compiled_type(schema))
        when 'object' then object_check(schema)
        when 'array' then array_check(schema)
        when nil then validator_check(schema)
        else scalar_check(schema, type)
        end
      end

      # @return [String, nil] nil when the validators have to check the schema
      def compiled_type(schema)
        return unless schema.instance_of?(OpenAPIParser::Schemas::Schema) && schema.raw_schema.is_a?(Hash)

        type = single_type(schema)
        keywords = KEYWORDS[type]
        type if keywords && schema.raw_schema.each_key.all? { |key| keywords.include?(key) || key.to_s.start_with?('x-') }
      end

      # 3.1: `type: [string, "null"]` is a nullable string.
      def single_type(schema)
        return schema.type unless schema.type.is_a?(Array)

        types = schema.type - ['null']
        types.first if types.size == 1
      end

      def nullable?(schema)
        return schema.type.include?('null') if schema.type.is_a?(Array)

        schema.nullable && !schema.root.use_3_1_features?
      end

      def validator_check(schema)
        lambda do |value, validator, _changes|
          coerced, err = validator.validate_trial(value, schema)
          err ? INVALID : coerced
        end
      end

      def scalar_check(schema, type)
        nil_check = validator_check(schema)
        type_check = lambda do |value, validator, changes|
          next nil_check.call(value, validator, changes) if value.nil?

          coerced, err = validator.validate_type(value, schema, type)
          err ? INVALID : coerced
        end
        # Only strings have a `format` to check.
        ignored = type == 'string' ? %w[type nullable] : %w[type nullable format]
        return type_check unless ((schema.raw_schema.keys & KEYWORDS[type]) - ANNOTATIONS - ignored).empty?

        # `type` alone is met by a value of the class.
        case type
        when 'string'
          ->(value, validator, changes) { String === value ? value : type_check.call(value, validator, changes) }
        when 'boolean'
          ->(value, validator, changes) { true == value || false == value ? value : type_check.call(value, validator, changes) }
        when 'integer'
          ->(value, validator, changes) { Integer === value ? value : type_check.call(value, validator, changes) }
        when 'number'
          # coerce_value turns an Integer into a Float.
          accept_integer = !@coerce_value
          lambda do |value, validator, changes|
            Float === value || (accept_integer && Integer === value) ? value : type_check.call(value, validator, changes)
          end
        end
      end

      def array_check(schema)
        return validator_check(schema) unless schema.items.nil? || schema.items.is_a?(OpenAPIParser::Schemas::Schema)

        nullable = nullable?(schema)
        min = schema.minItems
        max = schema.maxItems
        item_check = check_for(schema.items) if schema.items
        lambda do |value, validator, changes|
          return value if value.nil? && nullable
          return INVALID unless value.is_a?(Array)
          return INVALID if (max && value.length > max) || (min && value.length < min)
          return value unless item_check

          value.each_with_index do |item, index|
            coerced = item_check.call(item, validator, changes)
            return INVALID if INVALID.equal?(coerced)

            changes << [value, index, coerced] if @coerce_value && !coerced.equal?(item)
          end
          value
        end
      end

      def object_check(schema)
        properties = schema.properties || {}
        required = schema.required || []
        additional = schema.additional_properties
        return validator_check(schema) unless required.is_a?(Array) && properties.each_value.all?(OpenAPIParser::Schemas::Schema)
        return validator_check(schema) unless [true, false].include?(additional) || additional.is_a?(OpenAPIParser::Schemas::Schema)

        nullable = nullable?(schema)
        property_checks = properties.transform_values { |property| check_for(property) }
        additional_check = check_for(additional) if additional.is_a?(OpenAPIParser::Schemas::Schema)
        lambda do |value, validator, changes|
          return value if value.nil? && nullable
          return INVALID unless value.is_a?(Hash)
          return INVALID unless required.all? { |key| value.key?(key) }

          value.each do |name, property|
            check = property_checks[name] || additional_check
            unless check
              # ObjectValidator accepts this name in every object.
              return INVALID unless additional || name == 'discriminator'

              next
            end

            coerced = check.call(property, validator, changes)
            return INVALID if INVALID.equal?(coerced)

            changes << [value, name, coerced] if @coerce_value && !coerced.equal?(property)
          end
          value
        end
      end
  end
end

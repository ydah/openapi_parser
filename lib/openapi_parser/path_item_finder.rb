class OpenAPIParser::PathItemFinder
  # A node of the tree of paths split by "/". `entries` are the paths that end at the node.
  PathNode = Struct.new(:literals, :templates, :entries) do
    def self.build
      new({}, {}, [])
    end
  end
  PathEntry = Struct.new(:index, :path, :segments)
  private_constant :PathNode, :PathEntry

  # @param [OpenAPIParser::Schemas::Paths] paths
  def initialize(paths)
    @paths = paths
    # Holds only the path strings: expanding $ref replaces the path items later.
    @path_tree = build_path_tree(paths.path.keys)
    @segment_regexps = {}
  end

  # find operation object and if not exist return nil
  # @param [String, Symbol] http_method like (get, post .... allow symbol)
  # @param [String] request_path
  # @return [Result, nil]
  def operation_object(http_method, request_path)
    if (path_item_object = @paths.path[request_path])
      if (op = path_item_object.operation(http_method))
        return Result.new(path_item_object, op, request_path, {}) # find no path_params path
      end
    end

    # check with path_params
    parse_request_path(http_method, request_path)
  end

  class Result
    attr_reader :path_item_object, :operation_object, :original_path, :path_params
    # @!attribute [r] path_item_object
    #   @return [OpenAPIParser::Schemas::PathItem]
    # @!attribute [r] operation_object
    #   @return [OpenAPIParser::Schemas::Operation]
    # @!attribute [r] path_params
    #   @return [Hash{String => String}]
    # @!attribute [r] original_path
    #   @return [String]

    def initialize(path_item_object, operation_object, original_path, path_params)
      @path_item_object = path_item_object
      @operation_object = operation_object
      @original_path = original_path
      @path_params = path_params
    end
  end

  def parse_path_parameters(schema_path, request_path, parameter_styles = {})
    regexp = segment_regexp(schema_path, parameter_styles)
    return nil unless regexp

    matches = request_path.match(regexp)
    return nil unless matches

    # Match up the captured names with the captured values as a hash
    matches.names.zip(matches.captures).to_h
  end

  private
    # @return [Regexp, nil] nil when the schema path has no parameters
    def segment_regexp(schema_path, parameter_styles)
      key = [schema_path, parameter_styles]
      @segment_regexps.fetch(key) { @segment_regexps[key] = build_segment_regexp(schema_path, parameter_styles) }
    end

    def build_segment_regexp(schema_path, parameter_styles)
      parameters = path_parameters(schema_path)
      return nil if parameters.empty?

      # If there are regex special characters in the path, the regex will
      # be too permissive, so escape the non-parameter parts.
      components = []
      label_segment = false
      unprocessed = schema_path.dup
      parameters.each do |parameter|
        parts = unprocessed.partition(parameter)
        components << Regexp.escape(parts[0]) unless parts[0] == ''
        name = param_name(parameter)
        if parameter_styles[name] == 'label'
          components << "(?<#{name}>\\..*)"
          label_segment = true
        else
          components << "(?<#{name}>.+)"
        end
        unprocessed = parts[2]
      end
      components << Regexp.escape(unprocessed) unless unprocessed == ''

      regex = components.join('')
      regex = "\\A#{regex}\\z" if label_segment
      Regexp.new(regex)
    end

    # @param [Array<String>] paths
    # @return [PathNode]
    def build_path_tree(paths)
      root = PathNode.build
      paths.each_with_index do |path, index|
        segments = path.split('/')
        node = segments.reduce(root) do |parent, segment|
          children = path_parameters(segment).empty? ? parent.literals : parent.templates
          children[segment] ||= PathNode.build
        end
        node.entries << PathEntry.new(index, path, segments)
      end
      root
    end

    # The paths whose literal segments equal the request's, in document order.
    # A templated segment is not checked here.
    # @param [Array<String>] request_segments
    # @return [Array<PathEntry>]
    def candidate_paths(request_segments)
      nodes = request_segments.reduce([@path_tree]) do |parents, segment|
        parents.flat_map { |node| [node.literals[segment], *node.templates.values].compact }
      end
      nodes.flat_map(&:entries).sort_by(&:index)
    end

    def path_parameters(schema_path)
      # OAS3 follows a RFC6570 subset for URL templates
      # https://swagger.io/docs/specification/serialization/#uri-templates
      # A URL template param can be preceded optionally by a "." or ";", and can be succeeded optionally by a "*";
      # this regex returns a match of the full parameter name with all of these modifiers. Ex: {;id*}
      parameters = schema_path.scan(/(\{[\.;]*[^\{\*\}]+\**\})/)
      # The `String#scan` method returns an array of arrays; we want an array of strings
      parameters.collect { |param| param[0] }
    end

    # check if there is a identical path in the schema (without any param)
    def matches_directly?(request_path, http_method)
      @paths.path[request_path]&.operation(http_method)
    end

    def path_parameter_styles(path_item, operation)
      parameters = (path_item.parameters || []) + (operation.parameters || [])
      parameters.each_with_object({}) do |parameter, styles|
        next unless parameter.is_a?(OpenAPIParser::Schemas::Parameter) && parameter.in == 'path'

        styles[parameter.name] = parameter.style
      end
    end

    # check if the path item is a template
    # EXAMPLE: path_template?('{id}') => true
    def path_template?(schema_path_item)
      schema_path_item.start_with?('{') && schema_path_item.end_with?('}')
    end

    # get the parameter name from the schema path item
    # EXAMPLE: param_name('{id}') => 'id'
    def param_name(schema_path_item)
      schema_path_item[1..(schema_path_item.length - 2)]
    end

    # extract params by comparing the request path and the path from schema
    # EXAMPLE:
    # extract_params(['org', '1', 'user', '2', 'edit'], ['org', '{org_id}', 'user', '{user_id}'])
    # => { 'org_id' => 1, 'user_id' => 2 }
    # return nil if the schema does not match
    def extract_params(splitted_request_path, splitted_schema_path, parameter_styles)
      splitted_request_path.zip(splitted_schema_path).reduce({}) do |result, zip_item|
        request_path_item, schema_path_item = zip_item
        next result if schema_path_item == request_path_item && !schema_path_item.include?('{')

        params = parse_path_parameters(schema_path_item, request_path_item, parameter_styles)
        if params
          result.merge!(params)
        else
          return if schema_path_item != request_path_item
        end

        result
      end
    end

    # find all matching paths with parameters extracted
    # EXAMPLE:
    # [
    #    ['/user/{id}/edit', { 'id' => 1 }],
    #    ['/user/{id}/{action}', { 'id' => 1, 'action' => 'edit' }],
    #  ]
    def matching_paths_with_params(request_path, http_method)
      splitted_request_path = request_path.split('/')

      candidate_paths(splitted_request_path).reduce([]) do |result, entry|
        path_item = @paths.path[entry.path]
        operation = path_item.operation(http_method)
        next result unless operation

        parameter_styles = path_parameter_styles(path_item, operation)
        extracted_params = extract_params(splitted_request_path, entry.segments, parameter_styles)
        result << [entry.path, extracted_params] if extracted_params
        result
      end
    end

    # find matching path and extract params
    # EXAMPLE: find_path_and_params('get', '/user/1') => ['/user/{id}', { 'id' => 1 }]
    def find_path_and_params(http_method, request_path)
      return [request_path, {}] if matches_directly?(request_path, http_method)

      matching = matching_paths_with_params(request_path, http_method)

      # if there are many matching paths, return the one with the smallest number of params
      # (prefer /user/{id}/action over /user/{param_1}/{param_2} )
      matching.min_by { |match| match[1].size }
    end

    def parse_request_path(http_method, request_path)
      original_path, path_params = find_path_and_params(http_method, request_path)
      return nil unless original_path # # can't find

      path_item_object = @paths.path[original_path]
      obj = path_item_object.operation(http_method.to_s)
      return nil unless obj

      Result.new(path_item_object, obj, original_path, path_params)
    end
end

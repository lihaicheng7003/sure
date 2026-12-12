class Assistant::Function::SelectTool < Assistant::Function
  def self.name = "select_tool"
  def self.description = "Select the tool you need. Its parameters will be available on your next call."

  def initialize(names)
    @names = names
  end

  def params_schema
    build_schema(properties: { name: { type: "string", enum: @names } }, required: [ "name" ])
  end

  def call(params = {})
    name = params["name"]
    return { selected: name } if @names.include?(name)

    { error: "Unavailable tool", hint: "Choose a name from the supplied list." }
  end
end

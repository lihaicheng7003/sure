module Assistant::TokenEstimator
  BYTES_PER_TOKEN = 4
  SAFETY_FACTOR = 1.25

  def self.estimate(value)
    ((byte_length(value) / BYTES_PER_TOKEN.to_f) * SAFETY_FACTOR).ceil
  end

  def self.byte_length(value)
    case value
    when nil    then 0
    when String then value.bytesize
    when Array  then value.sum { |v| byte_length(v) }
    when Hash   then value.to_json.bytesize
    else value.to_s.bytesize
    end
  end
end

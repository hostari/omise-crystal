require "base64"
require "http/client"
require "json"
require "uri"

module Omise
  VERSION     = "0.3.0"
  API_VERSION = "2019-05-29"

  # A successful transport response. Keeping transport separate makes the client
  # testable without replacing Crystal's HTTP implementation.
  record Response, status : Int32, body : String

  class Error < Exception
  end

  # Raised when the built-in HTTP transport cannot safely complete a request.
  class TransportError < Error
  end

  abstract class Transport
    abstract def request(method : String, uri : URI, headers : HTTP::Headers, body : String?) : Response
  end

  class HTTPTransport < Transport
    DEFAULT_CONNECT_TIMEOUT         = 5.seconds
    DEFAULT_READ_TIMEOUT            = 30.seconds
    DEFAULT_WRITE_TIMEOUT           = 30.seconds
    DEFAULT_MAX_RESPONSE_BODY_BYTES = 1_048_576_i64

    def initialize(@connect_timeout : Time::Span = DEFAULT_CONNECT_TIMEOUT,
                   @read_timeout : Time::Span = DEFAULT_READ_TIMEOUT,
                   @write_timeout : Time::Span = DEFAULT_WRITE_TIMEOUT,
                   @max_response_body_bytes : Int64 = DEFAULT_MAX_RESPONSE_BODY_BYTES)
      raise ArgumentError.new("connect_timeout must be positive") unless @connect_timeout > Time::Span.zero
      raise ArgumentError.new("read_timeout must be positive") unless @read_timeout > Time::Span.zero
      raise ArgumentError.new("write_timeout must be positive") unless @write_timeout > Time::Span.zero
      raise ArgumentError.new("max_response_body_bytes must be positive") unless @max_response_body_bytes > 0
    end

    def request(method : String, uri : URI, headers : HTTP::Headers, body : String?) : Response
      client = HTTP::Client.new(uri)
      client.connect_timeout = @connect_timeout
      client.read_timeout = @read_timeout
      client.write_timeout = @write_timeout
      client.exec(method, uri.request_target, headers, body) do |response|
        output = IO::Memory.new
        IO.copy(response.body_io, output, @max_response_body_bytes)
        if response.body_io.read_byte
          raise TransportError.new("Omise response body exceeds #{@max_response_body_bytes} bytes")
        end
        return Response.new(response.status_code, output.to_s)
      end
      raise TransportError.new("Omise HTTP request completed without a response")
    rescue ex : TransportError
      raise ex
    rescue ex
      raise TransportError.new("Omise HTTP transport failed (#{ex.class})")
    ensure
      client.try &.close
    end
  end

  # Raised when Omise returns a non-2xx response. The unmodified response body
  # is retained even when it is not valid JSON.
  class APIError < Error
    getter status : Int32
    getter code : String?
    getter location : String?
    getter details : String?
    getter body : String

    def initialize(@status : Int32, @body : String, @code : String? = nil,
                   @location : String? = nil, @details : String? = nil)
      summary = @code || "HTTP #{@status}"
      message = @details
      super("Omise API error #{summary}#{message ? ": #{message}" : ""} (HTTP #{@status})")
    end
  end

  # Raised when a successful API response or webhook does not match the
  # documented shape, including a charge without a QR document.
  class ResponseError < Error
  end

  class VerificationError < Error
  end

  private struct ErrorEnvelope
    include JSON::Serializable

    getter code : String?
    getter location : String?
    @[JSON::Field(key: "message")]
    getter details : String?
  end

  class Document
    include JSON::Serializable

    getter download_uri : String?
  end

  class ScannableCode
    include JSON::Serializable

    getter image : Document?
  end

  class Source
    include JSON::Serializable

    getter id : String
    getter object : String
    getter type : String
    getter amount : Int64
    getter currency : String
    getter scannable_code : ScannableCode?
  end

  class Charge
    include JSON::Serializable

    getter id : String
    getter object : String
    getter amount : Int64
    getter currency : String
    getter paid : Bool
    getter status : String
    getter source : Source

    def promptpay_qr_uri : String
      uri = source.scannable_code.try(&.image).try(&.download_uri)
      if uri.nil? || uri.empty?
        raise ResponseError.new("charge #{id} has no PromptPay QR URI at source.scannable_code.image.download_uri")
      end
      uri
    end
  end

  # A Payment Links+ link exposed as a Stripe-like Checkout Session. Omise calls
  # the hosted redirect target `transaction_url`; `url` provides the familiar
  # Checkout Session-style name to application code.
  class CheckoutSession
    include JSON::Serializable

    getter id : Int64
    getter object : String
    getter team_id : Int64
    getter created_by : Int64?
    getter name : String
    getter state : String
    getter status : String
    getter amount : Int64
    getter currency : String
    getter multiple_usage : Bool
    getter transaction_url : String
    getter transaction_id : String
    getter features : Hash(String, String)
    @[JSON::Field(key: "returnUrl")]
    getter return_url : String?

    def url : String
      transaction_url
    end
  end

  class Event
    include JSON::Serializable

    getter id : String
    getter object : String
    getter key : String
    getter data : Charge

    def charge : Charge
      data
    end

    def self.parse(json : String) : self
      event = from_json(json)
      unless event.object == "event"
        raise ResponseError.new("webhook object must be event, got #{event.object}")
      end
      unless event.data.object == "charge"
        raise ResponseError.new("webhook event data object must be charge, got #{event.data.object}")
      end
      event
    rescue ex : JSON::ParseException
      raise ResponseError.new("malformed webhook event: #{ex.message}")
    rescue ex : JSON::SerializableError
      raise ResponseError.new("malformed webhook event: #{ex.message}")
    end
  end

  class Client
    getter api_base : String

    @transport : Transport
    @public_key : String
    @secret_key : String

    def initialize(@public_key : String, @secret_key : String,
                   api_base : String = "https://api.omise.co",
                   @transport : Transport = HTTPTransport.new,
                   allow_insecure_api_base : Bool = false)
      raise ArgumentError.new("public_key must not be empty") if @public_key.strip.empty?
      raise ArgumentError.new("secret_key must not be empty") if @secret_key.strip.empty?
      @api_base = validate_api_base(api_base, allow_insecure_api_base)
    end

    def inspect(io : IO) : Nil
      io << "#<Omise::Client api_base="
      @api_base.inspect(io)
      io << " public_key=[REDACTED] secret_key=[REDACTED]>"
    end

    def create_promptpay_charge(amount : Int64, description : String? = nil,
                                metadata : Hash(String, String)? = nil) : Charge
      raise ArgumentError.new("amount must be positive") unless amount > 0
      source_params = URI::Params.new
      source_params.add("amount", amount.to_s)
      source_params.add("currency", "THB")
      source_params.add("type", "promptpay")
      source = post_form("/sources", source_params, @public_key, Source, "source response")
      validate_source(source, amount)

      charge_params = URI::Params.new
      charge_params.add("amount", amount.to_s)
      charge_params.add("currency", "THB")
      charge_params.add("source", source.id)
      charge_params.add("description", description) if description
      metadata.try &.each do |key, value|
        charge_params.add("metadata[#{key}]", value)
      end
      charge = post_form("/charges", charge_params, @secret_key, Charge, "charge response")
      validate_created_charge(charge, amount, source.id)
      charge
    end

    def retrieve_charge(id : String) : Charge
      encoded_id = URI.encode_path_segment(id)
      response = perform("GET", "/charges/#{encoded_id}", @secret_key, nil, false)
      charge = parse_response(response.body, Charge, "charge response")
      unless charge.object == "charge"
        raise ResponseError.new("charge response object must be charge, got #{charge.object}")
      end
      charge
    end

    private def post_form(path : String, params : URI::Params, key : String,
                          type : T.class, context : String,
                          extra_headers : HTTP::Headers = HTTP::Headers.new) : T forall T
      response = perform("POST", path, key, params.to_s, true, extra_headers)
      parse_response(response.body, type, context)
    end

    private def perform(method : String, path : String, key : String, body : String?, form : Bool,
                        extra_headers : HTTP::Headers = HTTP::Headers.new) : Response
      headers = HTTP::Headers{
        "Authorization" => "Basic #{Base64.strict_encode("#{key}:")}",
        "Accept"        => "application/json",
        "User-Agent"    => "omise-crystal/#{VERSION}",
        "Omise-Version" => API_VERSION,
      }
      headers["Content-Type"] = "application/x-www-form-urlencoded" if form
      extra_headers.each do |name, values|
        values.each { |value| headers.add(name, value) }
      end
      response = @transport.request(method, URI.parse("#{@api_base}#{path}"), headers, body)
      unless 200 <= response.status < 300
        raise_api_error(response)
      end
      response
    end

    private def parse_response(body : String, type : T.class, context : String) : T forall T
      type.from_json(body)
    rescue ex : JSON::ParseException
      raise ResponseError.new("malformed #{context}: #{ex.message}")
    rescue ex : JSON::SerializableError
      raise ResponseError.new("malformed #{context}: #{ex.message}")
    end

    private def validate_api_base(value : String, allow_insecure : Bool) : String
      raw = value.strip
      raise ArgumentError.new("api_base must not be empty") if raw.empty?
      raw = "https://#{raw}" unless raw.includes?("://")
      uri = URI.parse(raw)
      scheme = uri.scheme.try(&.downcase)
      host = uri.host
      if host.nil? || host.empty?
        raise ArgumentError.new("api_base must include a host")
      end
      normalized_host = host.downcase.lstrip('[').rstrip(']')
      local_insecure = scheme == "http" && allow_insecure && {"localhost", "127.0.0.1", "::1"}.includes?(normalized_host)
      unless scheme == "https" || local_insecure
        hint = scheme == "http" ? "; insecure HTTP is allowed only for localhost with allow_insecure_api_base: true" : ""
        raise ArgumentError.new("api_base must use HTTPS#{hint}")
      end
      if uri.user || uri.password
        raise ArgumentError.new("api_base must not include userinfo")
      end
      raise ArgumentError.new("api_base must not include a query") if uri.query
      raise ArgumentError.new("api_base must not include a fragment") if uri.fragment
      uri.to_s.rstrip('/')
    end

    private def validate_source(source : Source, amount : Int64) : Nil
      validate_field("source response", "object", source.object, "source")
      validate_field("source response", "type", source.type, "promptpay")
      validate_field("source response", "amount", source.amount, amount)
      validate_field("source response", "currency", source.currency, "THB")
    end

    private def validate_created_charge(charge : Charge, amount : Int64, source_id : String) : Nil
      validate_field("charge response", "object", charge.object, "charge")
      validate_field("charge response", "amount", charge.amount, amount)
      validate_field("charge response", "currency", charge.currency, "THB")
      validate_field("charge response", "source ID", charge.source.id, source_id)
      validate_field("charge response", "source type", charge.source.type, "promptpay")
      charge.promptpay_qr_uri
    end

    private def validate_field(context : String, field : String, actual : T, expected : T) : Nil forall T
      unless actual == expected
        raise ResponseError.new("#{context} #{field} must be #{expected}, got #{actual}")
      end
    end

    private def raise_api_error(response : Response) : NoReturn
      envelope = ErrorEnvelope.from_json(response.body)
      raise APIError.new(response.status, response.body, envelope.code, envelope.location, envelope.details)
    rescue ex : JSON::ParseException
      raise APIError.new(response.status, response.body)
    rescue ex : JSON::SerializableError
      raise APIError.new(response.status, response.body)
    end
  end

  # Client for Omise Payment Links+, which uses a separate API key, hostname,
  # and authentication scheme from the core Omise API.
  class PaymentLinksClient
    CHECKOUT_HOST = "linksplus.omise.co"

    getter api_base : String

    @api_key : String
    @transport : Transport

    def initialize(@api_key : String,
                   api_base : String = "https://linksplus-api.omise.co",
                   @transport : Transport = HTTPTransport.new,
                   allow_insecure_api_base : Bool = false)
      raise ArgumentError.new("api_key must not be empty") if @api_key.strip.empty?
      @api_base = validate_api_base(api_base, allow_insecure_api_base)
    end

    def inspect(io : IO) : Nil
      io << "#<Omise::PaymentLinksClient api_base="
      @api_base.inspect(io)
      io << " api_key=[REDACTED]>"
    end

    # Creates a Payment Links+ hosted payment page. The API key, team ID, and
    # template ID are available from the Payment Links+ dashboard.
    def create_checkout_session(*, template_id : Int64, team_id : Int64,
                                amount : Int64, name : String,
                                currency : String? = nil,
                                features : Hash(String, String)? = nil,
                                multiple_usage : Bool? = nil,
                                custom_webhook : String? = nil,
                                return_url : String? = nil) : CheckoutSession
      raise ArgumentError.new("template_id must be positive") unless template_id > 0
      raise ArgumentError.new("team_id must be positive") unless team_id > 0
      raise ArgumentError.new("amount must be positive") unless amount > 0
      raise ArgumentError.new("name must not be empty") if name.strip.empty?
      normalized_currency = currency.try do |value|
        normalized = value.strip.upcase
        unless normalized.matches?(/\A[A-Z]{3}\z/)
          raise ArgumentError.new("currency must be a three-letter ISO currency code")
        end
        normalized
      end
      validate_https_url(custom_webhook, "custom_webhook") if custom_webhook
      validate_https_url(return_url, "return_url") if return_url

      params = URI::Params.new
      params.add("template_id", template_id.to_s)
      params.add("team_id", team_id.to_s)
      params.add("name", name)
      params.add("currency", normalized_currency) if normalized_currency
      params.add("amount", amount.to_s)
      features.try &.each do |key, value|
        raise ArgumentError.new("feature names must not be empty") if key.strip.empty?
        params.add("features[#{key}]", value)
      end
      params.add("multiple_usage", multiple_usage.to_s) unless multiple_usage.nil?
      params.add("custom_webhook", custom_webhook) if custom_webhook
      params.add("returnUrl", return_url) if return_url

      headers = HTTP::Headers{
        "Authorization" => @api_key,
        "Accept"        => "application/json",
        "Content-Type"  => "application/x-www-form-urlencoded",
        "User-Agent"    => "omise-crystal/#{VERSION}",
      }
      response = @transport.request(
        "POST",
        URI.parse("#{@api_base}/external/links"),
        headers,
        params.to_s
      )
      raise_api_error(response) unless 200 <= response.status < 300
      session = parse_response(response.body)
      validate_checkout_session(session, team_id, amount, normalized_currency, name, multiple_usage)
      session
    end

    private def parse_response(body : String) : CheckoutSession
      CheckoutSession.from_json(body)
    rescue ex : JSON::ParseException
      raise ResponseError.new("malformed checkout session response: #{ex.message}")
    rescue ex : JSON::SerializableError
      raise ResponseError.new("malformed checkout session response: #{ex.message}")
    end

    private def validate_checkout_session(session : CheckoutSession, team_id : Int64,
                                          amount : Int64, currency : String?, name : String,
                                          multiple_usage : Bool?) : Nil
      validate_field("object", session.object, "link")
      validate_field("team_id", session.team_id, team_id)
      validate_field("amount", session.amount, amount)
      validate_field("currency", session.currency.upcase, currency) if currency
      validate_field("name", session.name, name)
      validate_field("multiple_usage", session.multiple_usage, multiple_usage) unless multiple_usage.nil?
      validate_field("state", session.state, "active")
      validate_field("status", session.status, "active")
      raise ResponseError.new("checkout session response ID must be positive") unless session.id > 0
      raise ResponseError.new("checkout session response transaction ID must not be empty") if session.transaction_id.strip.empty?

      uri = URI.parse(session.transaction_url)
      raise ResponseError.new("checkout session response URL must use HTTPS") unless uri.scheme.try(&.downcase) == "https"
      raise ResponseError.new("checkout session response URL must use provider host #{CHECKOUT_HOST}") unless uri.host.try(&.downcase) == CHECKOUT_HOST
      raise ResponseError.new("checkout session response URL must not include userinfo") if uri.user || uri.password
      raise ResponseError.new("checkout session response URL must use the default HTTPS port") if uri.port && uri.port != 443
      raise ResponseError.new("checkout session response URL must include a checkout path") if uri.path.empty? || uri.path == "/"
    rescue ex : URI::Error
      raise ResponseError.new("checkout session response URL is malformed: #{ex.message}")
    end

    private def validate_https_url(value : String, label : String) : Nil
      uri = URI.parse(value)
      raise ArgumentError.new("#{label} must use HTTPS") unless uri.scheme.try(&.downcase) == "https"
      raise ArgumentError.new("#{label} must include a host") if uri.host.nil? || uri.host.try(&.empty?)
      raise ArgumentError.new("#{label} must not include userinfo") if uri.user || uri.password
      raise ArgumentError.new("#{label} must use the default HTTPS port") if uri.port && uri.port != 443
    rescue ex : URI::Error
      raise ArgumentError.new("#{label} is malformed: #{ex.message}")
    end

    private def validate_api_base(value : String, allow_insecure : Bool) : String
      raw = value.strip
      raise ArgumentError.new("api_base must not be empty") if raw.empty?
      raw = "https://#{raw}" unless raw.includes?("://")
      uri = URI.parse(raw)
      scheme = uri.scheme.try(&.downcase)
      host = uri.host
      raise ArgumentError.new("api_base must include a host") if host.nil? || host.empty?
      normalized_host = host.downcase.lstrip('[').rstrip(']')
      local_insecure = scheme == "http" && allow_insecure && {"localhost", "127.0.0.1", "::1"}.includes?(normalized_host)
      unless scheme == "https" || local_insecure
        hint = scheme == "http" ? "; insecure HTTP is allowed only for localhost with allow_insecure_api_base: true" : ""
        raise ArgumentError.new("api_base must use HTTPS#{hint}")
      end
      raise ArgumentError.new("api_base must not include userinfo") if uri.user || uri.password
      raise ArgumentError.new("api_base must not include a query") if uri.query
      raise ArgumentError.new("api_base must not include a fragment") if uri.fragment
      uri.to_s.rstrip('/')
    end

    private def validate_field(field : String, actual : T, expected : T) : Nil forall T
      unless actual == expected
        raise ResponseError.new("checkout session response #{field} must be #{expected}, got #{actual}")
      end
    end

    private def raise_api_error(response : Response) : NoReturn
      envelope = ErrorEnvelope.from_json(response.body)
      raise APIError.new(response.status, response.body, envelope.code, envelope.location, envelope.details)
    rescue ex : JSON::ParseException
      raise APIError.new(response.status, response.body)
    rescue ex : JSON::SerializableError
      raise APIError.new(response.status, response.body)
    end
  end

  # Verifies webhook claims against an independently retrieved charge. Callers
  # must still reconcile the returned charge with their own expected order and
  # make fulfillment idempotent.
  class Verifier
    def initialize(@client : Client)
    end

    def verify(event : Event) : Charge
      unless event.key == "charge.complete"
        raise VerificationError.new("expected charge.complete event, got #{event.key}")
      end

      webhook = event.charge
      unless webhook.source.type == "promptpay"
        raise VerificationError.new("webhook charge is not PromptPay")
      end

      # The remote object, not webhook-paid/status fields, is authoritative.
      remote = @client.retrieve_charge(webhook.id)
      compare("charge ID", webhook.id, remote.id)
      compare("amount", webhook.amount, remote.amount)
      compare("currency", webhook.currency, remote.currency)
      compare("source ID", webhook.source.id, remote.source.id)

      unless remote.source.type == "promptpay"
        raise VerificationError.new("retrieved charge is not PromptPay")
      end
      unless remote.paid && remote.status == "successful"
        raise VerificationError.new("retrieved charge is not successfully paid (paid=#{remote.paid}, status=#{remote.status})")
      end
      remote
    end

    private def compare(label : String, webhook : T, remote : T) : Nil forall T
      unless webhook == remote
        raise VerificationError.new("#{label} mismatch between webhook and retrieved charge")
      end
    end
  end
end

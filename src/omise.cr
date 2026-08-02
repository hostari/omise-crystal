require "base64"
require "http/client"
require "json"
require "uri"

module Omise
  VERSION     = "0.2.0"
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

  # An Omise Link exposed as a Stripe-like hosted Checkout Session. Omise calls
  # the redirect target `payment_uri`; `url` provides the familiar Checkout
  # Session-style name to application code.
  class CheckoutSession
    include JSON::Serializable

    getter id : String
    getter object : String
    getter amount : Int64
    getter currency : String
    getter used : Bool
    getter multiple : Bool
    getter title : String
    getter description : String
    getter payment_uri : String

    def url : String
      payment_uri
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
    CHECKOUT_HOST = "link.omise.co"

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

    # Creates an Omise-hosted payment page, analogous to a Stripe Checkout
    # Session. Redirect the customer to the returned session.url. Completion is
    # asynchronous and must still be reconciled through Omise events/charges.
    def create_checkout_session(amount : Int64, *, currency : String = "THB",
                                title : String, description : String,
                                idempotency_key : String? = nil) : CheckoutSession
      raise ArgumentError.new("amount must be positive") unless amount > 0
      normalized_currency = currency.strip.downcase
      unless normalized_currency.matches?(/\A[a-z]{3}\z/)
        raise ArgumentError.new("currency must be a three-letter ISO currency code")
      end
      raise ArgumentError.new("title must not be empty") if title.strip.empty?
      raise ArgumentError.new("description must not be empty") if description.strip.empty?

      headers = HTTP::Headers.new
      if key = idempotency_key
        validate_idempotency_key(key)
        headers["Idempotency-Key"] = key
      end

      params = URI::Params.new
      params.add("amount", amount.to_s)
      params.add("currency", normalized_currency)
      params.add("title", title)
      params.add("description", description)
      params.add("multiple", "false")
      session = post_form("/links", params, @secret_key, CheckoutSession, "checkout session response", headers)
      validate_checkout_session(session, amount, normalized_currency, title, description)
      session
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

    private def validate_checkout_session(session : CheckoutSession, amount : Int64, currency : String,
                                          title : String, description : String) : Nil
      validate_field("checkout session response", "object", session.object, "link")
      validate_field("checkout session response", "amount", session.amount, amount)
      validate_field("checkout session response", "currency", session.currency.downcase, currency)
      validate_field("checkout session response", "title", session.title, title)
      validate_field("checkout session response", "description", session.description, description)
      validate_field("checkout session response", "multiple", session.multiple, false)
      raise ResponseError.new("checkout session response ID must not be empty") if session.id.strip.empty?

      uri = URI.parse(session.payment_uri)
      raise ResponseError.new("checkout session response URL must use HTTPS") unless uri.scheme.try(&.downcase) == "https"
      raise ResponseError.new("checkout session response URL must use provider host #{CHECKOUT_HOST}") unless uri.host.try(&.downcase) == CHECKOUT_HOST
      raise ResponseError.new("checkout session response URL must not include userinfo") if uri.user || uri.password
      raise ResponseError.new("checkout session response URL must use the default HTTPS port") if uri.port && uri.port != 443
      raise ResponseError.new("checkout session response URL must include a checkout path") if uri.path.empty? || uri.path == "/"
    rescue ex : URI::Error
      raise ResponseError.new("checkout session response URL is malformed: #{ex.message}")
    end

    private def validate_idempotency_key(key : String) : Nil
      if key.strip.empty?
        raise ArgumentError.new("idempotency_key must not be empty")
      end
      unless key.bytesize <= 255 && key.each_byte.all? { |byte| 0x21 <= byte <= 0x7e }
        raise ArgumentError.new("idempotency_key must contain 1-255 visible ASCII characters")
      end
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

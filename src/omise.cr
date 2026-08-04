require "base64"
require "crypto/subtle"
require "http/client"
require "json"
require "openssl/hmac"
require "uri"

module Omise
  VERSION     = "0.7.1"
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

  # Raised when an Omise webhook signature is missing, malformed, stale, or
  # does not match the raw request body.
  class SignatureVerificationError < VerificationError
  end

  module WebhookSignature
    DEFAULT_TOLERANCE = 5.minutes

    # Verifies Omise's HMAC-SHA256 signature over `<timestamp>.<raw body>`.
    # The webhook secret displayed by Omise is Base64 encoded. During secret
    # rotation Omise can send multiple comma-separated signatures; any valid
    # signature is accepted.
    def self.verify!(raw_body : String, signature_header : String,
                     timestamp_header : String, secret : String,
                     now : Time = Time.utc,
                     tolerance : Time::Span = DEFAULT_TOLERANCE) : Nil
      raise SignatureVerificationError.new("webhook signature must not be empty") if signature_header.strip.empty?
      raise SignatureVerificationError.new("webhook signature timestamp must not be empty") if timestamp_header.strip.empty?
      raise SignatureVerificationError.new("webhook signature tolerance must be positive") unless tolerance > Time::Span.zero

      timestamp = timestamp_header.to_i64?
      raise SignatureVerificationError.new("webhook signature timestamp is malformed") unless timestamp
      if (now.to_unix - timestamp).abs > tolerance.total_seconds
        raise SignatureVerificationError.new("webhook signature timestamp is outside the allowed tolerance")
      end

      key = Base64.decode(secret)
      raise SignatureVerificationError.new("webhook secret is invalid") if key.empty?
      expected = OpenSSL::HMAC.digest(
        OpenSSL::Algorithm::SHA256,
        key,
        "#{timestamp_header}.#{raw_body}"
      )

      matched = signature_header.split(',').any? do |value|
        candidate = value.strip
        candidate = candidate.split('=', 2).last if candidate.starts_with?("v1=")
        decoded = candidate.hexbytes?
        decoded && Crypto::Subtle.constant_time_compare(decoded, expected)
      end
      raise SignatureVerificationError.new("webhook signature does not match") unless matched
    rescue ex : Base64::Error
      raise SignatureVerificationError.new("webhook secret is invalid")
    end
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

  class Card
    include JSON::Serializable

    getter id : String
    getter object : String
    getter brand : String?
    getter last_digits : String?
  end

  class CardList
    include JSON::Serializable

    getter object : String
    getter data : Array(Card)
    getter total : Int64?
    getter limit : Int64?
    getter offset : Int64?
  end

  class Customer
    include JSON::Serializable

    getter id : String
    getter object : String
    getter email : String?
    getter description : String?
    getter default_card : String?
    getter cards : CardList
    getter metadata : Hash(String, String)?

    def default_card! : String
      default_card || raise ResponseError.new("customer #{id} has no default card")
    end
  end

  enum ChargeResult
    Successful
    AuthorizationRequired
    Failed
    Expired
    Reversed
    Pending
  end

  class Charge
    include JSON::Serializable

    getter id : String
    getter object : String
    getter amount : Int64
    getter currency : String
    getter paid : Bool
    getter authorized : Bool?
    getter expired : Bool?
    getter reversed : Bool?
    getter status : String
    getter source : Source?
    getter card : Card?
    getter customer : String?
    getter schedule : String?
    getter expires_at : String?
    getter paid_at : String?
    @[JSON::Field(key: "authorize_uri")]
    @raw_authorize_uri : String?
    getter return_uri : String?
    getter metadata : Hash(String, String)?
    getter failure_code : String?
    getter failure_message : String?

    def promptpay? : Bool
      !!promptpay_source
    end

    def truemoney_jumpapp? : Bool
      source_type?("truemoney_jumpapp")
    end

    def source_type?(type : String) : Bool
      source.try(&.type) == type
    end

    def source_of_type(type : String) : Source?
      value = source
      value if value && value.type == type
    end

    def source_of_type!(type : String) : Source
      source_of_type(type) || raise ResponseError.new("charge #{id} has no #{type} source")
    end

    def card? : Bool
      !card.nil?
    end

    def promptpay_source : Source?
      source_of_type("promptpay")
    end

    def promptpay_source! : Source
      promptpay_source || raise ResponseError.new("charge #{id} has no PromptPay source")
    end

    def truemoney_jumpapp_source : Source?
      source_of_type("truemoney_jumpapp")
    end

    def truemoney_jumpapp_source! : Source
      source_of_type!("truemoney_jumpapp")
    end

    def card! : Card
      card || raise ResponseError.new("charge #{id} has no card")
    end

    def successful? : Bool
      paid && status == "successful"
    end

    def authorization_required? : Bool
      !paid && status == "pending" && !@raw_authorize_uri.nil?
    end

    def failed? : Bool
      status == "failed"
    end

    def expired? : Bool
      expired == true || status == "expired"
    end

    def reversed? : Bool
      reversed == true || status == "reversed"
    end

    def terminal? : Bool
      successful? || failed? || expired? || reversed?
    end

    def result : ChargeResult
      return ChargeResult::Reversed if reversed?
      return ChargeResult::Expired if expired?
      return ChargeResult::Successful if successful?
      return ChargeResult::AuthorizationRequired if authorization_required?
      return ChargeResult::Failed if failed?
      ChargeResult::Pending
    end

    # Returns a provider authorization URI only after enforcing the documented
    # Omise origin and path. Never redirect to the raw string without this check.
    def authorization_uri : URI?
      @raw_authorize_uri.try do |value|
        uri = URI.parse(value)
        valid_path = uri.path.starts_with?("/payments/") && uri.path.size > "/payments/".size
        provider_host = {"api.omise.co", "pay.omise.co"}.includes?(uri.host.try(&.downcase) || "")
        unless uri.scheme.try(&.downcase) == "https" && provider_host &&
               !uri.user && !uri.password && (!uri.port || uri.port == 443) && valid_path
          raise ResponseError.new("charge authorization URL must be HTTPS on an exact Omise payment host with a /payments/... path")
        end
        uri
      end
    rescue ex : URI::Error
      raise ResponseError.new("charge authorization URL is malformed: #{ex.message}")
    end

    def promptpay_qr_uri : String
      uri = promptpay_source!.scannable_code.try(&.image).try(&.download_uri)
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

    # Creates a Thailand TrueMoney Wallet charge using Omise's JumpApp flow.
    # The customer must be redirected to the validated authorization URI.
    def create_truemoney_jumpapp_charge(*, amount : Int64, return_uri : String,
                                        description : String? = nil,
                                        metadata : Hash(String, String)? = nil) : Charge
      unless 2_000_i64 <= amount <= 5_000_000_i64
        raise ArgumentError.new("amount must be between 2000 and 5000000 THB minor units for TrueMoney JumpApp")
      end
      validate_return_uri(return_uri, "return_uri")

      params = URI::Params.new
      params.add("amount", amount.to_s)
      params.add("currency", "THB")
      params.add("source[type]", "truemoney_jumpapp")
      params.add("return_uri", return_uri)
      params.add("description", description) if description
      metadata.try &.each do |key, value|
        raise ArgumentError.new("metadata keys must not be empty") if key.strip.empty?
        params.add("metadata[#{key}]", value)
      end

      charge = post_form("/charges", params, @secret_key, Charge, "TrueMoney JumpApp charge response")
      validate_created_truemoney_jumpapp_charge(charge, amount, return_uri)
      charge
    end

    # Creates an Omise customer and converts an unused browser token into a
    # reusable card. Raw card details must never reach this client.
    def create_customer(*, token : String, email : String? = nil,
                        description : String? = nil,
                        metadata : Hash(String, String)? = nil) : Customer
      validate_token(token)
      params = URI::Params.new
      params.add("card", token)
      params.add("email", email) if email
      params.add("description", description) if description
      append_metadata(params, metadata)

      customer = post_form("/customers", params, @secret_key, Customer, "customer response")
      validate_customer(customer, require_card: true)
      customer
    end

    def retrieve_customer(id : String) : Customer
      validate_customer_id(id)
      response = perform("GET", "/customers/#{URI.encode_path_segment(id)}", @secret_key, nil, false)
      customer = parse_response(response.body, Customer, "customer response")
      validate_customer(customer)
      validate_field("customer response", "ID", customer.id, id)
      customer
    end

    # Adds a newly tokenized card to an existing customer. Omise determines the
    # resulting default card according to the customer API's normal behavior.
    def add_customer_card(*, customer_id : String, token : String) : Customer
      validate_customer_id(customer_id)
      validate_token(token)
      params = URI::Params.new
      params.add("card", token)
      customer = post_form(
        "/customers/#{URI.encode_path_segment(customer_id)}",
        params,
        @secret_key,
        Customer,
        "customer response",
        method: "PATCH"
      )
      validate_customer(customer, require_card: true)
      validate_field("customer response", "ID", customer.id, customer_id)
      customer
    end

    # Charges a reusable card associated with an Omise customer. Use CIT for an
    # attended first payment and MIT plus a recurring reason for renewals.
    def create_customer_card_charge(*, customer_id : String, amount : Int64,
                                    currency : String = "THB", card_id : String? = nil,
                                    description : String? = nil,
                                    metadata : Hash(String, String)? = nil,
                                    return_uri : String? = nil,
                                    transaction_indicator : String = "CIT",
                                    recurring_reason : String? = nil,
                                    first_charge : String? = nil) : Charge
      validate_customer_id(customer_id)
      validate_card_id(card_id) if card_id
      raise ArgumentError.new("amount must be positive") unless amount > 0
      normalized_currency = normalize_currency(currency)
      validate_return_uri(return_uri, "return_uri") if return_uri
      indicator = transaction_indicator.strip.upcase
      unless {"CIT", "MIT"}.includes?(indicator)
        raise ArgumentError.new("transaction_indicator must be CIT or MIT")
      end
      reason = recurring_reason.try(&.strip.downcase)
      if reason && !{"unscheduled", "standing_order"}.includes?(reason)
        raise ArgumentError.new("recurring_reason must be unscheduled or standing_order")
      end
      if indicator == "MIT" && reason.nil?
        raise ArgumentError.new("recurring_reason is required for an MIT customer charge")
      end
      validate_charge_id(first_charge) if first_charge

      params = URI::Params.new
      params.add("amount", amount.to_s)
      params.add("currency", normalized_currency)
      params.add("customer", customer_id)
      params.add("card", card_id) if card_id
      params.add("description", description) if description
      append_metadata(params, metadata)
      params.add("return_uri", return_uri) if return_uri
      params.add("transaction_indicator", indicator)
      params.add("recurring_reason", reason) if reason
      params.add("first_charge", first_charge) if first_charge

      charge = post_form("/charges", params, @secret_key, Charge, "customer card charge response")
      validate_customer_card_charge(charge, customer_id, card_id, amount, normalized_currency, return_uri)
      charge
    end

    def create_recurring_card_charge(*, customer_id : String, amount : Int64,
                                     currency : String = "THB", card_id : String? = nil,
                                     description : String? = nil,
                                     metadata : Hash(String, String)? = nil,
                                     first_charge : String? = nil,
                                     recurring_reason : String = "standing_order") : Charge
      create_customer_card_charge(
        customer_id: customer_id,
        amount: amount,
        currency: currency,
        card_id: card_id,
        description: description,
        metadata: metadata,
        transaction_indicator: "MIT",
        recurring_reason: recurring_reason,
        first_charge: first_charge
      )
    end

    # Creates a card charge from a single-use token produced in the browser by
    # Omise.js. Raw card details must never be sent to this backend client.
    def create_card_charge(*, token : String, amount : Int64, currency : String = "THB",
                           description : String? = nil,
                           metadata : Hash(String, String)? = nil,
                           return_uri : String? = nil) : Charge
      unless token.matches?(/\Atokn_[A-Za-z0-9_]+\z/)
        raise ArgumentError.new("token must be a valid single-use Omise card token")
      end
      raise ArgumentError.new("amount must be positive") unless amount > 0
      normalized_currency = currency.strip.upcase
      unless normalized_currency.matches?(/\A[A-Z]{3}\z/)
        raise ArgumentError.new("currency must be a three-letter ISO currency code")
      end
      validate_return_uri(return_uri, "return_uri") if return_uri

      params = URI::Params.new
      params.add("amount", amount.to_s)
      params.add("currency", normalized_currency)
      params.add("card", token)
      params.add("description", description) if description
      metadata.try &.each do |key, value|
        raise ArgumentError.new("metadata keys must not be empty") if key.strip.empty?
        params.add("metadata[#{key}]", value)
      end
      params.add("return_uri", return_uri) if return_uri

      charge = post_form("/charges", params, @secret_key, Charge, "charge response")
      validate_created_card_charge(charge, amount, normalized_currency, return_uri)
      charge
    end

    def retrieve_charge(id : String) : Charge
      encoded_id = URI.encode_path_segment(id)
      response = perform("GET", "/charges/#{encoded_id}", @secret_key, nil, false)
      charge = parse_response(response.body, Charge, "charge response")
      unless charge.object == "charge"
        raise ResponseError.new("charge response object must be charge, got #{charge.object}")
      end
      charge.authorization_uri
      charge
    end

    private def post_form(path : String, params : URI::Params, key : String,
                          type : T.class, context : String,
                          extra_headers : HTTP::Headers = HTTP::Headers.new,
                          method : String = "POST") : T forall T
      response = perform(method, path, key, params.to_s, true, extra_headers)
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
      source = charge.source || raise ResponseError.new("charge response source must not be null")
      validate_field("charge response", "source ID", source.id, source_id)
      validate_field("charge response", "source type", source.type, "promptpay")
      charge.promptpay_qr_uri
    end

    private def validate_created_card_charge(charge : Charge, amount : Int64,
                                             currency : String, return_uri : String?) : Nil
      validate_field("card charge response", "object", charge.object, "charge")
      validate_field("card charge response", "amount", charge.amount, amount)
      validate_field("card charge response", "currency", charge.currency.upcase, currency)
      raise ResponseError.new("card charge response source must be null") if charge.source
      card = charge.card!
      validate_field("card charge response", "card object", card.object, "card")
      raise ResponseError.new("card charge response card ID must not be empty") if card.id.strip.empty?
      if return_uri && charge.return_uri
        validate_field("card charge response", "return_uri", charge.return_uri, return_uri)
      end

      # Validate every provider-supplied redirect, even when this lifecycle does
      # not require the application to follow it.
      charge.authorization_uri

      case charge.result
      when ChargeResult::Successful
        # successful? already requires both paid=true and status=successful
      when ChargeResult::AuthorizationRequired
        charge.authorization_uri.not_nil!
      when ChargeResult::Failed
        raise ResponseError.new("failed card charge must not be paid") if charge.paid
      else
        raise ResponseError.new("card charge response has unsupported lifecycle (paid=#{charge.paid}, status=#{charge.status})")
      end
    end

    private def validate_customer_card_charge(charge : Charge, customer_id : String,
                                              card_id : String?, amount : Int64,
                                              currency : String, return_uri : String?) : Nil
      validate_field("customer card charge response", "object", charge.object, "charge")
      validate_field("customer card charge response", "amount", charge.amount, amount)
      validate_field("customer card charge response", "currency", charge.currency.upcase, currency)
      validate_field("customer card charge response", "customer ID", charge.customer || "", customer_id)
      raise ResponseError.new("customer card charge response source must be null") if charge.source
      card = charge.card!
      validate_field("customer card charge response", "card object", card.object, "card")
      validate_field("customer card charge response", "card ID", card.id, card_id) if card_id
      raise ResponseError.new("customer card charge response card ID must not be empty") if card.id.strip.empty?
      if return_uri && charge.return_uri
        validate_field("customer card charge response", "return_uri", charge.return_uri, return_uri)
      end
      charge.authorization_uri
    end

    private def validate_customer(customer : Customer, require_card : Bool = false) : Nil
      validate_field("customer response", "object", customer.object, "customer")
      validate_customer_id(customer.id, ResponseError)
      validate_field("customer response", "cards object", customer.cards.object, "list")
      customer.cards.data.each do |card|
        validate_field("customer response", "card object", card.object, "card")
        validate_card_id(card.id, ResponseError)
      end
      if require_card
        default_card = customer.default_card!
        validate_card_id(default_card, ResponseError)
        unless customer.cards.data.any? { |card| card.id == default_card }
          raise ResponseError.new("customer response default card is absent from cards list")
        end
      end
    end

    private def append_metadata(params : URI::Params, metadata : Hash(String, String)?) : Nil
      metadata.try &.each do |key, value|
        raise ArgumentError.new("metadata keys must not be empty") if key.strip.empty?
        params.add("metadata[#{key}]", value)
      end
    end

    private def normalize_currency(currency : String) : String
      normalized = currency.strip.upcase
      unless normalized.matches?(/\A[A-Z]{3}\z/)
        raise ArgumentError.new("currency must be a three-letter ISO currency code")
      end
      normalized
    end

    private def validate_token(token : String) : Nil
      unless token.matches?(/\Atokn_[A-Za-z0-9_]+\z/)
        raise ArgumentError.new("token must be a valid single-use Omise card token")
      end
    end

    private def validate_customer_id(id : String, error = ArgumentError) : Nil
      unless id.matches?(/\Acust(?:_test)?_[a-z0-9]+\z/)
        raise error.new("customer ID is malformed")
      end
    end

    private def validate_card_id(id : String, error = ArgumentError) : Nil
      unless id.matches?(/\Acard(?:_test)?_[a-z0-9]+\z/)
        raise error.new("card ID is malformed")
      end
    end

    private def validate_charge_id(id : String, error = ArgumentError) : Nil
      unless id.matches?(/\Achrg(?:_test)?_[a-z0-9]+\z/)
        raise error.new("first_charge ID is malformed")
      end
    end

    private def validate_created_truemoney_jumpapp_charge(charge : Charge, amount : Int64,
                                                          return_uri : String) : Nil
      validate_field("TrueMoney JumpApp charge response", "object", charge.object, "charge")
      validate_field("TrueMoney JumpApp charge response", "amount", charge.amount, amount)
      validate_field("TrueMoney JumpApp charge response", "currency", charge.currency.upcase, "THB")
      source = charge.truemoney_jumpapp_source!
      validate_field("TrueMoney JumpApp charge response", "source object", source.object, "source")
      validate_field("TrueMoney JumpApp charge response", "source amount", source.amount, amount)
      validate_field("TrueMoney JumpApp charge response", "source currency", source.currency.upcase, "THB")
      raise ResponseError.new("TrueMoney JumpApp charge response card must be null") if charge.card
      if charge.return_uri
        validate_field("TrueMoney JumpApp charge response", "return_uri", charge.return_uri, return_uri)
      end

      case charge.result
      when ChargeResult::AuthorizationRequired
        charge.authorization_uri.not_nil!
      when ChargeResult::Successful, ChargeResult::Failed, ChargeResult::Expired
        charge.authorization_uri
      else
        raise ResponseError.new("TrueMoney JumpApp charge response has unsupported lifecycle (paid=#{charge.paid}, status=#{charge.status})")
      end
    end

    private def validate_return_uri(value : String, label : String) : Nil
      uri = URI.parse(value)
      scheme = uri.scheme.try(&.downcase)
      host = uri.host.try { |value| value.downcase.lstrip('[').rstrip(']') }
      raise ArgumentError.new("#{label} must include a host") if host.nil? || host.try(&.empty?)
      raise ArgumentError.new("#{label} must not include userinfo") if uri.user || uri.password

      secure = scheme == "https" && (uri.port.nil? || uri.port == 443)
      loopback_host = host == "localhost" || host.try(&.ends_with?(".localhost")) ||
                      {"127.0.0.1", "::1"}.includes?(host)
      loopback = scheme == "http" && loopback_host
      unless secure || loopback
        raise ArgumentError.new("#{label} must use HTTPS (HTTP is allowed only for loopback development hosts)")
      end
    rescue ex : URI::Error
      raise ArgumentError.new("#{label} is malformed: #{ex.message}")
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
      webhook_source = webhook.promptpay_source
      unless webhook_source
        raise VerificationError.new("webhook charge is not PromptPay")
      end

      # The remote object, not webhook-paid/status fields, is authoritative.
      remote = @client.retrieve_charge(webhook.id)
      compare("charge ID", webhook.id, remote.id)
      compare("amount", webhook.amount, remote.amount)
      compare("currency", webhook.currency, remote.currency)
      remote_source = remote.promptpay_source
      unless remote_source
        raise VerificationError.new("retrieved charge is not PromptPay")
      end
      compare("source ID", webhook_source.id, remote_source.id)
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

  # Card-specific verifier for terminal charge events. Omise can emit only
  # charge.create for a successful non-3DS card, so both create and complete
  # are retrieved before the authoritative terminal state is accepted.
  class CardVerifier
    def initialize(@client : Client)
    end

    def verify(event : Event) : Charge
      unless {"charge.create", "charge.complete"}.includes?(event.key)
        raise VerificationError.new("expected charge.create or charge.complete event, got #{event.key}")
      end
      webhook = event.charge
      webhook_card = webhook.card
      raise VerificationError.new("webhook charge is not a card charge") unless webhook_card
      validate_card_shape("webhook", webhook, webhook_card)

      remote = @client.retrieve_charge(webhook.id)
      compare("charge ID", webhook.id, remote.id)
      compare("amount", webhook.amount, remote.amount)
      compare("currency", webhook.currency, remote.currency)
      remote_card = remote.card
      raise VerificationError.new("retrieved charge is not a card charge") unless remote_card
      validate_card_shape("retrieved", remote, remote_card)
      compare("card ID", webhook_card.id, remote_card.id)
      unless remote.successful? || remote.failed?
        raise VerificationError.new("retrieved charge is not terminal (paid=#{remote.paid}, status=#{remote.status})")
      end
      remote
    end

    private def compare(label : String, webhook : T, remote : T) : Nil forall T
      unless webhook == remote
        raise VerificationError.new("#{label} mismatch between webhook and retrieved charge")
      end
    end

    private def validate_card_shape(context : String, charge : Charge, card : Card) : Nil
      unless card.object == "card" && !card.id.strip.empty? && charge.source.nil?
        raise VerificationError.new("#{context} charge has an invalid card shape")
      end
    end
  end

  # Verifies a TrueMoney JumpApp terminal event against the authoritative
  # charge. Returning from the wallet app is not evidence of payment.
  class TrueMoneyJumpAppVerifier
    def initialize(@client : Client)
    end

    def verify(event : Event) : Charge
      unless {"charge.complete", "charge.expire"}.includes?(event.key)
        raise VerificationError.new("expected a terminal TrueMoney charge event, got #{event.key}")
      end
      webhook = event.charge
      webhook_source = webhook.truemoney_jumpapp_source
      raise VerificationError.new("webhook charge is not TrueMoney JumpApp") unless webhook_source

      remote = @client.retrieve_charge(webhook.id)
      compare("charge ID", webhook.id, remote.id)
      compare("amount", webhook.amount, remote.amount)
      compare("currency", webhook.currency, remote.currency)
      remote_source = remote.truemoney_jumpapp_source
      raise VerificationError.new("retrieved charge is not TrueMoney JumpApp") unless remote_source
      compare("source ID", webhook_source.id, remote_source.id)
      unless remote.successful? || remote.failed? || remote.expired?
        raise VerificationError.new("retrieved TrueMoney charge is not terminal (paid=#{remote.paid}, status=#{remote.status})")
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

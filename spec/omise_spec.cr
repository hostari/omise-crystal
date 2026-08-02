require "spec"
require "../src/omise"

private def basic(key : String) : String
  "Basic #{Base64.strict_encode("#{key}:")}"
end

class FakeTransport < Omise::Transport
  record Request, method : String, uri : URI, headers : HTTP::Headers, body : String?

  getter requests = [] of Request
  getter responses = [] of Omise::Response

  def enqueue(status : Int32, body : String)
    @responses << Omise::Response.new(status, body)
  end

  def request(method : String, uri : URI, headers : HTTP::Headers, body : String?) : Omise::Response
    @requests << Request.new(method, uri, headers, body)
    @responses.shift
  end
end

private def source_json(id = "src_test", amount = 100_00_i64, currency = "THB") : String
  %({"id":"#{id}","object":"source","type":"promptpay","amount":#{amount},"currency":"#{currency}","scannable_code":{"object":"barcode","type":"qr","image":{"object":"document","download_uri":"https://example.test/qr.svg"}}})
end

private def charge_json(id = "chrg_test", source_id = "src_test", amount = 100_00_i64, paid = true, status = "successful", type = "promptpay", currency = "THB") : String
  %({"id":"#{id}","object":"charge","amount":#{amount},"currency":"#{currency}","paid":#{paid},"status":"#{status}","source":#{source_json(source_id, amount, currency).sub(%("type":"promptpay"), %("type":"#{type}"))}})
end

private def event_json(charge = charge_json, key = "charge.complete") : String
  %({"id":"evnt_test","object":"event","key":"#{key}","data":#{charge}})
end

private def link_json(id = "link_test", amount = 100_00_i64, currency = "thb",
                      payment_uri = "https://link.omise.co/ABC123") : String
  %({"id":"#{id}","object":"link","amount":#{amount},"currency":"#{currency}","used":false,"multiple":false,"title":"Order #42","description":"Hosted checkout","payment_uri":"#{payment_uri}"})
end

describe Omise::HTTPTransport do
  it "enforces its configurable response body cap" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.as(Socket::IPAddress).port
    finished = Channel(Nil).new
    spawn do
      socket = server.accept
      while line = socket.gets
        break if line.empty?
      end
      socket << "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n12345"
      socket.close
      finished.send(nil)
    end

    transport = Omise::HTTPTransport.new(
      connect_timeout: 1.second,
      read_timeout: 1.second,
      write_timeout: 1.second,
      max_response_body_bytes: 4_i64
    )
    expect_raises(Omise::TransportError, /exceeds 4 bytes/) do
      transport.request("GET", URI.parse("http://127.0.0.1:#{port}/"), HTTP::Headers.new, nil)
    end
    finished.receive
    server.close
  end

  it "wraps network failures as transport errors" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.as(Socket::IPAddress).port
    server.close

    transport = Omise::HTTPTransport.new(
      connect_timeout: 1.second,
      read_timeout: 1.second,
      write_timeout: 1.second
    )

    expect_raises(Omise::TransportError, /Omise HTTP transport failed/) do
      transport.request("GET", URI.parse("http://127.0.0.1:#{port}/"), HTTP::Headers.new, nil)
    end
  end

  it "requires positive transport limits" do
    expect_raises(ArgumentError, /connect_timeout/) do
      Omise::HTTPTransport.new(connect_timeout: 0.seconds)
    end
    expect_raises(ArgumentError, /read_timeout/) do
      Omise::HTTPTransport.new(read_timeout: 0.seconds)
    end
    expect_raises(ArgumentError, /write_timeout/) do
      Omise::HTTPTransport.new(write_timeout: 0.seconds)
    end
    expect_raises(ArgumentError, /max_response_body_bytes/) do
      Omise::HTTPTransport.new(max_response_body_bytes: 0_i64)
    end
  end
end

describe Omise::Client do
  it "creates a Stripe-like hosted checkout session through Omise Links" do
    transport = FakeTransport.new
    transport.enqueue(200, link_json)
    client = Omise::Client.new("pk", "skey_test", transport: transport)

    session = client.create_checkout_session(
      100_00_i64,
      title: "Order #42",
      description: "Hosted checkout",
      idempotency_key: "checkout-order-42-attempt-1"
    )

    session.id.should eq("link_test")
    session.url.should eq("https://link.omise.co/ABC123")
    session.amount.should eq(100_00_i64)
    session.currency.should eq("thb")

    transport.requests.size.should eq(1)
    request = transport.requests.first
    request.method.should eq("POST")
    request.uri.to_s.should eq("https://api.omise.co/links")
    request.headers["Authorization"].should eq(basic("skey_test"))
    request.headers["Idempotency-Key"].should eq("checkout-order-42-attempt-1")
    params = URI::Params.parse(request.body.not_nil!)
    params["amount"].should eq("10000")
    params["currency"].should eq("thb")
    params["title"].should eq("Order #42")
    params["description"].should eq("Hosted checkout")
    params["multiple"].should eq("false")
  end

  it "supports other three-letter currencies for hosted checkout sessions" do
    transport = FakeTransport.new
    transport.enqueue(200, link_json(amount: 100_i64, currency: "jpy"))
    session = Omise::Client.new("pk", "sk", transport: transport).create_checkout_session(
      100_i64,
      currency: "jpy",
      title: "Order #42",
      description: "Hosted checkout"
    )
    session.currency.should eq("jpy")
    transport.requests.size.should eq(1)
    URI::Params.parse(transport.requests.first.body.not_nil!)["currency"].should eq("jpy")
  end

  it "rejects invalid checkout input before transport" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(ArgumentError, /amount/) { client.create_checkout_session(0_i64, title: "Order", description: "Checkout") }
    expect_raises(ArgumentError, /currency/) { client.create_checkout_session(1_i64, currency: "US", title: "Order", description: "Checkout") }
    expect_raises(ArgumentError, /title/) { client.create_checkout_session(1_i64, title: " ", description: "Checkout") }
    expect_raises(ArgumentError, /description/) { client.create_checkout_session(1_i64, title: "Order", description: " ") }
    expect_raises(ArgumentError, /idempotency_key/) do
      client.create_checkout_session(1_i64, title: "Order", description: "Checkout", idempotency_key: " ")
    end
    transport.requests.should be_empty
  end

  it "rejects semantically inconsistent or unsafe checkout responses" do
    {
      "object"        => link_json.sub(%("object":"link"), %("object":"charge")),
      "amount"        => link_json(amount: 99_i64),
      "currency"      => link_json(currency: "USD"),
      "title"         => link_json.sub(%("title":"Order #42"), %("title":"Other")),
      "description"   => link_json.sub(%("description":"Hosted checkout"), %("description":"Other")),
      "multiple"      => link_json.sub(%("multiple":false), %("multiple":true)),
      "ID"            => link_json(id: " "),
      "HTTPS"         => link_json(payment_uri: "http://link.omise.co/ABC123"),
      "provider host" => link_json(payment_uri: "https://link.omise.co.evil.test/ABC123"),
      "userinfo"      => link_json(payment_uri: "https://user@link.omise.co/ABC123"),
      "port"          => link_json(payment_uri: "https://link.omise.co:444/ABC123"),
      "checkout path" => link_json(payment_uri: "https://link.omise.co/"),
    }.each do |field, json|
      transport = FakeTransport.new
      transport.enqueue(200, json)
      expect_raises(Omise::ResponseError, /#{field}/) do
        Omise::Client.new("pk", "sk", transport: transport).create_checkout_session(
          100_00_i64,
          title: "Order #42",
          description: "Hosted checkout"
        )
      end
    end
  end

  it "creates a PromptPay source and charge with the required requests" do
    transport = FakeTransport.new
    transport.enqueue(200, source_json)
    transport.enqueue(200, charge_json)
    client = Omise::Client.new("pkey_test", "skey_test", transport: transport)

    charge = client.create_promptpay_charge(100_00_i64, "Order #42", {"order_id" => "42"})

    charge.id.should eq("chrg_test")
    charge.promptpay_qr_uri.should eq("https://example.test/qr.svg")
    transport.requests.size.should eq(2)

    source_request = transport.requests[0]
    source_request.method.should eq("POST")
    source_request.uri.to_s.should eq("https://api.omise.co/sources")
    source_request.headers["Authorization"].should eq(basic("pkey_test"))
    source_request.headers["Content-Type"].should eq("application/x-www-form-urlencoded")
    source_request.headers["Omise-Version"].should eq("2019-05-29")
    source_request.headers["User-Agent"].should contain("omise-crystal/0.2.0")
    URI::Params.parse(source_request.body.not_nil!)["amount"].should eq("10000")
    URI::Params.parse(source_request.body.not_nil!)["currency"].should eq("THB")
    URI::Params.parse(source_request.body.not_nil!)["type"].should eq("promptpay")

    charge_request = transport.requests[1]
    charge_request.uri.to_s.should eq("https://api.omise.co/charges")
    charge_request.headers["Authorization"].should eq(basic("skey_test"))
    params = URI::Params.parse(charge_request.body.not_nil!)
    params["amount"].should eq("10000")
    params["currency"].should eq("THB")
    params["source"].should eq("src_test")
    params["description"].should eq("Order #42")
    params["metadata[order_id]"].should eq("42")
  end

  it "retrieves a charge with secret-key authentication and a genuinely escaped id" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json("chrg /?#%+"))
    client = Omise::Client.new("pk", "sk", api_base: "https://sandbox.example/v1/", transport: transport)
    client.retrieve_charge("chrg /?#%+")
    request = transport.requests.first
    request.method.should eq("GET")
    request.uri.to_s.should eq("https://sandbox.example/v1/charges/chrg%20%2F%3F%23%25%2B")
    request.headers["Authorization"].should eq(basic("sk"))
  end

  it "preserves Omise API error details and response body" do
    transport = FakeTransport.new
    body = %({"object":"error","location":"amount","code":"invalid_amount","message":"amount must be positive"})
    transport.enqueue(400, body)
    client = Omise::Client.new("pk", "sk", transport: transport)

    error = expect_raises(Omise::APIError, /invalid_amount/) do
      client.create_promptpay_charge(1_i64)
    end
    error.status.should eq(400)
    error.code.should eq("invalid_amount")
    error.location.should eq("amount")
    error.details.should eq("amount must be positive")
    error.body.should eq(body)
  end

  it "raises a response error for malformed successful responses" do
    transport = FakeTransport.new
    transport.enqueue(200, %({"id":"src_test"}))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::ResponseError, /source response/) do
      client.create_promptpay_charge(1_i64)
    end
  end

  it "preserves a malformed non-JSON API error body" do
    transport = FakeTransport.new
    transport.enqueue(502, "upstream exploded <html>")
    error = expect_raises(Omise::APIError, /HTTP 502/) do
      Omise::Client.new("pk", "sk", transport: transport).retrieve_charge("chrg_test")
    end
    error.body.should eq("upstream exploded <html>")
    error.code.should be_nil
  end

  it "does not expose credentials through getters or inspection" do
    client = Omise::Client.new("pkey_super_secret", "skey_super_secret")
    client.responds_to?(:public_key).should be_false
    client.responds_to?(:secret_key).should be_false
    inspected = client.inspect
    inspected.should_not contain("pkey_super_secret")
    inspected.should_not contain("skey_super_secret")
    inspected.should contain("[REDACTED]")
  end

  it "rejects empty credentials and non-positive amounts before transport" do
    expect_raises(ArgumentError, /public_key/) { Omise::Client.new("  ", "sk") }
    expect_raises(ArgumentError, /secret_key/) { Omise::Client.new("pk", "") }
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(ArgumentError, /positive/) { client.create_promptpay_charge(0_i64) }
    expect_raises(ArgumentError, /positive/) { client.create_promptpay_charge(-1_i64) }
    transport.requests.should be_empty
  end

  it "validates and defaults the API base safely" do
    Omise::Client.new("pk", "sk", api_base: "sandbox.example/v1").api_base.should eq("https://sandbox.example/v1")
    ["https://", "ftp://example.test", "https://user:pass@example.test", "https://example.test?q=x", "https://example.test#x"].each do |base|
      expect_raises(ArgumentError) { Omise::Client.new("pk", "sk", api_base: base) }
    end
    expect_raises(ArgumentError, /HTTPS/) { Omise::Client.new("pk", "sk", api_base: "http://127.0.0.1:3000") }
    expect_raises(ArgumentError, /localhost/) do
      Omise::Client.new("pk", "sk", api_base: "http://example.test", allow_insecure_api_base: true)
    end
    client = Omise::Client.new("pk", "sk", api_base: "http://127.0.0.1:3000/", allow_insecure_api_base: true)
    client.api_base.should eq("http://127.0.0.1:3000")
    ipv6_client = Omise::Client.new("pk", "sk", api_base: "http://[::1]:3000/", allow_insecure_api_base: true)
    ipv6_client.api_base.should eq("http://[::1]:3000")
  end

  it "rejects semantic mismatches in source responses" do
    {
      "object"   => source_json.sub(%("object":"source"), %("object":"refund")),
      "type"     => source_json.sub(%("type":"promptpay"), %("type":"card")),
      "amount"   => source_json(amount: 99_i64),
      "currency" => source_json(currency: "USD"),
    }.each do |field, json|
      transport = FakeTransport.new
      transport.enqueue(200, json)
      expect_raises(Omise::ResponseError, /source response #{field}/) do
        Omise::Client.new("pk", "sk", transport: transport).create_promptpay_charge(100_00_i64)
      end
      transport.requests.size.should eq(1)
    end
  end

  it "rejects semantic mismatches and a missing QR URI in created charges" do
    mismatches = {
      "object"           => charge_json.sub(%("object":"charge"), %("object":"refund")),
      "amount"           => charge_json(amount: 99_i64),
      "currency"         => charge_json(currency: "USD"),
      "source ID"        => charge_json(source_id: "src_other"),
      "source type"      => charge_json(type: "card"),
      "PromptPay QR URI" => charge_json.sub(%("scannable_code":), %("ignored_scannable_code":)),
    }
    mismatches.each do |field, json|
      transport = FakeTransport.new
      transport.enqueue(200, source_json)
      transport.enqueue(200, json)
      expect_raises(Omise::ResponseError, /#{field}/) do
        Omise::Client.new("pk", "sk", transport: transport).create_promptpay_charge(100_00_i64)
      end
    end
  end

  it "rejects a retrieved response whose discriminator is not charge" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json.sub(%("object":"charge"), %("object":"refund")))
    expect_raises(Omise::ResponseError, /object must be charge/) do
      Omise::Client.new("pk", "sk", transport: transport).retrieve_charge("chrg_test")
    end
  end
end

describe Omise::Charge do
  it "raises clearly when a QR URI is absent" do
    charge = Omise::Charge.from_json(charge_json.sub(%("scannable_code":), %("ignored_scannable_code":)))
    expect_raises(Omise::ResponseError, /PromptPay QR URI/) { charge.promptpay_qr_uri }
  end
end

describe Omise::Event do
  it "parses webhook JSON into typed data" do
    event = Omise::Event.parse(event_json)
    event.id.should eq("evnt_test")
    event.key.should eq("charge.complete")
    event.data.id.should eq("chrg_test")
    event.charge.id.should eq("chrg_test")
  end

  it "rejects a webhook whose discriminator is not event" do
    non_event = event_json.sub(%("object":"event"), %("object":"charge"))
    expect_raises(Omise::ResponseError, /object must be event/) do
      Omise::Event.parse(non_event)
    end
  end

  it "rejects webhook data whose object is not a charge" do
    non_charge_data = charge_json.sub(%("object":"charge"), %("object":"refund"))
    expect_raises(Omise::ResponseError, /data object must be charge, got refund/) do
      Omise::Event.parse(event_json(non_charge_data))
    end
  end

  it "wraps malformed webhook JSON" do
    expect_raises(Omise::ResponseError, /webhook event/) { Omise::Event.parse(%({"key":1})) }
  end
end

describe Omise::Verifier do
  it "retrieves and returns a matching successful remote charge" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json)
    client = Omise::Client.new("pk", "sk", transport: transport)

    verified = Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))

    verified.id.should eq("chrg_test")
    transport.requests.first.uri.path.should eq("/charges/chrg_test")
  end

  it "rejects a non-charge.complete event without retrieving" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /charge.complete/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json(key: "charge.create")))
    end
    transport.requests.should be_empty
  end

  it "rejects non-PromptPay webhook charges without retrieving" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /PromptPay/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json(charge_json(type: "card"))))
    end
    transport.requests.should be_empty
  end

  it "rejects forged or mismatched webhook data" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(amount: 200_00_i64))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /amount mismatch/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
  end

  it "rejects mismatched source IDs" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(source_id: "src_other"))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /source ID mismatch/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
  end

  it "rejects mismatched charge IDs" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(id: "chrg_other"))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /charge ID mismatch/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
  end

  it "rejects mismatched currencies" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(currency: "USD"))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /currency mismatch/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
  end

  it "rejects a remotely retrieved non-PromptPay charge" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(type: "card"))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /retrieved charge is not PromptPay/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
  end

  it "rejects remotely unsuccessful charges after retrieval" do
    transport = FakeTransport.new
    transport.enqueue(200, charge_json(paid: false, status: "pending"))
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(Omise::VerificationError, /not successfully paid/) do
      Omise::Verifier.new(client).verify(Omise::Event.parse(event_json))
    end
    transport.requests.size.should eq(1)
  end
end

require "spec"
require "../src/omise"

private def basic(key : String) : String
  "Basic #{Base64.strict_encode("#{key}:")}"
end

private def webhook_signature(body : String, timestamp : Int64, secret : String) : String
  OpenSSL::HMAC.hexdigest(
    OpenSSL::Algorithm::SHA256,
    secret,
    "#{timestamp}.#{body}"
  )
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
  %({"id":"#{id}","object":"charge","amount":#{amount},"currency":"#{currency}","paid":#{paid},"authorized":#{paid},"status":"#{status}","source":#{source_json(source_id, amount, currency).sub(%("type":"promptpay"), %("type":"#{type}"))},"card":null,"authorize_uri":null,"return_uri":null,"failure_code":null,"failure_message":null})
end

private def card_json(id = "card_test") : String
  %({"object":"card","id":"#{id}","brand":"Visa","last_digits":"4242"})
end

private def card_charge_json(id = "chrg_card", card_id = "card_test", amount = 100_00_i64,
                             currency = "THB", paid = true, status = "successful",
                             authorize_uri : String? = nil, return_uri : String? = nil,
                             failure_code : String? = nil, failure_message : String? = nil,
                             metadata : Hash(String, String)? = nil) : String
  %({"id":"#{id}","object":"charge","amount":#{amount},"currency":"#{currency}","paid":#{paid},"authorized":#{paid},"status":"#{status}","source":null,"card":#{card_json(card_id)},"authorize_uri":#{authorize_uri.to_json},"return_uri":#{return_uri.to_json},"metadata":#{metadata.to_json},"failure_code":#{failure_code.to_json},"failure_message":#{failure_message.to_json}})
end

private def truemoney_charge_json(id = "chrg_tm", source_id = "src_tm", amount = 100_00_i64,
                                  paid = false, status = "pending",
                                  authorize_uri : String? = "https://pay.omise.co/payments/paym_test/authorize",
                                  return_uri : String? = "https://merchant.example/truemoney-return") : String
  charge_json(id, source_id, amount, paid, status, "truemoney_jumpapp").sub(
    %("authorize_uri":null,"return_uri":null),
    %("authorize_uri":#{authorize_uri.to_json},"return_uri":#{return_uri.to_json})
  )
end

private def customer_json(id = "cust_test_customer", card_id = "card_test_customer",
                          email = "buyer@example.com") : String
  %({"object":"customer","id":"#{id}","email":"#{email}","description":"GamesSite billing","default_card":"#{card_id}","cards":{"object":"list","data":[#{card_json(card_id)}],"total":1,"limit":20,"offset":0},"metadata":{"user_id":"42"}})
end

private def customer_charge_json(id = "chrg_test_renewal", customer_id = "cust_test_customer",
                                 card_id = "card_test_customer", amount = 100_00_i64,
                                 paid = true, status = "successful",
                                 authorize_uri : String? = nil,
                                 return_uri : String? = nil) : String
  card_charge_json(id, card_id, amount, "THB", paid, status, authorize_uri, return_uri).sub(
    %("source":null),
    %("customer":"#{customer_id}","source":null)
  )
end

private def event_json(charge = charge_json, key = "charge.complete") : String
  %({"id":"evnt_test","object":"event","key":"#{key}","data":#{charge}})
end

private def payment_link_json(id = 12_840_i64, team_id = 3_388_i64, amount = 100_00_i64,
                              currency = "THB", transaction_url = "https://linksplus.omise.co/ABC123",
                              name = "Order #42", multiple_usage = false) : String
  %({"object":"link","id":#{id},"team_id":#{team_id},"created_by":null,"name":"#{name}","state":"active","status":"active","amount":#{amount},"currency":"#{currency}","multiple_usage":#{multiple_usage},"transaction_url":"#{transaction_url}","transaction_id":"ABC123","features":{},"returnUrl":"https://merchant.example/payment-status"})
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

describe Omise::PaymentLinksClient do
  it "creates a Stripe-like session through the documented Payment Links+ API" do
    transport = FakeTransport.new
    transport.enqueue(200, payment_link_json)
    client = Omise::PaymentLinksClient.new("linksplus_test_key", transport: transport)

    session = client.create_checkout_session(
      template_id: 3_672_i64,
      team_id: 3_388_i64,
      amount: 100_00_i64,
      name: "Order #42",
      currency: "thb",
      multiple_usage: false,
      features: {"Type" => "School Bags"},
      custom_webhook: "https://merchant.example/omise-webhook",
      return_url: "https://merchant.example/payment-status"
    )

    session.id.should eq(12_840_i64)
    session.url.should eq("https://linksplus.omise.co/ABC123")
    session.amount.should eq(100_00_i64)
    session.currency.should eq("THB")
    session.multiple_usage.should be_false

    transport.requests.size.should eq(1)
    request = transport.requests.first
    request.method.should eq("POST")
    request.uri.to_s.should eq("https://linksplus-api.omise.co/external/links")
    request.headers["Authorization"].should eq("linksplus_test_key")
    request.headers["Authorization"].should_not start_with("Basic ")
    request.headers["Content-Type"].should eq("application/x-www-form-urlencoded")
    request.headers.has_key?("Omise-Version").should be_false
    params = URI::Params.parse(request.body.not_nil!)
    params["template_id"].should eq("3672")
    params["team_id"].should eq("3388")
    params["amount"].should eq("10000")
    params["currency"].should eq("THB")
    params["name"].should eq("Order #42")
    params["features[Type]"].should eq("School Bags")
    params["multiple_usage"].should eq("false")
    params["custom_webhook"].should eq("https://merchant.example/omise-webhook")
    params["returnUrl"].should eq("https://merchant.example/payment-status")
  end

  it "preserves template currency and usage defaults when optional fields are omitted" do
    transport = FakeTransport.new
    transport.enqueue(200, payment_link_json(currency: "JPY", multiple_usage: true))
    session = Omise::PaymentLinksClient.new("key", transport: transport).create_checkout_session(
      template_id: 3_672_i64,
      team_id: 3_388_i64,
      amount: 100_00_i64,
      name: "Order #42"
    )

    session.currency.should eq("JPY")
    session.multiple_usage.should be_true
    params = URI::Params.parse(transport.requests.first.body.not_nil!)
    params.has_key?("currency").should be_false
    params.has_key?("multiple_usage").should be_false
  end

  it "rejects invalid checkout input before transport" do
    transport = FakeTransport.new
    client = Omise::PaymentLinksClient.new("key", transport: transport)
    expect_raises(ArgumentError, /template_id/) { client.create_checkout_session(template_id: 0_i64, team_id: 1_i64, amount: 1_i64, name: "Order") }
    expect_raises(ArgumentError, /team_id/) { client.create_checkout_session(template_id: 1_i64, team_id: 0_i64, amount: 1_i64, name: "Order") }
    expect_raises(ArgumentError, /amount/) { client.create_checkout_session(template_id: 1_i64, team_id: 1_i64, amount: 0_i64, name: "Order") }
    expect_raises(ArgumentError, /name/) { client.create_checkout_session(template_id: 1_i64, team_id: 1_i64, amount: 1_i64, name: " ") }
    expect_raises(ArgumentError, /currency/) { client.create_checkout_session(template_id: 1_i64, team_id: 1_i64, amount: 1_i64, name: "Order", currency: "US") }
    expect_raises(ArgumentError, /custom_webhook/) do
      client.create_checkout_session(template_id: 1_i64, team_id: 1_i64, amount: 1_i64, name: "Order", custom_webhook: "http://merchant.example/hook")
    end
    expect_raises(ArgumentError, /return_url/) do
      client.create_checkout_session(template_id: 1_i64, team_id: 1_i64, amount: 1_i64, name: "Order", return_url: "https://user@merchant.example/return")
    end
    transport.requests.should be_empty
  end

  it "rejects inconsistent or unsafe Payment Links+ responses" do
    {
      "object"         => payment_link_json.sub(%("object":"link"), %("object":"charge")),
      "team_id"        => payment_link_json(team_id: 99_i64),
      "amount"         => payment_link_json(amount: 99_i64),
      "currency"       => payment_link_json(currency: "USD"),
      "name"           => payment_link_json(name: "Other"),
      "multiple_usage" => payment_link_json(multiple_usage: true),
      "ID"             => payment_link_json(id: 0_i64),
      "active"         => payment_link_json.sub(%("status":"active"), %("status":"expired")),
      "HTTPS"          => payment_link_json(transaction_url: "http://linksplus.omise.co/ABC123"),
      "provider host"  => payment_link_json(transaction_url: "https://linksplus.omise.co.evil.test/ABC123"),
      "userinfo"       => payment_link_json(transaction_url: "https://user@linksplus.omise.co/ABC123"),
      "port"           => payment_link_json(transaction_url: "https://linksplus.omise.co:444/ABC123"),
      "checkout path"  => payment_link_json(transaction_url: "https://linksplus.omise.co/"),
    }.each do |field, json|
      transport = FakeTransport.new
      transport.enqueue(200, json)
      expect_raises(Omise::ResponseError, /#{field}/) do
        Omise::PaymentLinksClient.new("key", transport: transport).create_checkout_session(
          template_id: 3_672_i64,
          team_id: 3_388_i64,
          amount: 100_00_i64,
          name: "Order #42",
          currency: "THB",
          multiple_usage: false
        )
      end
    end
  end

  it "redacts its API key and validates its API base" do
    client = Omise::PaymentLinksClient.new("linksplus_super_secret")
    client.inspect.should_not contain("linksplus_super_secret")
    client.inspect.should contain("[REDACTED]")
    expect_raises(ArgumentError, /HTTPS/) do
      Omise::PaymentLinksClient.new("key", api_base: "http://linksplus-api.omise.co")
    end
    local = Omise::PaymentLinksClient.new("key", api_base: "http://127.0.0.1:3000", allow_insecure_api_base: true)
    local.api_base.should eq("http://127.0.0.1:3000")
  end
end

describe Omise::Client do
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
    source_request.headers["User-Agent"].should contain("omise-crystal/#{Omise::VERSION}")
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

  it "creates a TrueMoney JumpApp charge in one secret-key request" do
    transport = FakeTransport.new
    transport.enqueue(200, truemoney_charge_json)
    client = Omise::Client.new("pkey_test", "skey_test", transport: transport)

    charge = client.create_truemoney_jumpapp_charge(
      amount: 100_00_i64,
      return_uri: "https://merchant.example/truemoney-return",
      description: "Order #42",
      metadata: {"order_id" => "42"}
    )

    charge.truemoney_jumpapp?.should be_true
    charge.authorization_uri.not_nil!.host.should eq("pay.omise.co")
    transport.requests.size.should eq(1)
    request = transport.requests.first
    request.method.should eq("POST")
    request.uri.to_s.should eq("https://api.omise.co/charges")
    request.headers["Authorization"].should eq(basic("skey_test"))
    params = URI::Params.parse(request.body.not_nil!)
    params["amount"].should eq("10000")
    params["currency"].should eq("THB")
    params["source[type]"].should eq("truemoney_jumpapp")
    params["return_uri"].should eq("https://merchant.example/truemoney-return")
    params["description"].should eq("Order #42")
    params["metadata[order_id]"].should eq("42")
  end

  it "creates, retrieves, and adds reusable customer cards" do
    transport = FakeTransport.new
    transport.enqueue(200, customer_json)
    transport.enqueue(200, customer_json)
    transport.enqueue(200, customer_json(card_id: "card_test_new"))
    client = Omise::Client.new("pk", "sk", transport: transport)

    created = client.create_customer(
      token: "tokn_test_browser",
      email: "buyer@example.com",
      description: "GamesSite billing",
      metadata: {"user_id" => "42"}
    )
    created.default_card!.should eq("card_test_customer")
    create_params = URI::Params.parse(transport.requests[0].body.not_nil!)
    create_params["card"].should eq("tokn_test_browser")
    create_params["metadata[user_id]"].should eq("42")

    retrieved = client.retrieve_customer("cust_test_customer")
    retrieved.id.should eq("cust_test_customer")
    transport.requests[1].method.should eq("GET")
    transport.requests[1].uri.path.should eq("/customers/cust_test_customer")

    updated = client.add_customer_card(customer_id: "cust_test_customer", token: "tokn_test_new")
    updated.default_card!.should eq("card_test_new")
    transport.requests[2].method.should eq("PATCH")
    URI::Params.parse(transport.requests[2].body.not_nil!)["card"].should eq("tokn_test_new")
  end

  it "creates attended and merchant-initiated customer card charges" do
    transport = FakeTransport.new
    transport.enqueue(200, customer_charge_json(
      paid: false,
      status: "pending",
      authorize_uri: "https://api.omise.co/payments/paym_test/authorize",
      return_uri: "https://merchant.example/card-return"
    ))
    transport.enqueue(200, customer_charge_json)
    client = Omise::Client.new("pk", "sk", transport: transport)

    first = client.create_customer_card_charge(
      customer_id: "cust_test_customer",
      card_id: "card_test_customer",
      amount: 100_00_i64,
      return_uri: "https://merchant.example/card-return",
      metadata: {"invoice_id" => "invoice-1"}
    )
    first.authorization_required?.should be_true
    first_params = URI::Params.parse(transport.requests[0].body.not_nil!)
    first_params["customer"].should eq("cust_test_customer")
    first_params["card"].should eq("card_test_customer")
    first_params["transaction_indicator"].should eq("CIT")
    first_params.has_key?("recurring_reason").should be_false

    renewal = client.create_recurring_card_charge(
      customer_id: "cust_test_customer",
      amount: 100_00_i64,
      first_charge: "chrg_test_first",
      metadata: {"invoice_id" => "invoice-2"}
    )
    renewal.successful?.should be_true
    renewal_params = URI::Params.parse(transport.requests[1].body.not_nil!)
    renewal_params["transaction_indicator"].should eq("MIT")
    renewal_params["recurring_reason"].should eq("standing_order")
    renewal_params["first_charge"].should eq("chrg_test_first")
    renewal_params.has_key?("card").should be_false
  end

  it "rejects malformed customer card input before transport" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    expect_raises(ArgumentError, /token/) { client.create_customer(token: "card number") }
    expect_raises(ArgumentError, /customer ID/) { client.retrieve_customer("../customer") }
    expect_raises(ArgumentError, /card ID/) do
      client.create_customer_card_charge(customer_id: "cust_test_customer", card_id: "card_other-UPPER", amount: 100_i64)
    end
    expect_raises(ArgumentError, /transaction_indicator/) do
      client.create_customer_card_charge(customer_id: "cust_test_customer", amount: 100_i64, transaction_indicator: "server")
    end
    expect_raises(ArgumentError, /recurring_reason is required/) do
      client.create_customer_card_charge(customer_id: "cust_test_customer", amount: 100_i64, transaction_indicator: "MIT")
    end
    expect_raises(ArgumentError, /recurring_reason must/) do
      client.create_recurring_card_charge(customer_id: "cust_test_customer", amount: 100_i64, recurring_reason: "monthly")
    end
    expect_raises(ArgumentError, /first_charge/) do
      client.create_recurring_card_charge(customer_id: "cust_test_customer", amount: 100_i64, first_charge: "charge-one")
    end
    transport.requests.should be_empty
  end

  it "rejects inconsistent customer and customer-card responses" do
    {
      "object"       => customer_json.sub(%("object":"customer"), %("object":"charge")),
      "ID"           => customer_json(id: "other"),
      "cards object" => customer_json.sub(%("object":"list"), %("object":"card")),
      "card ID"      => customer_json(card_id: "other"),
      "default card" => customer_json.sub(%("default_card":"card_test_customer"), %("default_card":"card_test_missing")),
    }.each do |field, response|
      transport = FakeTransport.new
      transport.enqueue(200, response)
      expect_raises(Omise::ResponseError, /#{field}|customer ID is malformed/) do
        Omise::Client.new("pk", "sk", transport: transport).create_customer(token: "tokn_test_browser")
      end
    end

    transport = FakeTransport.new
    transport.enqueue(200, customer_charge_json(customer_id: "cust_test_other"))
    expect_raises(Omise::ResponseError, /customer ID/) do
      Omise::Client.new("pk", "sk", transport: transport).create_recurring_card_charge(
        customer_id: "cust_test_customer",
        amount: 100_00_i64
      )
    end
  end

  it "validates TrueMoney limits and redirect inputs before transport" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    {1_999_i64, 5_000_001_i64}.each do |amount|
      expect_raises(ArgumentError, /between 2000 and 5000000/) do
        client.create_truemoney_jumpapp_charge(amount: amount, return_uri: "https://merchant.example/return")
      end
    end
    expect_raises(ArgumentError, /return_uri/) do
      client.create_truemoney_jumpapp_charge(amount: 2_000_i64, return_uri: "https://user@merchant.example/return")
    end
    transport.requests.should be_empty
  end

  it "rejects inconsistent TrueMoney response data and unsafe authorization URLs" do
    {
      "amount"        => truemoney_charge_json(amount: 99_i64),
      "currency"      => truemoney_charge_json.sub(%("currency":"THB"), %("currency":"USD")),
      "source"        => truemoney_charge_json.sub("truemoney_jumpapp", "promptpay"),
      "card"          => truemoney_charge_json.sub(%("card":null), %("card":#{card_json})),
      "return_uri"    => truemoney_charge_json(return_uri: "https://merchant.example/other"),
      "authorization" => truemoney_charge_json(authorize_uri: "https://pay.omise.co.evil.test/payments/paym_test/authorize"),
      "lifecycle"     => truemoney_charge_json(authorize_uri: nil),
    }.each do |field, response|
      transport = FakeTransport.new
      transport.enqueue(200, response)
      expect_raises(Omise::ResponseError, /#{field}|TrueMoney JumpApp source|authorization URL/) do
        Omise::Client.new("pk", "sk", transport: transport).create_truemoney_jumpapp_charge(
          amount: 100_00_i64,
          return_uri: "https://merchant.example/truemoney-return"
        )
      end
    end
  end

  it "creates a card charge with exact secret-key request fields" do
    transport = FakeTransport.new
    transport.enqueue(200, card_charge_json(currency: "USD", metadata: {"order_id" => "42"}))
    charge = Omise::Client.new("pkey_test", "skey_test", transport: transport).create_card_charge(
      token: "tokn_test123", amount: 100_00_i64, currency: " usd ",
      description: "Order #42", metadata: {"order_id" => "42"},
      return_uri: "https://merchant.example/3ds-return"
    )

    charge.card?.should be_true
    charge.promptpay?.should be_false
    charge.card!.id.should eq("card_test")
    charge.metadata.should eq({"order_id" => "42"})
    charge.successful?.should be_true
    charge.result.should eq(Omise::ChargeResult::Successful)
    transport.requests.size.should eq(1)
    request = transport.requests.first
    request.method.should eq("POST")
    request.uri.to_s.should eq("https://api.omise.co/charges")
    request.headers["Authorization"].should eq(basic("skey_test"))
    request.headers["Omise-Version"].should eq("2019-05-29")
    params = URI::Params.parse(request.body.not_nil!)
    params["card"].should eq("tokn_test123")
    params["amount"].should eq("10000")
    params["currency"].should eq("USD")
    params["description"].should eq("Order #42")
    params["metadata[order_id]"].should eq("42")
    params["return_uri"].should eq("https://merchant.example/3ds-return")
    params.has_key?("source").should be_false
  end

  it "represents immediate success, 3DS authorization, and card failure" do
    transport = FakeTransport.new
    transport.enqueue(200, card_charge_json(paid: false, status: "pending", authorize_uri: "https://api.omise.co/payments/paym_test/authorize", return_uri: "https://merchant.example/return"))
    charge = Omise::Client.new("pk", "sk", transport: transport).create_card_charge(token: "tokn_test", amount: 100_00_i64, return_uri: "https://merchant.example/return")
    charge.authorization_required?.should be_true
    charge.result.should eq(Omise::ChargeResult::AuthorizationRequired)
    charge.authorization_uri.not_nil!.host.should eq("api.omise.co")

    transport.enqueue(200, card_charge_json(paid: false, status: "failed", failure_code: "failed_fraud_check", failure_message: "Payment rejected"))
    failed = Omise::Client.new("pk", "sk", transport: transport).create_card_charge(token: "tokn_test", amount: 100_00_i64)
    failed.failed?.should be_true
    failed.result.should eq(Omise::ChargeResult::Failed)
    failed.failure_code.should eq("failed_fraud_check")
    failed.failure_message.should eq("Payment rejected")
  end

  it "rejects unsafe or malformed card authorization URLs" do
    ["http://api.omise.co/payments/paym_test/authorize", "https://api.omise.co.evil.test/payments/paym_test/authorize",
     "https://user@api.omise.co/payments/paym_test/authorize", "https://api.omise.co:444/payments/paym_test/authorize",
     "https://api.omise.co/", "https://api.omise.co/charges/chrg_test", "not a uri"].each do |url|
      transport = FakeTransport.new
      transport.enqueue(200, card_charge_json(amount: 100_i64, paid: false, status: "pending", authorize_uri: url))
      expect_raises(Omise::ResponseError, /authorization URL/) do
        Omise::Client.new("pk", "sk", transport: transport).create_card_charge(token: "tokn_test", amount: 100_i64)
      end
    end
  end

  it "rejects unsafe authorization URLs on successful and failed card charges" do
    {true, false}.each do |paid|
      status = paid ? "successful" : "failed"
      transport = FakeTransport.new
      transport.enqueue(200, card_charge_json(paid: paid, status: status, authorize_uri: "https://api.omise.co.evil.test/payments/paym_test/authorize"))
      expect_raises(Omise::ResponseError, /authorization URL/) do
        Omise::Client.new("pk", "sk", transport: transport).create_card_charge(token: "tokn_test", amount: 100_00_i64)
      end
    end
  end

  it "allows HTTP return URLs only for loopback development hosts" do
    {
      "http://localhost:5000/return",
      "http://classic-app.hostari.localhost:5000/return",
      "http://127.0.0.1:5000/return",
      "http://[::1]:5000/return",
    }.each do |return_uri|
      transport = FakeTransport.new
      transport.enqueue(200, card_charge_json(return_uri: return_uri))

      charge = Omise::Client.new("pk", "sk", transport: transport).create_card_charge(
        token: "tokn_test", amount: 100_00_i64, return_uri: return_uri
      )

      charge.return_uri.should eq(return_uri)
    end
  end

  it "rejects invalid card charge inputs before transport" do
    transport = FakeTransport.new
    client = Omise::Client.new("pk", "sk", transport: transport)
    ["", " ", "card_test", "tokn_bad value"].each do |token|
      expect_raises(ArgumentError, /token/) { client.create_card_charge(token: token, amount: 1_i64) }
    end
    expect_raises(ArgumentError, /amount/) { client.create_card_charge(token: "tokn_test", amount: 0_i64) }
    ["US", "US1", "THAI"].each do |currency|
      expect_raises(ArgumentError, /currency/) { client.create_card_charge(token: "tokn_test", amount: 1_i64, currency: currency) }
    end
    ["http://merchant.example/return", "https://user@merchant.example/return", "https://merchant.example:444/return", "relative"].each do |uri|
      expect_raises(ArgumentError, /return_uri/) { client.create_card_charge(token: "tokn_test", amount: 1_i64, return_uri: uri) }
    end
    transport.requests.should be_empty
  end

  it "rejects semantic mismatches in created card charges" do
    {
      "object"      => card_charge_json.sub(%("object":"charge"), %("object":"refund")),
      "amount"      => card_charge_json(amount: 99_i64),
      "currency"    => card_charge_json(currency: "USD"),
      "source"      => card_charge_json.sub(%("source":null), %("source":#{source_json})),
      "card"        => card_charge_json.sub(%("card":#{card_json}), %("card":null)),
      "card object" => card_charge_json.sub(%("object":"card"), %("object":"source")),
      "lifecycle"   => card_charge_json(paid: false, status: "pending"),
    }.each do |field, json|
      transport = FakeTransport.new
      transport.enqueue(200, json)
      expect_raises(Omise::ResponseError, /#{field}/) do
        Omise::Client.new("pk", "sk", transport: transport).create_card_charge(token: "tokn_test", amount: 100_00_i64)
      end
    end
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
  it "parses nullable source and card and provides safe typed helpers" do
    card_charge = Omise::Charge.from_json(card_charge_json)
    card_charge.source.should be_nil
    card_charge.card!.id.should eq("card_test")
    card_charge.promptpay_source.should be_nil
    expect_raises(Omise::ResponseError, /PromptPay source/) { card_charge.promptpay_source! }

    promptpay = Omise::Charge.from_json(charge_json)
    promptpay.card.should be_nil
    promptpay.promptpay_source!.id.should eq("src_test")
    expect_raises(Omise::ResponseError, /card/) { promptpay.card! }
  end

  it "raises clearly when a QR URI is absent" do
    charge = Omise::Charge.from_json(charge_json.sub(%("scannable_code":), %("ignored_scannable_code":)))
    expect_raises(Omise::ResponseError, /PromptPay QR URI/) { charge.promptpay_qr_uri }
  end

  it "classifies expired and reversed charges as terminal" do
    expired = Omise::Charge.from_json(card_charge_json(paid: false, status: "expired"))
    expired.expired?.should be_true
    expired.terminal?.should be_true
    expired.result.should eq(Omise::ChargeResult::Expired)

    reversed_json = card_charge_json.sub(%("paid":true), %("paid":false,"reversed":true))
    reversed = Omise::Charge.from_json(reversed_json)
    reversed.reversed?.should be_true
    reversed.terminal?.should be_true
    reversed.result.should eq(Omise::ChargeResult::Reversed)
  end

  it "accepts authorization URLs only on exact documented Omise payment hosts" do
    %w(api.omise.co pay.omise.co).each do |host|
      charge = Omise::Charge.from_json(card_charge_json(
        paid: false,
        status: "pending",
        authorize_uri: "https://#{host}/payments/paym_test/authorize"
      ))
      charge.authorization_uri.not_nil!.host.should eq(host)
    end

    %w(api.omise.co.evil.test pay.omise.co.evil.test).each do |host|
      charge = Omise::Charge.from_json(card_charge_json(
        paid: false,
        status: "pending",
        authorize_uri: "https://#{host}/payments/paym_test/authorize"
      ))
      expect_raises(Omise::ResponseError, /exact Omise payment host/) { charge.authorization_uri }
    end
  end
end

describe Omise::WebhookSignature do
  it "verifies the raw body and accepts any signature during secret rotation" do
    body = %({"key":"charge.complete"})
    timestamp = 1_800_000_000_i64
    secret = "webhook-secret"
    signature = webhook_signature(body, timestamp, secret)

    Omise::WebhookSignature.verify!(
      body,
      "#{"00" * 32}, #{signature}",
      timestamp.to_s,
      Base64.strict_encode(secret),
      now: Time.unix(timestamp)
    )
  end

  it "rejects a changed body, malformed inputs, and replayed timestamps" do
    body = %({"key":"charge.complete"})
    timestamp = 1_800_000_000_i64
    secret = Base64.strict_encode("webhook-secret")
    signature = webhook_signature(body, timestamp, "webhook-secret")

    expect_raises(Omise::SignatureVerificationError, /does not match/) do
      Omise::WebhookSignature.verify!(body + " ", signature, timestamp.to_s, secret, now: Time.unix(timestamp))
    end
    expect_raises(Omise::SignatureVerificationError, /timestamp is malformed/) do
      Omise::WebhookSignature.verify!(body, signature, "tomorrow", secret, now: Time.unix(timestamp))
    end
    expect_raises(Omise::SignatureVerificationError, /outside the allowed tolerance/) do
      Omise::WebhookSignature.verify!(body, signature, timestamp.to_s, secret, now: Time.unix(timestamp + 301))
    end
    expect_raises(Omise::SignatureVerificationError, /secret is invalid/) do
      Omise::WebhookSignature.verify!(body, signature, timestamp.to_s, "not base64!", now: Time.unix(timestamp))
    end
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

describe Omise::CardVerifier do
  it "retrieves a successful non-3DS charge.create event" do
    transport = FakeTransport.new
    transport.enqueue(200, card_charge_json)
    verified = Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(
      Omise::Event.parse(event_json(card_charge_json, "charge.create"))
    )
    verified.successful?.should be_true
  end

  it "retrieves and verifies matching terminal card charge data" do
    [
      card_charge_json,
      card_charge_json(paid: false, status: "failed", failure_code: "payment_rejected", failure_message: "Card declined"),
    ].each do |charge_json|
      transport = FakeTransport.new
      transport.enqueue(200, charge_json)
      verified = Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(
        Omise::Event.parse(event_json(charge_json))
      )
      verified.card!.id.should eq("card_test")
    end
  end

  it "rejects malformed webhook and authoritative card shapes" do
    [
      card_charge_json.sub(%("object":"card"), %("object":"source")),
      card_charge_json(card_id: ""),
      card_charge_json.sub(%("source":null), %("source":#{source_json})),
    ].each do |json|
      transport = FakeTransport.new
      expect_raises(Omise::VerificationError, /invalid card shape/) do
        Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(Omise::Event.parse(event_json(json)))
      end
      transport.requests.should be_empty
    end

    transport = FakeTransport.new
    transport.enqueue(200, card_charge_json.sub(%("object":"card"), %("object":"source")))
    expect_raises(Omise::VerificationError, /invalid card shape/) do
      Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(Omise::Event.parse(event_json(card_charge_json)))
    end
  end

  it "rejects mismatches, nonterminal charges, and non-card events" do
    {
      "amount mismatch"   => card_charge_json(amount: 200_i64),
      "currency mismatch" => card_charge_json(currency: "USD"),
      "card ID mismatch"  => card_charge_json(card_id: "card_other"),
      "not terminal"      => card_charge_json(paid: false, status: "pending", authorize_uri: "https://api.omise.co/payments/paym_test/authorize"),
    }.each do |message, remote|
      transport = FakeTransport.new
      transport.enqueue(200, remote)
      expect_raises(Omise::VerificationError, /#{message}/) do
        Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(Omise::Event.parse(event_json(card_charge_json)))
      end
    end

    transport = FakeTransport.new
    expect_raises(Omise::VerificationError, /not a card/) do
      Omise::CardVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(Omise::Event.parse(event_json))
    end
    transport.requests.should be_empty
  end
end

describe Omise::TrueMoneyJumpAppVerifier do
  it "retrieves matching successful, failed, and expired terminal charges" do
    {
      "successful" => truemoney_charge_json(paid: true, status: "successful", authorize_uri: nil),
      "failed"     => truemoney_charge_json(status: "failed", authorize_uri: nil),
      "expired"    => truemoney_charge_json(status: "expired", authorize_uri: nil),
    }.each do |status, remote_json|
      transport = FakeTransport.new
      transport.enqueue(200, remote_json)
      event_key = status == "expired" ? "charge.expire" : "charge.complete"
      verified = Omise::TrueMoneyJumpAppVerifier.new(
        Omise::Client.new("pk", "sk", transport: transport)
      ).verify(Omise::Event.parse(event_json(remote_json, event_key)))
      verified.status.should eq(status)
    end
  end

  it "rejects nonterminal, mismatched, and non-TrueMoney events" do
    transport = FakeTransport.new
    transport.enqueue(200, truemoney_charge_json)
    expect_raises(Omise::VerificationError, /not terminal/) do
      Omise::TrueMoneyJumpAppVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(
        Omise::Event.parse(event_json(truemoney_charge_json))
      )
    end

    transport = FakeTransport.new
    transport.enqueue(200, truemoney_charge_json(amount: 200_00_i64, paid: true, status: "successful", authorize_uri: nil))
    expect_raises(Omise::VerificationError, /amount mismatch/) do
      Omise::TrueMoneyJumpAppVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(
        Omise::Event.parse(event_json(truemoney_charge_json(paid: true, status: "successful", authorize_uri: nil)))
      )
    end

    transport = FakeTransport.new
    expect_raises(Omise::VerificationError, /not TrueMoney JumpApp/) do
      Omise::TrueMoneyJumpAppVerifier.new(Omise::Client.new("pk", "sk", transport: transport)).verify(
        Omise::Event.parse(event_json)
      )
    end
    transport.requests.should be_empty
  end
end

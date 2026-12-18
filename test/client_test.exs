defmodule Rampsend.ClientTest do
  use ExUnit.Case, async: false

  @key "rs_test_secretsecretsecret9876"

  test "builds a client with defaults" do
    c = Rampsend.Client.new(api_key: @key)
    assert c.base_url == "https://app.rampsend.com/api/v1"
    assert c.timeout == 30_000
    assert c.connect_timeout == 10_000
    assert c.max_retries == 2
  end

  test "reads the key from RAMPSEND_API_KEY" do
    System.put_env("RAMPSEND_API_KEY", @key)

    try do
      c = Rampsend.Client.new()
      assert Rampsend.Client.__api_key__(c) == @key
    after
      System.delete_env("RAMPSEND_API_KEY")
    end
  end

  test "refuses a missing key" do
    System.delete_env("RAMPSEND_API_KEY")
    assert_raise ArgumentError, ~r/missing Rampsend API key/, fn -> Rampsend.Client.new() end
  end

  test "refuses keys with CR, LF or whitespace without echoing them" do
    for bad <- [
          "rs_test_abc\r\nX-Evil: 1",
          "rs_test_abc def",
          "rs_test_abc\t",
          " rs_test_abc",
          "rs_test_é"
        ] do
      error = assert_raise ArgumentError, fn -> Rampsend.Client.new(api_key: bad) end
      refute error.message =~ "rs_test_abc"
    end
  end

  test "inspect never shows the key" do
    c = Rampsend.Client.new(api_key: @key)
    shown = inspect(c)
    refute shown =~ @key
    refute shown =~ "secretsecret"
    assert shown =~ "rs_test_…9876"

    raw = inspect(c, structs: false)
    refute raw =~ @key
    refute raw =~ "secretsecret"
  end

  test "redact shows at most the last 4 characters" do
    assert Rampsend.Client.redact(@key) == "rs_test_…9876"
    assert Rampsend.Client.redact("rs_test_short") == "rs_test_…"
    assert Rampsend.Client.redact(nil) == "…"
  end

  test "only https base URLs, plain http only for loopback" do
    assert_raise ArgumentError, ~r/insecure/, fn ->
      Rampsend.Client.new(api_key: @key, base_url: "http://api.example.com/v1")
    end

    assert_raise ArgumentError, fn ->
      Rampsend.Client.new(api_key: @key, base_url: "ftp://example.com")
    end

    assert_raise ArgumentError, fn ->
      Rampsend.Client.new(api_key: @key, base_url: "https://u:p@example.com")
    end

    for ok <- [
          "http://localhost:4000/api/v1",
          "http://127.0.0.1:4000",
          "http://[::1]:4000",
          "https://example.com/v1/"
        ] do
      c = Rampsend.Client.new(api_key: @key, base_url: ok)
      refute String.ends_with?(c.base_url, "/")
    end
  end

  test "rejects unknown options and bad values" do
    assert_raise ArgumentError, fn -> Rampsend.Client.new(api_key: @key, verify: false) end
    assert_raise ArgumentError, fn -> Rampsend.Client.new(api_key: @key, max_retries: -1) end
    assert_raise ArgumentError, fn -> Rampsend.Client.new(api_key: @key, timeout: 0) end
  end
end

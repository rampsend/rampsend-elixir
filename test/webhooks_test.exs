defmodule Rampsend.WebhooksTest do
  use ExUnit.Case, async: true

  alias Rampsend.WebhookVerificationError, as: VerificationError

  @vectors "test/fixtures/webhook-vectors.json" |> File.read!() |> Jason.decode!()
  @secret @vectors["secret"]
  @now @vectors["now"]

  defp headers(c),
    do: %{
      "webhook-id" => c["id"],
      "webhook-timestamp" => c["timestamp"],
      "webhook-signature" => c["signature"]
    }

  for c <- @vectors["cases"] do
    @case c
    test "vector #{c["name"]}" do
      c = @case

      result =
        Rampsend.Webhooks.verify(c["body"], headers(c), @secret,
          now: @now,
          tolerance: @vectors["tolerance_seconds"]
        )

      if c["valid"] do
        assert {:ok, %{"type" => "email.delivered"}} = result
        assert Rampsend.Webhooks.valid?(c["body"], headers(c), @secret, now: @now)
      else
        assert {:error, %VerificationError{}} = result
        refute Rampsend.Webhooks.valid?(c["body"], headers(c), @secret, now: @now)
      end
    end
  end

  defp valid_case, do: Enum.find(@vectors["cases"], &(&1["name"] == "valid"))

  test "header names are case-insensitive and lists work" do
    c = valid_case()

    hs = [
      {"Webhook-Id", c["id"]},
      {"WEBHOOK-TIMESTAMP", c["timestamp"]},
      {"Webhook-Signature", c["signature"]}
    ]

    assert {:ok, _} = Rampsend.Webhooks.verify(c["body"], hs, @secret, now: @now)
  end

  test "Rampsend-Signature fallback" do
    c = valid_case()

    hs = %{
      "webhook-id" => c["id"],
      "Rampsend-Signature" => @vectors["rampsend_signature_header_example"]
    }

    assert {:ok, _} = Rampsend.Webhooks.verify(c["body"], hs, @secret, now: @now)

    # The id is still required.
    assert {:error, %VerificationError{reason: :missing_id}} =
             Rampsend.Webhooks.verify(c["body"], Map.delete(hs, "webhook-id"), @secret, now: @now)

    # Too old through the fallback too.
    assert {:error, %VerificationError{reason: :timestamp_too_old}} =
             Rampsend.Webhooks.verify(c["body"], hs, @secret, now: @now + 1000)
  end

  test "missing or malformed pieces are refused" do
    c = valid_case()
    h = headers(c)

    assert {:error, %{reason: :missing_id}} =
             Rampsend.Webhooks.verify(c["body"], Map.delete(h, "webhook-id"), @secret, now: @now)

    assert {:error, %{reason: :missing_signature}} =
             Rampsend.Webhooks.verify(c["body"], Map.delete(h, "webhook-signature"), @secret,
               now: @now
             )

    assert {:error, %{reason: :missing_timestamp}} =
             Rampsend.Webhooks.verify(c["body"], Map.delete(h, "webhook-timestamp"), @secret,
               now: @now
             )

    assert {:error, %{reason: :invalid_timestamp}} =
             Rampsend.Webhooks.verify(c["body"], %{h | "webhook-timestamp" => "-5"}, @secret,
               now: @now
             )

    assert {:error, %{reason: :invalid_secret}} =
             Rampsend.Webhooks.verify(c["body"], h, "whsec_!!!", now: @now)

    assert {:error, %{reason: :no_matching_signature}} =
             Rampsend.Webhooks.verify(c["body"], %{h | "webhook-signature" => "v1,!!!"}, @secret,
               now: @now
             )
  end

  test "body size cap" do
    c = valid_case()

    assert {:error, %{reason: :payload_too_large}} =
             Rampsend.Webhooks.verify(c["body"], headers(c), @secret,
               now: @now,
               max_body_bytes: 10
             )
  end

  test "a re-serialized body fails (verify the raw bytes)" do
    c = valid_case()
    reencoded = c["body"] |> Jason.decode!() |> Jason.encode!(pretty: true)
    assert {:error, _} = Rampsend.Webhooks.verify(reencoded, headers(c), @secret, now: @now)
  end

  test "parsed payloads are refused (only the raw body verifies)" do
    c = valid_case()
    parsed = Jason.decode!(c["body"])

    for bad <- [parsed, [c["body"]], nil, 123] do
      assert {:error, %VerificationError{reason: :invalid_payload} = e} =
               Rampsend.Webhooks.verify(bad, headers(c), @secret, now: @now)

      refute e.message =~ @secret
      refute Rampsend.Webhooks.valid?(bad, headers(c), @secret, now: @now)
    end
  end

  test "tolerance applies in both directions" do
    c = valid_case()
    ts = String.to_integer(c["timestamp"])

    assert {:ok, _} = Rampsend.Webhooks.verify(c["body"], headers(c), @secret, now: ts + 300)
    assert {:ok, _} = Rampsend.Webhooks.verify(c["body"], headers(c), @secret, now: ts - 300)

    assert {:error, %{reason: :timestamp_too_old}} =
             Rampsend.Webhooks.verify(c["body"], headers(c), @secret, now: ts + 301)

    assert {:error, %{reason: :timestamp_too_new}} =
             Rampsend.Webhooks.verify(c["body"], headers(c), @secret, now: ts - 301)
  end

  test "a wrong secret fails and the error never shows the secret" do
    c = valid_case()
    other = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

    assert {:error, %VerificationError{reason: :no_matching_signature} = e} =
             Rampsend.Webhooks.verify(c["body"], headers(c), other, now: @now)

    refute Exception.message(e) =~ other
    refute inspect(e) =~ other
  end

  test "any of several signatures may match" do
    c = valid_case()
    bogus = "v1," <> Base.encode64(:crypto.strong_rand_bytes(32))
    h = %{headers(c) | "webhook-signature" => bogus <> " " <> c["signature"]}
    assert {:ok, _} = Rampsend.Webhooks.verify(c["body"], h, @secret, now: @now)
  end
end

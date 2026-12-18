defmodule Rampsend.HTTP do
  @moduledoc """
  The behaviour an HTTP adapter implements. The default is `Rampsend.HTTP.Httpc`
  (OTP's built-in client, no extra dependency). Plug in another client with
  `Rampsend.Client.new(http: {MyAdapter, opts})`.

  An adapter must:

    * send exactly the method, URL, headers and body it is given;
    * never follow redirects (return the 3xx response as it is);
    * verify TLS certificates and host names;
    * stop reading and return `{:error, :response_too_large}` once the body
      passes `request.max_response_bytes`;
    * return `{:error, :timeout}` for timeouts and `{:error, reason}` for other
      transport failures.

  Example with Req:

      defmodule MyApp.RampsendReq do
        @behaviour Rampsend.HTTP

        @impl true
        def request(req, _opts) do
          case Req.request(method: req.method, url: req.url, headers: req.headers,
                           body: req.body, redirect: false, retry: false, decode_body: false,
                           receive_timeout: req.timeout) do
            {:ok, resp} ->
              {:ok, %{status: resp.status, body: resp.body,
                      headers: for({k, vs} <- resp.headers, v <- List.wrap(vs), do: {k, v})}}
            {:error, %{reason: :timeout}} -> {:error, :timeout}
            {:error, e} -> {:error, e}
          end
        end
      end
  """

  @type request :: %{
          method: :get | :post | :put | :patch | :delete,
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          timeout: pos_integer(),
          connect_timeout: pos_integer(),
          max_response_bytes: pos_integer()
        }

  @type response :: %{
          status: non_neg_integer(),
          headers: [{String.t(), String.t()}],
          body: binary()
        }

  @callback request(request(), opts :: keyword()) :: {:ok, response()} | {:error, term()}
end

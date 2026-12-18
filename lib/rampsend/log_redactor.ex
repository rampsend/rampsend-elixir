defmodule Rampsend.LogRedactor do
  @moduledoc """
  Keeps API keys out of crash reports.

  The default HTTP adapter hands each request, `Authorization` header included,
  to `:httpc`'s own processes. If one of them crashed, OTP's crash report
  (`gen_server` state, `proc_lib` mailbox, stack arguments) could print that
  header. While the `:rampsend` application runs, this module is installed as a
  `:logger` primary filter that, for error-level events only, masks
  `Bearer <token>` values and anything shaped like a Rampsend key
  (`rs_live_…`, `rs_test_…`) before any handler formats the event. Other events
  pass untouched and nothing is ever dropped.

  Turn it off with `config :rampsend, redact_logs: false`. It can't reach what
  doesn't go through `:logger` (for example `:sys.get_state/1` on an `:httpc`
  process, or a crash dump); keep crash dumps private.
  """

  @filter_id :rampsend_redact_credentials
  @levels [:error, :critical, :alert, :emergency]
  @max_depth 64

  @doc false
  def filter_id, do: @filter_id

  @doc "Installs the filter (idempotent). Called when the application starts."
  @spec install() :: :ok | {:error, term()}
  def install do
    if Application.get_env(:rampsend, :redact_logs, true) do
      case :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, []}) do
        :ok -> :ok
        {:error, {:already_exist, _}} -> :ok
        other -> other
      end
    else
      :ok
    end
  end

  @doc "Removes the filter. Called when the application stops."
  @spec uninstall() :: :ok
  def uninstall do
    _ = :logger.remove_primary_filter(@filter_id)
    :ok
  end

  @doc false
  def filter(%{level: level, msg: msg, meta: meta} = event, _config) when level in @levels do
    %{event | msg: redact_msg(msg), meta: walk(meta, 0)}
  rescue
    _ -> event
  catch
    _, _ -> event
  end

  def filter(_event, _config), do: :ignore

  defp redact_msg({:report, report}), do: {:report, walk(report, 0)}
  defp redact_msg({:string, chardata}), do: {:string, walk(chardata, 0)}
  defp redact_msg({format, args}) when is_list(args), do: {format, walk(args, 0)}
  defp redact_msg(other), do: other

  @doc false
  # Masks credentials anywhere inside a term (binaries, charlists, nested data).
  def walk(_term, depth) when depth > @max_depth, do: :"[rampsend: too deep to check]"
  def walk(term, _depth) when is_binary(term), do: redact_string(term)

  def walk(term, depth) when is_list(term) do
    if term != [] and :io_lib.printable_unicode_list(term) do
      string = List.to_string(term)
      redacted = redact_string(string)
      if redacted == string, do: term, else: String.to_charlist(redacted)
    else
      walk_list(term, depth + 1)
    end
  end

  def walk(term, depth) when is_tuple(term) do
    term |> Tuple.to_list() |> Enum.map(&walk(&1, depth + 1)) |> List.to_tuple()
  end

  def walk(term, depth) when is_map(term), do: :maps.map(fn _k, v -> walk(v, depth + 1) end, term)
  def walk(term, _depth), do: term

  # Proper and improper lists.
  defp walk_list([h | t], depth), do: [walk(h, depth) | walk_list(t, depth)]
  defp walk_list([], _depth), do: []
  defp walk_list(tail, depth), do: walk(tail, depth)

  @bearer ~r/(bearer\s+)[^\s"',;\]\}\)>]+/i
  @key ~r/\brs_[a-z]+_[A-Za-z0-9_\-]{6,}/

  @doc false
  # Byte-wise patterns (no unicode flag), so non-UTF-8 data is checked too.
  def redact_string(string) do
    string
    |> then(&Regex.replace(@bearer, &1, "\\1[REDACTED]"))
    |> then(&Regex.replace(@key, &1, "rs_[REDACTED]"))
  end
end

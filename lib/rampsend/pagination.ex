defmodule Rampsend.Pagination do
  @moduledoc """
  Lazy, auto-paging streams over paginated lists.

      client
      |> Rampsend.Emails.list_stream(status: "bounced", limit: 100)
      |> Stream.take(500)
      |> Enum.each(&IO.inspect/1)

  Two styles exist, and the generated `*_stream` functions pick the right one:

    * cursor lists (most of them) pass the answer's `next_cursor` back until it
      is `nil` (see `stream/2`);
    * page lists (`Rampsend.Profiles.list/2`) ask for page 1, 2, 3, … while the
      answer says `has_more` (see `page_stream/2`).

  Pages are fetched only as the stream is consumed. Errors are raised as
  `Rampsend.Error` (streams can't return tuples). A stream stops with an error
  (`kind: :pagination`, `code: "invalid_response"`) when the API returns a
  cursor it already returned, and after #{10_000} pages, so a misbehaving
  answer can never loop forever.
  """

  alias Rampsend.{Error, Page}

  @max_pages 10_000

  @doc false
  def max_pages, do: @max_pages

  @doc """
  Builds a stream from `fetch`, a function that takes a cursor (`nil` for the
  first page) and returns `{:ok, %Rampsend.Page{}}` or `{:error, error}`.

  Options: `:cursor` - start from this cursor instead of the first page.
  """
  @spec stream((String.t() | nil -> {:ok, Page.t()} | {:error, Error.t()}), keyword()) ::
          Enumerable.t()
  def stream(fetch, opts \\ []) when is_function(fetch, 1) do
    start = Keyword.get(opts, :cursor)

    Stream.resource(
      fn -> {:next, start, MapSet.new(List.wrap(start)), 0} end,
      fn
        :done ->
          {:halt, :done}

        {:next, _cursor, _seen, @max_pages} ->
          raise too_many_pages()

        {:next, cursor, seen, count} ->
          case fetch.(cursor) do
            {:ok, %Page{data: data, next_cursor: nil}} ->
              {data, :done}

            {:ok, %Page{data: data, next_cursor: next}} ->
              if MapSet.member?(seen, next) do
                raise %Error{
                  kind: :pagination,
                  code: "invalid_response",
                  message:
                    "The API returned a cursor it had already returned; stopping to avoid a loop"
                }
              end

              {data, {:next, next, MapSet.put(seen, next), count + 1}}

            other ->
              fail(other)
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc """
  Builds a stream over a page-numbered list from `fetch`, a function that takes
  a page number and returns `{:ok, %Rampsend.Page{}}` or `{:error, error}`.
  Pages are fetched while the answer's `has_more` is `true`.

  Options: `:page` - the first page to fetch (default `1`).
  """
  @spec page_stream((pos_integer() -> {:ok, Page.t()} | {:error, Error.t()}), keyword()) ::
          Enumerable.t()
  def page_stream(fetch, opts \\ []) when is_function(fetch, 1) do
    first =
      case Keyword.get(opts, :page, 1) do
        n when is_integer(n) and n >= 1 -> n
        other -> raise ArgumentError, ":page must be a positive integer, got: #{inspect(other)}"
      end

    Stream.resource(
      fn -> {:next, first, 0} end,
      fn
        :done ->
          {:halt, :done}

        {:next, _page, @max_pages} ->
          raise too_many_pages()

        {:next, page, count} ->
          case fetch.(page) do
            {:ok, %Page{data: data, has_more: true}} when data != [] ->
              {data, {:next, page + 1, count + 1}}

            {:ok, %Page{data: data}} ->
              {data, :done}

            other ->
              fail(other)
          end
      end,
      fn _ -> :ok end
    )
  end

  defp too_many_pages do
    %Error{
      kind: :pagination,
      code: "invalid_response",
      message: "Stopped after #{@max_pages} pages to avoid an endless loop"
    }
  end

  defp fail({:error, %Error{} = error}), do: raise(error)

  defp fail(_other),
    do:
      raise(
        ArgumentError,
        "the page function returned something other than {:ok, page} / {:error, error}"
      )
end

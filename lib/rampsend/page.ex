defmodule Rampsend.Page do
  @moduledoc """
  One page of a paginated list:

    * `data` - the items;
    * `next_cursor` - cursor lists: pass it back (as `cursor:`, or the list's own
      cursor option such as `after:`) for the next page; `nil` on the last page;
    * `page` - page-numbered lists (`Rampsend.Profiles.list/2`): this page's number;
    * `has_more` - whether another page follows;
    * `raw` - the whole decoded answer.

  To walk every page, use the generated `*_stream` functions (such as
  `Rampsend.Emails.list_stream/2`) or `Rampsend.Pagination`.
  """

  defstruct data: [], next_cursor: nil, page: nil, has_more: false, raw: %{}

  @type t(item) :: %__MODULE__{
          data: [item],
          next_cursor: String.t() | nil,
          page: pos_integer() | nil,
          has_more: boolean(),
          raw: map()
        }

  @type t :: t(term())
end

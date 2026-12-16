defmodule Web.Resolver do
  @moduledoc false

  # Finds the dispatcher of `Web.fetch/2` for the scheme of a URL, as the
  # steps "scheme fetch" of the Fetch Standard: HTTP for `http:` and
  # `https:`, and `Web.Dispatcher.Blob` for `blob:`. Each other scheme goes
  # to `Web.Dispatcher.Scheme`: `about:blank` and a `data:` URL give a
  # response, and each other URL gives a network error. Thus a URL of a user
  # with a different scheme, such as `tcp:`, makes no connection. For a
  # connection of TCP with no HTTP, use `Web.connect/2`.

  @spec resolve(Web.URL.t()) :: module()
  def resolve(%Web.URL{} = url) do
    case Web.URL.protocol(url) do
      protocol when protocol in ["http:", "https:"] -> Web.Dispatcher.HTTP
      "blob:" -> Web.Dispatcher.Blob
      _other -> Web.Dispatcher.Scheme
    end
  end
end

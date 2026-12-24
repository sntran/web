defmodule Web.Internal.Referrer do
  @moduledoc false

  # The algorithms of Referrer Policy (W3C) for the requests of `Web.fetch/2`.
  #
  # The referrer of a request is `"about:client"` for "client", `""` for
  # "no-referrer", or a URL as a string: see `Web.Request`. The referrer
  # "client" is the URL of the document or of the worker that makes the
  # request. A library has no such URL, thus "client" gives no referrer.
  #
  # "Main fetch" of the Fetch Standard determines the referrer for each URL
  # of the request, from the referrer that it determined for the URL before:
  # a referrer that a redirect to a different origin made shorter stays
  # short after a redirect back to the first origin.

  alias Web.Internal.Address
  alias Web.URL

  # The steps for each policy as a table: what goes to a URL of the same
  # origin, to a URL of a different origin, and from a URL that is
  # trustworthy to a URL that is not (a downgrade). Two URLs of one origin
  # have the same scheme and host, thus they are never a downgrade.
  @policies %{
    "no-referrer" => {:none, :none, :none},
    "no-referrer-when-downgrade" => {:url, :url, :none},
    "same-origin" => {:url, :none, :none},
    "origin" => {:origin, :origin, :origin},
    "strict-origin" => {:origin, :origin, :none},
    "origin-when-cross-origin" => {:url, :origin, :origin},
    "strict-origin-when-cross-origin" => {:url, :origin, :none},
    "unsafe-url" => {:url, :url, :url}
  }

  # The policy container of the Standard starts with this policy.
  @default_policy "strict-origin-when-cross-origin"

  # A referrer that is longer becomes its origin.
  @max_length 4096

  @doc "The referrer policies of the Standard, without the empty string."
  @spec policies() :: [String.t()]
  def policies, do: Map.keys(@policies)

  @doc """
  The steps of "main fetch" for the referrer: a request with the empty
  policy gets the default policy, and the referrer becomes the result of
  "determine request's referrer" for the current URL of the request.
  """
  @spec determine(Web.Request.t()) :: Web.Request.t()
  def determine(%Web.Request{referrer_policy: ""} = request),
    do: determine(%{request | referrer_policy: @default_policy})

  def determine(%Web.Request{referrer: referrer} = request)
      when referrer in ["", "about:client"],
      do: %{request | referrer: ""}

  def determine(%Web.Request{} = request) do
    source = URL.new(request.referrer)

    # The result of "strip url for use as a referrer" is no referrer for a
    # local scheme (about, blob, and data). The Standard permits a user
    # agent to send less: here only an HTTP(S) URL is a referrer. Thus the
    # path of a `file:` URL does not go to a server.
    referrer =
      if source.protocol in ["http:", "https:"],
        do: referrer(request.referrer_policy, strip(source), request.url),
        else: ""

    %{request | referrer: referrer}
  end

  @doc """
  The steps "set request's referrer policy on redirect": the policy of the
  header `Referrer-Policy` of the response, or the policy of the request
  when the header has no policy.
  """
  @spec policy_on_redirect([{String.t(), String.t()}], String.t()) :: String.t()
  def policy_on_redirect(fields, policy) do
    tokens =
      for {"referrer-policy", value} <- fields,
          token <- String.split(value, ","),
          token = token |> String.trim() |> String.downcase(:ascii),
          is_map_key(@policies, token),
          do: token

    List.last(tokens, policy)
  end

  # "Strip url for use as a referrer": no user name, no password, and no
  # fragment.
  defp strip(url), do: url |> URL.username("") |> URL.password("") |> URL.hash("")

  defp referrer(policy, url, current) do
    {same_origin, cross_origin, downgrade} = Map.fetch!(@policies, policy)

    cond do
      URL.origin(url) == URL.origin(current) -> text(same_origin, url)
      trustworthy?(url) and not trustworthy?(current) -> text(downgrade, url)
      true -> text(cross_origin, url)
    end
  end

  defp text(:none, _url), do: ""
  defp text(:origin, url), do: URL.origin(url) <> "/"

  defp text(:url, url) do
    href = URL.href(url)
    if byte_size(href) > @max_length, do: text(:origin, url), else: href
  end

  # "Potentially trustworthy URL" of Secure Contexts, for an HTTP(S) URL. The
  # Standard permits the host `localhost` only for a user agent that never
  # asks a name server for it. The library uses the names of the system, thus
  # only an address of the machine is trustworthy.
  defp trustworthy?(%URL{protocol: "https:"}), do: true

  defp trustworthy?(%URL{hostname: hostname}) do
    case Address.ip(hostname) do
      {:ok, {127, _b, _c, _d}} -> true
      {:ok, address} -> address == {0, 0, 0, 0, 0, 0, 0, 1}
      :error -> false
    end
  end
end

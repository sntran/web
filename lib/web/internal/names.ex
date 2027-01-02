defmodule Web.Internal.Names do
  @moduledoc false

  # The names that `use Web` gives, and its options `:only` and `:except`:
  # see `Web`.
  #
  # The lists are in functions, not in module attributes: a module name in
  # an attribute is a compile-time dependency.

  # The functions and the macros that `use Web` imports.
  defp imports do
    %{
      Web => [
        connect: 1,
        connect: 2,
        fetch: 1,
        fetch: 2,
        await: 1,
        using: 2,
        atob: 1,
        btoa: 1,
        structured_clone: 1,
        structured_clone: 2,
        report_error: 1,
        report_error: 2,
        set_timeout: 1,
        set_timeout: 2,
        set_timeout: 3,
        set_interval: 1,
        set_interval: 2,
        set_interval: 3,
        clear_timeout: 1,
        clear_interval: 1,
        encode_uri: 1,
        encode_uri_component: 1,
        decode_uri: 1,
        decode_uri_component: 1
      ],
      Web.DSL => [new: 2]
    }
  end

  # The modules that get an alias. `Web.SyntaxError` and `Web.Node` are not here:
  # their aliases hide the `SyntaxError` and the `Node` of Elixir.
  defp aliases do
    [
      Web.AbortableGovernor,
      Web.AbortController,
      Web.AbortSignal,
      Web.AggregateError,
      Web.ArrayBuffer,
      Web.AsyncContext,
      Web.AsyncIterator,
      Web.Blob,
      Web.BroadcastChannel,
      Web.ByteLengthQueuingStrategy,
      Web.Cache,
      Web.CacheStorage,
      Web.CDATASection,
      Web.CloseEvent,
      Web.Comment,
      Web.CompressionStream,
      Web.Console,
      Web.CountingGovernor,
      Web.CountQueuingStrategy,
      Web.Crypto,
      Web.CryptoKey,
      Web.CustomEvent,
      Web.DecompressionStream,
      Web.Document,
      Web.DocumentFragment,
      Web.DocumentType,
      Web.DOMException,
      Web.DOMParser,
      Web.DOMTokenList,
      Web.Element,
      Web.ErrorEvent,
      Web.Event,
      Web.EventSource,
      Web.EventTarget,
      Web.ExtendableEvent,
      Web.File,
      Web.FormData,
      Web.Governor,
      Web.GovernorToken,
      Web.Headers,
      Web.HTMLRewriter,
      Web.HTMLTemplateElement,
      Web.Iterator,
      Web.Lock,
      Web.LockManager,
      Web.MessageChannel,
      Web.MessageEvent,
      Web.MessagePort,
      Web.Navigator,
      Web.Performance,
      Web.PerformanceObserver,
      Web.PerformanceObserverEntryList,
      Web.PerformanceResourceTiming,
      Web.PerformanceServerTiming,
      Web.ProcessingInstruction,
      Web.Promise,
      Web.PromiseRejectionEvent,
      Web.QuotaExceededError,
      Web.RangeError,
      Web.ReadableByteStreamController,
      Web.ReadableStream,
      Web.ReadableStreamAsyncIterator,
      Web.ReadableStreamBYOBReader,
      Web.ReadableStreamBYOBRequest,
      Web.ReadableStreamDefaultController,
      Web.ReadableStreamDefaultReader,
      Web.Request,
      Web.Response,
      Web.Socket,
      Web.SubtleCrypto,
      Web.SuppressedError,
      Web.Symbol,
      Web.Text,
      Web.TextDecoder,
      Web.TextDecoderStream,
      Web.TextEncoder,
      Web.TextEncoderStream,
      Web.TransformStream,
      Web.TransformStreamDefaultController,
      Web.TypeError,
      Web.Uint8Array,
      Web.URIError,
      Web.URL,
      Web.URLPattern,
      Web.URLSearchParams,
      Web.WebSocket,
      Web.WebSocketError,
      Web.WebSocketStream,
      Web.WritableStream,
      Web.WritableStreamDefaultController,
      Web.WritableStreamDefaultWriter,
      Web.XMLSerializer
    ]
  end

  @doc """
  Returns the names of `use Web` with `options`: the modules that get an
  alias, and the functions to import for each module. `options` is the code
  of the options.
  """
  @spec select!(Macro.t()) :: {[module()], [{module(), keyword(arity())}]}
  def select!([]), do: {aliases(), Map.to_list(imports())}

  def select!([{option, list}]) when option in [:only, :except] and is_list(list) do
    all = aliases() ++ Enum.flat_map(imports(), fn {_module, functions} -> functions end)
    names = Enum.map(list, &name!(&1, all, option))
    selected? = &(&1 in names == (option == :only))

    {Enum.filter(aliases(), selected?),
     Enum.map(imports(), fn {module, functions} -> {module, Enum.filter(functions, selected?)} end)}
  end

  def select!(options) do
    raise ArgumentError,
          "The options of `use Web` must be `only: names` or `except: names`, where names is " <>
            "a list such as [Response, fetch: 1], got: #{Macro.to_string(options)}"
  end

  # `File` and `Web.File` are the same name. The name is a part of the code,
  # thus an alias in the file of the caller does not change it.
  defp name!(item, all, option) do
    name =
      case item do
        {:__aliases__, _meta, [:Web | parts]} -> Module.concat([Web | parts])
        {:__aliases__, _meta, parts} -> Module.concat([Web | parts])
        other -> other
      end

    if name in all do
      name
    else
      raise ArgumentError,
            "The option #{inspect(option)} of `use Web` has a name that `use Web` does not " <>
              "give: #{Macro.to_string(item)}"
    end
  end
end

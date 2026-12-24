defmodule StarlightBot.DantePlanner do
  import Bitwise

  @site "https://dante-planner.com"
  @user_agent ~c"starlight-bot data importer"
  @request_delay 150
  @fnv_prime 16_777_619
  @mask 0xFFFFFFFF

  def entry_js do
    html = get!("/ego-gift")

    case Regex.run(~r/<script[^>]+type="module"[^>]+src="(\/a\/[^"]+\.js)"/, html) do
      [_, path] -> get!(path)
      nil -> raise_shape("entry script")
    end
  end

  def spec(entry, export) do
    list_js = list_js(entry, export)
    [_, spec_chunk] = Regex.run(~r/specImport:\(\)=>\w+\(\(\)=>import\(`\.\/([^`]+\.js)`\)/, list_js) || raise_shape("#{export} spec chunk")
    parse_json_module(get!("/a/#{spec_chunk}"))
  end

  def english_names(entry, export, i18n_file) do
    list_js = list_js(entry, export)
    pattern = Regex.compile!("i18n/EN/#{Regex.escape(i18n_file)}\":\\(\\)=>\\w+\\(\\(\\)=>import\\(`\\./([^`]+\\.js)`\\)")

    chunk =
      case Regex.run(pattern, list_js) do
        [_, chunk] ->
          chunk

        nil ->
          ~r/from"\.\/([^"]+\.js)"/
          |> Regex.scan(list_js)
          |> Enum.find_value(fn [_, dependency] ->
            case Regex.run(pattern, get!("/a/#{dependency}")) do
              [_, chunk] -> chunk
              nil -> nil
            end
          end) || raise_shape("EN #{i18n_file}")
      end

    parse_json_module(get!("/a/#{chunk}"))
  end

  def detail_js(entry, export), do: get!("/a/#{list_chunk(entry, export)}")

  def detail(detail_js, folder, id, opts \\ []) do
    prefix = if Keyword.get(opts, :i18n, false), do: "static/i18n/EN/", else: "static/data/"
    pattern = Regex.compile!("#{Regex.escape("#{prefix}#{folder}/#{id}.json")}\":\\(\\)=>\\w+\\(\\(\\)=>import\\(`\\./([^`]+\\.js)`\\)")

    case Regex.run(pattern, detail_js) do
      [_, chunk] -> parse_json_module(get!("/a/#{chunk}"))
      nil -> nil
    end
  end

  def asset_path(kind, id) do
    {map, salts} = asset_map()
    key = salts |> Map.fetch!(kind) |> fnv1a(to_string(id)) |> fnv1a(".webp")
    hex = key |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(8, "0")

    case map do
      %{^hex => relative} -> "/" <> relative
      _ -> nil
    end
  end

  def download_asset(kind, id) do
    case asset_path(kind, id) do
      nil -> {:error, :unknown_asset}
      path -> {:ok, fetch_bytes!(path)}
    end
  end

  def parse_json_module(js) do
    case Regex.run(~r/JSON\.parse\(`(.*)`\)/s, js) do
      [_, payload] -> payload |> String.replace(~r/\\([\\`$])/, "\\1") |> Jason.decode!()
      nil -> raise_shape("JSON payload")
    end
  end

  defp list_chunk(entry, export) do
    pattern = Regex.compile!("import\\(`\\./([^`]+\\.js)`\\)\\.then\\(\\w+=>\\w+\\.\\w+\\)\\.then\\(\\w+=>\\w+\\.#{export}")
    [_, chunk] = Regex.run(pattern, entry) || raise_shape(export)
    chunk
  end

  defp list_js(entry, export), do: get!("/a/#{list_chunk(entry, export)}")

  defp asset_map do
    case Process.get({__MODULE__, :asset_map}) do
      nil ->
        built = build_asset_map()
        Process.put({__MODULE__, :asset_map}, built)
        built

      built ->
        built
    end
  end

  defp build_asset_map do
    chunk =
      ~r/<link rel="modulepreload"[^>]+href="(\/a\/[^"]+\.js)"/
      |> Regex.scan(get!("/"))
      |> Enum.map(fn [_, path] -> get!(path) end)
      |> Enum.find(&String.contains?(&1, "egoGiftIcon")) || raise_shape("asset map")

    map =
      ~r/"?([0-9a-f]{8})"?:`(a\/[0-9a-f]+\.webp)`/
      |> Regex.scan(chunk)
      |> Map.new(fn [_, hash, path] -> {hash, path} end)

    salts =
      for kind <- ["egoGiftIcon", "themePackImage"], into: %{} do
        pattern = Regex.compile!("#{kind}:\\w+=>\\w+\\(\\w+\\(\\w+\\((0x[0-9a-fA-F]+|\\d+),")
        [_, raw] = Regex.run(pattern, chunk) || raise_shape("#{kind} salt")
        {kind, parse_number(raw)}
      end

    {map, salts}
  end

  defp parse_number("0x" <> hex), do: String.to_integer(hex, 16)
  defp parse_number(decimal), do: String.to_integer(decimal)

  defp fnv1a(seed, string) do
    string
    |> :binary.bin_to_list()
    |> Enum.reduce(seed, fn byte, acc -> bxor(acc, byte) * @fnv_prime &&& @mask end)
  end

  defp get!(path) do
    case Process.get({__MODULE__, :cache, path}) do
      nil ->
        body = fetch_bytes!(path)
        Process.put({__MODULE__, :cache, path}, body)
        body

      body ->
        body
    end
  end

  defp fetch_bytes!(path) do
    Application.ensure_all_started(:inets)
    Application.ensure_all_started(:ssl)
    Process.sleep(@request_delay)

    url = String.to_charlist(@site <> path)
    request = {url, [{~c"user-agent", @user_agent}]}

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(:get, request, [ssl: ssl, timeout: 30_000], body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> body
      other -> raise "GET #{@site}#{path} failed: #{inspect(other)}"
    end
  end

  defp raise_shape(what), do: raise("dante-planner site layout changed: could not find #{what}")
end

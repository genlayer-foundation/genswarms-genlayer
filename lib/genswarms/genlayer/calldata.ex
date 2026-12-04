defmodule Genswarms.GenLayer.Calldata do
  @moduledoc """
  The GenVM calldata format: how arguments to an intelligent contract and the values it
  returns are serialized. Byte-compatible with `genlayer-js` `abi.calldata`
  (checked against vectors generated with genlayer-js 2.2.0, see `test/vectors/`).

  Every value starts with a ULEB128 number whose low 3 bits are a type tag:

  | tag | type | rest of the number |
  |---|---|---|
  | 0 | special: `0` null, `8` false, `16` true, `24` address (20 raw bytes follow) | — |
  | 1 | non-negative int | the value |
  | 2 | negative int | `-value - 1` |
  | 3 | bytes | length, then the bytes |
  | 4 | string | UTF-8 length, then the bytes |
  | 5 | array | element count, then the elements |
  | 6 | map | entry count, then `ULEB(key length) key value` per entry, keys sorted by code point |

  ## Elixir mapping

  | Elixir (encode) | GenVM | Elixir (decode) |
  |---|---|---|
  | `nil`, `true`, `false` | special | same |
  | integer | int (any size) | integer |
  | binary | **string** | binary |
  | `{:bytes, binary}` | bytes | `{:bytes, binary}` |
  | `%Calldata.Address{}` / `address/1` | address | `%Calldata.Address{}` |
  | list | array | list |
  | map with string or atom keys | map | map with string keys |

  Plain binaries are strings because method arguments are almost always text; wrap raw
  bytes in `{:bytes, _}`. Floats are rejected (GenVM calldata has none).
  """

  import Bitwise

  defmodule Address do
    @moduledoc "A GenVM address value (20 raw bytes)."
    @enforce_keys [:bytes]
    defstruct [:bytes]

    @type t :: %__MODULE__{bytes: <<_::160>>}
  end

  @type value ::
          nil
          | boolean()
          | integer()
          | binary()
          | {:bytes, binary()}
          | Address.t()
          | [value()]
          | %{optional(String.t() | atom()) => value()}

  @tag_pint 1
  @tag_nint 2
  @tag_bytes 3
  @tag_str 4
  @tag_arr 5
  @tag_map 6

  @special_null 0
  @special_false 8
  @special_true 16
  @special_addr 24

  @doc "Address value from `0x…` hex or 20 raw bytes."
  def address(<<_::binary-size(20)>> = bytes), do: %Address{bytes: bytes}

  def address("0x" <> hex) when byte_size(hex) == 40,
    do: %Address{bytes: Base.decode16!(hex, case: :mixed)}

  @doc "Encode a value. Raises `ArgumentError` on floats, unknown terms, duplicate keys."
  @spec encode(value()) :: binary()
  def encode(value), do: value |> enc() |> IO.iodata_to_binary()

  defp enc(nil), do: [@special_null]
  defp enc(true), do: [@special_true]
  defp enc(false), do: [@special_false]
  defp enc(n) when is_integer(n) and n >= 0, do: typed(n, @tag_pint)
  defp enc(n) when is_integer(n), do: typed(-n - 1, @tag_nint)
  defp enc(%Address{bytes: <<_::binary-size(20)>> = b}), do: [@special_addr, b]
  defp enc({:bytes, b}) when is_binary(b), do: [typed(byte_size(b), @tag_bytes), b]
  defp enc(s) when is_binary(s), do: [typed(byte_size(s), @tag_str), s]
  defp enc(list) when is_list(list), do: [typed(length(list), @tag_arr) | Enum.map(list, &enc/1)]

  defp enc(map) when is_map(map) and not is_struct(map) do
    entries =
      map
      |> Enum.map(fn {k, v} -> {key_string(k), v} end)
      |> Enum.sort_by(fn {k, _} -> String.to_charlist(k) end)

    keys = Enum.map(entries, &elem(&1, 0))

    if length(Enum.uniq(keys)) != length(keys),
      do: raise(ArgumentError, "duplicate calldata map key")

    [
      typed(length(entries), @tag_map)
      | Enum.map(entries, fn {k, v} -> [uleb(byte_size(k)), k, enc(v)] end)
    ]
  end

  defp enc(f) when is_float(f), do: raise(ArgumentError, "floats are not supported in calldata")
  defp enc(other), do: raise(ArgumentError, "unsupported calldata value: #{inspect(other)}")

  defp key_string(k) when is_binary(k), do: k
  defp key_string(k) when is_atom(k), do: Atom.to_string(k)

  defp key_string(k),
    do: raise(ArgumentError, "calldata map keys must be strings, got #{inspect(k)}")

  defp typed(n, tag), do: uleb(n <<< 3 ||| tag)

  @doc "Unsigned LEB128."
  def uleb(0), do: <<0>>

  def uleb(n) when is_integer(n) and n > 0, do: uleb(n, [])

  defp uleb(n, acc) when n < 0x80, do: IO.iodata_to_binary(Enum.reverse([n | acc]))
  defp uleb(n, acc), do: uleb(n >>> 7, [(n &&& 0x7F) ||| 0x80 | acc])

  @doc "Decode a complete value. `{:ok, value}` | `{:error, reason}` (trailing bytes are an error)."
  @spec decode(binary()) :: {:ok, value()} | {:error, term()}
  def decode(bin) when is_binary(bin) do
    case dec(bin) do
      {value, ""} -> {:ok, value}
      {_value, _rest} -> {:error, :trailing_bytes}
    end
  rescue
    e -> {:error, {:malformed, Exception.message(e)}}
  catch
    :throw, reason -> {:error, reason}
  end

  @doc "Like `decode/1` but raises."
  def decode!(bin) do
    case decode(bin) do
      {:ok, v} -> v
      {:error, reason} -> raise ArgumentError, "invalid calldata: #{inspect(reason)}"
    end
  end

  defp dec(bin) do
    {n, rest} = read_uleb(bin)

    case n do
      @special_null ->
        {nil, rest}

      @special_true ->
        {true, rest}

      @special_false ->
        {false, rest}

      @special_addr ->
        <<b::binary-size(20), rest::binary>> = rest
        {%Address{bytes: b}, rest}

      _ ->
        len = n >>> 3

        case n &&& 7 do
          @tag_pint ->
            {len, rest}

          @tag_nint ->
            {-len - 1, rest}

          @tag_bytes ->
            <<b::binary-size(^len), rest::binary>> = rest
            {{:bytes, b}, rest}

          @tag_str ->
            <<s::binary-size(^len), rest::binary>> = rest
            {s, rest}

          @tag_arr ->
            {items, rest} = dec_many(rest, len, [])
            {items, rest}

          @tag_map ->
            dec_map(rest, len, %{})

          tag ->
            throw({:unknown_type, tag})
        end
    end
  end

  defp dec_many(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp dec_many(bin, n, acc) do
    {v, rest} = dec(bin)
    dec_many(rest, n - 1, [v | acc])
  end

  defp dec_map(rest, 0, acc), do: {acc, rest}

  defp dec_map(bin, n, acc) do
    {klen, rest} = read_uleb(bin)
    <<k::binary-size(^klen), rest::binary>> = rest
    {v, rest} = dec(rest)
    dec_map(rest, n - 1, Map.put(acc, k, v))
  end

  defp read_uleb(bin), do: read_uleb(bin, 0, 0)

  defp read_uleb(<<byte, rest::binary>>, shift, acc) do
    acc = acc ||| (byte &&& 0x7F) <<< shift
    if byte >= 0x80, do: read_uleb(rest, shift + 7, acc), else: {acc, rest}
  end

  defp read_uleb(<<>>, _shift, _acc), do: throw(:truncated)

  @doc """
  The call object genlayer-js builds (`makeCalldataObject`): `""` → method (when
  given), `"args"` only when non-empty, `"kwargs"` only when non-empty.
  """
  def call_object(method, args \\ [], kwargs \\ nil) do
    %{}
    |> then(fn m ->
      if is_binary(method) and method != "", do: Map.put(m, "", method), else: m
    end)
    |> then(fn m -> if args != [] and args != nil, do: Map.put(m, "args", args), else: m end)
    |> then(fn m ->
      if is_map(kwargs) and map_size(kwargs) > 0, do: Map.put(m, "kwargs", kwargs), else: m
    end)
  end
end

defmodule Bento.MetainfoError do
  defexception [:message]
end

defmodule Bento.Metainfo do
  @moduledoc """
  A batteries-included metainfo decoder.

  You probably want to use `Bento.torrent/1` instead of this module directly.

  Unknown keys are ignored, except nonstandard "name.utf-8" and
  "path.utf-8", which are decoded but not checked: they can have any type.

  `Bento.torrent/1` and `info/1` check that the info dictionary follows
  BEP-3, except that names can have any encoding, and that symlinks need no
  `length` and padding files no `path` (BEP-47). The `announce` key can be
  missing, as in trackerless torrents (BEP-5).
  """

  defmodule SingleFile do
    @moduledoc """
    A struct representing a single-file torrent metainfo file.
    """

    defstruct length: nil,
              md5sum: nil,
              "piece length": nil,
              pieces: nil,
              private: 0,
              name: nil,
              "name.utf-8": nil

    @type t :: %__MODULE__{
            "piece length": integer(),
            pieces: String.t(),
            private: integer(),
            name: String.t(),
            "name.utf-8": String.t() | nil,
            length: integer(),
            md5sum: String.t() | nil
          }
  end

  defmodule MultiFile do
    @moduledoc """
    A struct representing a multi-file torrent metainfo file.

    The `files` include symlinks and padding files (BEP-47), but not the
    `attr` that marks them. A symlink has no content, whatever its `length`,
    which can be `nil`. The `path` of a padding file can be `[]`. Such files
    need not be written.
    """

    defstruct files: [%{path: [], length: nil, "path.utf-8": nil}],
              "piece length": nil,
              pieces: nil,
              private: 0,
              name: nil,
              "name.utf-8": nil

    @type t :: %__MODULE__{
            files: [
              %{
                path: [String.t()],
                length: integer() | nil,
                "path.utf-8": [String.t()] | nil
              }
            ],
            "piece length": integer(),
            pieces: String.t(),
            private: integer(),
            name: String.t(),
            "name.utf-8": String.t() | nil
          }
  end

  defmodule Torrent do
    @moduledoc """
    A struct representing a torrent metainfo file.

    Fields that the file does not have are `nil`. In `info`, a missing
    `private` is `0`, and the missing `path` of a file is `[]`.

    `Bento.torrent/1` converts the `creation date` to a `DateTime`. It stays
    an integer if it is out of range for one.

    This struct is for reading. Encoding it usually gives another info-hash,
    because the keys that Bento does not know are gone and a missing
    `private` becomes `0`. A `DateTime` cannot be encoded at all. To edit a
    torrent file, use `Bento.decode/2` without `:as`, which keeps everything.
    """

    alias Bento.Metainfo.{SingleFile, MultiFile}

    defstruct info: nil,
              announce: nil,
              "announce-list": nil,
              "creation date": nil,
              comment: nil,
              "created by": nil,
              encoding: nil

    @type t :: %__MODULE__{
            info: SingleFile.t() | MultiFile.t(),
            announce: String.t() | nil,
            "announce-list": [[String.t()]] | nil,
            "creation date": DateTime.t() | integer() | nil,
            comment: String.t() | nil,
            "created by": String.t() | nil,
            encoding: String.t() | nil
          }
  end

  alias Bento.Decoder
  alias Bento.OrderedDict

  # BEP-52: "Implementations must check this field first and indicate that
  # a torrent is of a newer version than they can handle".
  defguardp is_newer_version(version) when is_integer(version) and version > 2

  def info(%{info: %{"meta version" => version}}) when is_newer_version(version) do
    newer_version(version)
  end

  def info(torrent = %{info: %{"files" => _}}) do
    with :ok <- validate(torrent.info) do
      {:ok, Decoder.transform(torrent.info, as: %MultiFile{})}
    end
  end

  def info(torrent = %{info: %{"length" => _}}) do
    with :ok <- validate(torrent.info) do
      {:ok, Decoder.transform(torrent.info, as: %SingleFile{})}
    end
  end

  # BEP-52: v2 torrents have a file tree, and hybrids the v1 keys as well.
  def info(%{info: %{"meta version" => 2, "file tree" => %{}} = info})
      when not is_map_key(info, "pieces") do
    {:error, "v2-only torrents are not supported"}
  end

  def info(_) do
    {:error, "Invalid metainfo file: missing info.files or info.length"}
  end

  def info!(torrent) do
    case info(torrent) do
      {:ok, value} -> value
      {:error, msg} -> raise Bento.MetainfoError, message: msg
    end
  end

  # The rules of BEP-3, except the one that names are valid UTF-8: enough
  # torrents break it for "name.utf-8" to exist.
  defp validate(info) do
    with :ok <- validate_keys(info), {:ok, length} <- total_length(info) do
      # The last piece can be shorter than the others.
      piece_count = div(length + info["piece length"] - 1, info["piece length"])

      if byte_size(info["pieces"]) == 20 * piece_count,
        do: :ok,
        else: invalid("info.pieces must have a 20-byte hash for each piece")
    end
  end

  defp validate_keys(info) do
    piece_length = info["piece length"]

    cond do
      not is_binary(info["name"]) ->
        invalid("info.name must be a string")

      not (is_integer(piece_length) and piece_length > 0) ->
        invalid("info.\"piece length\" must be a positive integer")

      not is_binary(info["pieces"]) ->
        invalid("info.pieces must be a string")

      true ->
        :ok
    end
  end

  defp total_length(%{"files" => _, "length" => _}) do
    invalid("info must not have both files and length")
  end

  defp total_length(%{"files" => files}) do
    cond do
      not (is_list(files) and Enum.all?(files, &is_map/1)) ->
        invalid("info.files must be a list of dictionaries")

      not Enum.all?(files, &valid_length?/1) ->
        invalid("the length of a file must be a non-negative integer")

      not Enum.all?(files, &valid_path?/1) ->
        invalid("the path of a file must be a non-empty list of strings")

      true ->
        {:ok, Enum.sum(for file <- files, not attribute?(file, "l"), do: file["length"])}
    end
  end

  defp total_length(info) do
    if valid_length?(info),
      do: {:ok, info["length"]},
      else: invalid("info.length must be a non-negative integer")
  end

  # BEP-47: a symlink ("l") has no content and needs no length, and a
  # padding file ("p") needs no path.
  defp valid_length?(%{"length" => length}), do: is_integer(length) and length >= 0
  defp valid_length?(file), do: attribute?(file, "l")

  defp valid_path?(%{"path" => [_ | _] = path}), do: Enum.all?(path, &is_binary/1)
  defp valid_path?(%{"path" => _}), do: false
  defp valid_path?(file), do: attribute?(file, "p")

  defp attribute?(%{"attr" => attr}, flag) when is_binary(attr), do: String.contains?(attr, flag)
  defp attribute?(_file, _flag), do: false

  defp invalid(reason), do: {:error, "Invalid metainfo file: #{reason}"}

  @doc """
  Compute the v1 (SHA-1) info-hash of a torrent metainfo file.

  Takes the raw bencoded bytes of the file - not a decoded
  `Bento.Metainfo.Torrent` struct, which may have dropped unknown keys
  and would hash incorrectly. The hash is computed over the exact bytes
  of the info dictionary as they appear in the input (decoded with
  `dicts: :ordered` and re-encoded byte-for-byte), so it matches the
  hash other BitTorrent clients compute even for non-canonical files.

  Returns the hash as a raw 20-byte binary:

      iex> File.read!("test/_data/ubuntu-14.04.4-desktop-amd64.iso.torrent")
      ...> |> Bento.Metainfo.info_hash!()
      ...> |> Base.encode16(case: :lower)
      "33395da120c9a4758e896ded4dec5f2495c9973f"

  Returns an error for torrents with no v1 data (BEP-52 v2-only
  torrents have no `pieces` key); see `info_hash_v2/1` for those. A
  `meta version` newer than 2 is an error, too.
  """
  @spec info_hash(iodata()) :: {:ok, <<_::160>>} | failure
        when failure: {:error, Bento.SyntaxError.t() | String.t()}
  def info_hash(metainfo) do
    with {:ok, info} <- raw_info(metainfo) do
      case OrderedDict.fetch(info, "pieces") do
        {:ok, _} -> {:ok, :crypto.hash(:sha, Bento.encode!(info))}
        :error -> {:error, "Not a v1 torrent: the info dictionary has no pieces key"}
      end
    end
  end

  @doc """
  Like `info_hash/1`, but raises on error.
  """
  @spec info_hash!(iodata()) :: <<_::160>> | no_return()
  def info_hash!(metainfo), do: unwrap!(info_hash(metainfo))

  @doc """
  Compute the v2 (SHA-256) info-hash of a BEP-52 torrent metainfo file.

  Takes the raw bencoded bytes of the file, like `info_hash/1`, and
  returns the hash as a raw 32-byte binary. Returns an error unless the
  info dictionary declares `meta version` 2 (a v2 or hybrid torrent):
  for other inputs a SHA-256 of the info dictionary identifies nothing.
  """
  @spec info_hash_v2(iodata()) :: {:ok, <<_::256>>} | failure
        when failure: {:error, Bento.SyntaxError.t() | String.t()}
  def info_hash_v2(metainfo) do
    with {:ok, info} <- raw_info(metainfo) do
      case OrderedDict.fetch(info, "meta version") do
        {:ok, 2} -> {:ok, :crypto.hash(:sha256, Bento.encode!(info))}
        _ -> {:error, "Not a v2 torrent: the info dictionary has no meta version 2 key"}
      end
    end
  end

  @doc """
  Like `info_hash_v2/1`, but raises on error.
  """
  @spec info_hash_v2!(iodata()) :: <<_::256>> | no_return()
  def info_hash_v2!(metainfo), do: unwrap!(info_hash_v2(metainfo))

  defp raw_info(metainfo) do
    with {:ok, %OrderedDict{} = meta} <- decode_dict(metainfo) do
      case {Enum.count(meta, fn {key, _} -> key == "info" end), OrderedDict.fetch(meta, "info")} do
        {1, {:ok, %OrderedDict{} = info}} -> check_version(info)
        {1, {:ok, _other}} -> {:error, "Invalid metainfo file: info is not a dictionary"}
        {0, _} -> {:error, "Invalid metainfo file: missing info dictionary"}
        # Duplicate keys would make the hash ambiguous.
        {_, _} -> {:error, "Invalid metainfo file: duplicate info dictionary"}
      end
    end
  end

  # `Bento.Magnet.from_torrent/1` uses this as well.
  @doc false
  @spec check_version(OrderedDict.t()) ::
          {:ok, OrderedDict.t()} | {:error, String.t()}
  def check_version(info) do
    case OrderedDict.fetch(info, "meta version") do
      {:ok, version} when is_newer_version(version) -> newer_version(version)
      _ -> {:ok, info}
    end
  end

  # The message has to stay short even if the version has 1024 digits.
  defp newer_version(version) do
    version =
      case Integer.to_string(version) do
        <<digits::binary-size(32), _, _::binary>> -> digits <> "..."
        digits -> digits
      end

    {:error, "Unsupported metainfo file: meta version #{version}"}
  end

  defp decode_dict(metainfo) do
    case Bento.decode(metainfo, dicts: :ordered) do
      {:ok, %OrderedDict{} = meta} -> {:ok, meta}
      {:ok, _other} -> {:error, "Invalid metainfo file: not a dictionary"}
      {:error, error} -> {:error, error}
    end
  end

  defp unwrap!(result) do
    case result do
      {:ok, value} -> value
      {:error, %Bento.SyntaxError{} = error} -> raise error
      {:error, msg} -> raise Bento.MetainfoError, message: msg
    end
  end
end

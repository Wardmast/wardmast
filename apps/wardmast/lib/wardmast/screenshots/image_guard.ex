defmodule Wardmast.Screenshots.ImageGuard do
  @moduledoc """
  The host-side egress check for one captured image (design
  `docs/design/ui-screenshot-capture.md` §9.6 and §10), run before the image is hosted on a forge
  or attached to a ticket.

  `check/2` takes the bytes read from the capture's output directory and either returns the bytes
  to publish or says why they must not be:

    1. **magic number**: the type comes from the bytes (`Wardmast.Attachments.Image`), never from
       a file name; only `png`, `webp` and `jpg` pass (no SVG, HTML or GIF);
    2. **dimensions**: at most `max_width` x `max_height` pixels (3840 x 8000 by default);
    3. **metadata-dropping re-encode**: the container is rewritten keeping only what is needed to
       draw the pixels. PNG keeps `IHDR`, `PLTE`, `tRNS`, `IDAT`, `IEND`; JPEG drops every
       `APPn` segment (EXIF, XMP, IPTC, ICC) except Adobe's colour-transform `APP14`, and
       `COM`; WebP drops `EXIF`, `XMP ` and `ICCP` and clears their `VP8X` flags. Bytes after
       the end of the image are dropped too. The compressed pixel data is carried over
       untouched (there is no codec here), so this removes embedded metadata and trailing
       payloads but is not a lossy "ladder" (over-limit images are refused, not shrunk);
    4. **size**: the *re-encoded* bytes must fit `max_image_bytes` (2 MiB by default).

  The re-encoded image is sniffed again and must report the same type and dimensions, so a
  rewrite that damaged the image is refused rather than published.

  Errors are `{:error, {kind, message}}` with `kind` one of `:unsupported_type`, `:corrupt`,
  `:dimensions`, `:too_large`.
  """

  alias Wardmast.Attachments
  alias Wardmast.Attachments.Image

  @png_magic <<137, 80, 78, 71, 13, 10, 26, 10>>
  @png_keep ~w(IHDR PLTE tRNS IDAT IEND)

  @type limits :: %{
          optional(:max_image_bytes) => pos_integer(),
          optional(:max_width) => pos_integer(),
          optional(:max_height) => pos_integer()
        }
  @type checked :: %{
          data: binary(),
          type: String.t(),
          ext: String.t(),
          width: pos_integer(),
          height: pos_integer(),
          reencoded?: boolean()
        }
  @type reason :: {:unsupported_type | :corrupt | :dimensions | :too_large, String.t()}

  @doc "Check and re-encode `data`. See the moduledoc."
  @spec check(binary(), limits()) :: {:ok, checked()} | {:error, reason()}
  def check(data, limits \\ %{}) when is_binary(data) do
    %{max_image_bytes: max_bytes, max_width: max_w, max_height: max_h} =
      Map.merge(
        Map.take(Attachments.limits(), [:max_image_bytes, :max_width, :max_height]),
        limits
      )

    with {:ok, info} <- sniff(data),
         :ok <- dimensions(info, max_w, max_h),
         {:ok, clean} <- rewrite(info, data),
         :ok <- same_image(info, clean),
         :ok <- size(clean, max_bytes) do
      {:ok, Map.merge(info, %{data: clean, reencoded?: true})}
    end
  end

  defp sniff(data) do
    case Image.inspect_binary(data) do
      {:ok, info} -> {:ok, info}
      {:error, :unsupported_type} -> {:error, {:unsupported_type, "not a png, webp or jpg image"}}
      {:error, :corrupt} -> {:error, {:corrupt, "the image header is truncated or corrupt"}}
    end
  end

  defp dimensions(%{width: w, height: h}, max_w, max_h) when w > max_w or h > max_h,
    do: {:error, {:dimensions, "image is #{w}x#{h}px; the limit is #{max_w}x#{max_h}px"}}

  defp dimensions(_info, _w, _h), do: :ok

  defp size(clean, max) when byte_size(clean) > max,
    do: {:error, {:too_large, "image is #{byte_size(clean)} bytes; the limit is #{max}"}}

  defp size(_clean, _max), do: :ok

  defp same_image(info, clean) do
    case Image.inspect_binary(clean) do
      {:ok, %{type: t, width: w, height: h}}
      when t == info.type and w == info.width and h == info.height ->
        :ok

      _ ->
        {:error, {:corrupt, "the image did not survive the metadata-dropping re-encode"}}
    end
  end

  defp rewrite(%{type: "image/png"}, data), do: rewrite_png(data)
  defp rewrite(%{type: "image/jpeg"}, data), do: rewrite_jpeg(data)
  defp rewrite(%{type: "image/webp"}, data), do: rewrite_webp(data)

  # ── PNG ──────────────────────────────────────────────────────────────────

  defp rewrite_png(<<@png_magic, rest::binary>>) do
    case png_chunks(rest, []) do
      {:ok, chunks} ->
        types = Enum.map(chunks, &elem(&1, 0))

        if hd(types) == "IHDR" and "IDAT" in types,
          do: {:ok, IO.iodata_to_binary([@png_magic | Enum.map(chunks, &elem(&1, 1))])},
          else: {:error, {:corrupt, "the png has no header or no pixel data"}}

      :error ->
        {:error, {:corrupt, "the png ended before its IEND chunk"}}
    end
  end

  # Chunks are copied byte for byte (length, type, data, CRC); the walk stops at IEND.
  defp png_chunks(
         <<len::32, type::binary-size(4), data::binary-size(len), crc::binary-size(4),
           rest::binary>>,
         acc
       ) do
    acc =
      if type in @png_keep,
        do: [{type, <<len::32, type::binary, data::binary, crc::binary>>} | acc],
        else: acc

    if type == "IEND", do: {:ok, Enum.reverse(acc)}, else: png_chunks(rest, acc)
  end

  defp png_chunks(_rest, _acc), do: :error

  # ── JPEG ─────────────────────────────────────────────────────────────────

  defp rewrite_jpeg(<<0xFF, 0xD8, rest::binary>>) do
    case jpeg_segments(rest, [<<0xFF, 0xD8>>]) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      :error -> {:error, {:corrupt, "the jpeg ended before its scan data"}}
    end
  end

  # Fill bytes between segments.
  defp jpeg_segments(<<0xFF, 0xFF, rest::binary>>, acc),
    do: jpeg_segments(<<0xFF, rest::binary>>, acc)

  # Start of scan: the entropy-coded data (and any later segments, e.g. restart markers and a
  # second scan) is copied as is up to and including EOI; whatever follows EOI is dropped.
  defp jpeg_segments(<<0xFF, 0xDA, len::16, rest::binary>> = seg, acc) when len >= 2 do
    header_len = len - 2

    case rest do
      <<_header::binary-size(^header_len), scan::binary>> ->
        header = binary_part(seg, 0, 4 + header_len)
        {:ok, Enum.reverse([cut_after_eoi(scan), header | acc])}

      _ ->
        :error
    end
  end

  defp jpeg_segments(<<0xFF, marker, len::16, rest::binary>> = seg, acc)
       when len >= 2 and marker != 0 do
    body_len = len - 2

    case rest do
      <<_body::binary-size(^body_len), next::binary>> ->
        whole = binary_part(seg, 0, 4 + body_len)
        jpeg_segments(next, if(keep_jpeg_segment?(marker), do: [whole | acc], else: acc))

      _ ->
        :error
    end
  end

  defp jpeg_segments(_rest, _acc), do: :error

  # Everything structural (DQT, DHT, SOFn, DRI, ...) stays; APP0..APP15 and COM go, bar Adobe's
  # APP14, which only tells the decoder the colour transform.
  defp keep_jpeg_segment?(0xEE), do: true
  defp keep_jpeg_segment?(marker) when marker in 0xE0..0xEF, do: false
  defp keep_jpeg_segment?(0xFE), do: false
  defp keep_jpeg_segment?(_marker), do: true

  defp cut_after_eoi(scan) do
    case :binary.match(scan, <<0xFF, 0xD9>>) do
      {pos, 2} -> binary_part(scan, 0, pos + 2)
      :nomatch -> scan
    end
  end

  # ── WebP ─────────────────────────────────────────────────────────────────

  @webp_drop ["EXIF", "XMP ", "ICCP"]

  defp rewrite_webp(<<"RIFF", size::little-32, "WEBP", rest::binary>>) do
    declared = max(size - 4, 0)
    body = binary_part(rest, 0, min(declared, byte_size(rest)))

    case webp_chunks(body, []) do
      {:ok, []} ->
        {:error, {:corrupt, "the webp has no chunks"}}

      {:ok, chunks} ->
        out = IO.iodata_to_binary(["WEBP" | chunks])
        {:ok, "RIFF" <> <<byte_size(out)::little-32>> <> out}

      :error ->
        {:error, {:corrupt, "the webp chunks are truncated"}}
    end
  end

  defp webp_chunks(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp webp_chunks(<<id::binary-size(4), len::little-32, rest::binary>>, acc) do
    pad = rem(len, 2)

    case rest do
      <<data::binary-size(^len), _pad::binary-size(^pad), next::binary>> ->
        webp_chunks(next, webp_keep(id, data, acc))

      _ ->
        :error
    end
  end

  defp webp_chunks(_rest, _acc), do: :error

  defp webp_keep(id, _data, acc) when id in @webp_drop, do: acc

  # VP8X flags: ICC (0x20), alpha (0x10), EXIF (0x08), XMP (0x04), animation (0x02).
  defp webp_keep("VP8X", <<flags, tail::binary>>, acc),
    do: [riff_chunk("VP8X", <<Bitwise.band(flags, 0x13), tail::binary>>) | acc]

  defp webp_keep(id, data, acc), do: [riff_chunk(id, data) | acc]

  defp riff_chunk(id, data) do
    pad = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
    id <> <<byte_size(data)::little-32>> <> data <> pad
  end
end

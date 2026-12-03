defmodule Wardmast.Screenshots.ImageGuardTest do
  use ExUnit.Case, async: true

  alias Wardmast.AttachmentFixture, as: Fixture
  alias Wardmast.Screenshots.ImageGuard

  @limits %{max_image_bytes: 2_097_152, max_width: 3840, max_height: 8000}

  defp chunk(type, data), do: <<byte_size(data)::32, type::binary, data::binary, 0::32>>

  # A png with a real IDAT chunk of `idat_bytes` (the fixture's has none).
  defp png(w, h, idat_bytes \\ 4) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      chunk("IDAT", :binary.copy(<<7>>, idat_bytes)) <> chunk("IEND", <<>>)
  end

  defp png_with_metadata do
    magic = <<137, 80, 78, 71, 13, 10, 26, 10>>

    magic <>
      chunk("IHDR", <<4::32, 3::32, 8, 6, 0, 0, 0>>) <>
      chunk("tEXt", "Author\0jane@corp.example") <>
      chunk("eXIf", "GPS-secret") <>
      chunk("iTXt", "XML:com.adobe.xmp\0secret") <>
      chunk("IDAT", <<1, 2, 3, 4>>) <>
      chunk("IEND", <<>>)
  end

  test "a png is re-encoded without its metadata chunks and keeps its pixels' chunks" do
    assert {:ok, out} = ImageGuard.check(png_with_metadata(), @limits)

    assert out.type == "image/png"
    assert out.ext == "png"
    assert {out.width, out.height} == {4, 3}
    refute out.data =~ "tEXt"
    refute out.data =~ "eXIf"
    refute out.data =~ "iTXt"
    refute out.data =~ "jane@corp.example"
    assert out.data =~ "IDAT"
    assert out.data =~ <<1, 2, 3, 4>>
    assert out.reencoded?
  end

  test "bytes after IEND are dropped" do
    assert {:ok, out} = ImageGuard.check(png_with_metadata() <> "TRAILING-SECRET", @limits)
    refute out.data =~ "TRAILING-SECRET"
  end

  test "a jpeg loses its EXIF/COM segments but keeps its frame and scan" do
    exif = <<0xFF, 0xE1, 12::16, "Exif\0\0GPS!">>
    com = <<0xFF, 0xFE, 8::16, "secret">>

    sos = <<0xFF, 0xDA, 8::16, 1, 1, 0, 0, 63, 0>>
    <<soi::binary-size(2), rest::binary>> = Fixture.jpeg(8, 6)
    <<frame::binary-size(19), eoi::binary-size(2)>> = binary_part(rest, 0, byte_size(rest))
    jpeg = soi <> exif <> com <> frame <> sos <> "ENTROPY" <> eoi <> "TRAILING-SECRET"

    assert {:ok, out} = ImageGuard.check(jpeg, @limits)
    assert out.data =~ "ENTROPY"
    refute out.data =~ "TRAILING-SECRET"
    assert out.type == "image/jpeg"
    assert {out.width, out.height} == {8, 6}
    refute out.data =~ "Exif"
    refute out.data =~ "secret"
    assert out.reencoded?
  end

  test "a webp loses its EXIF and XMP chunks" do
    vp8 = <<0, 0, 0, 0x9D, 0x01, 0x2A, 4::little-16, 3::little-16>>

    riff_chunk = fn id, data ->
      pad = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
      id <> <<byte_size(data)::little-32>> <> data <> pad
    end

    vp8x = riff_chunk.("VP8X", <<0x0C, 0, 0, 0, 3::little-24, 2::little-24>>)

    body =
      "WEBP" <>
        vp8x <>
        riff_chunk.("VP8 ", vp8) <>
        riff_chunk.("EXIF", "GPS-secret!") <> riff_chunk.("XMP ", "xmp-secret")

    webp = "RIFF" <> <<byte_size(body)::little-32>> <> body

    assert {:ok, out} = ImageGuard.check(webp, @limits)
    assert out.type == "image/webp"
    refute out.data =~ "GPS-secret"
    refute out.data =~ "xmp-secret"
    <<"RIFF", size::little-32, rest::binary>> = out.data
    assert size == byte_size(rest)
    assert {:ok, %{width: 4, height: 3}} = Wardmast.Attachments.Image.inspect_binary(out.data)
  end

  test "magic number: html, svg and gif are refused whatever the name" do
    for bad <- [
          "<html><script>1</script>",
          "<svg xmlns='http://www.w3.org/2000/svg'/>",
          Fixture.gif()
        ] do
      assert {:error, {:unsupported_type, _}} = ImageGuard.check(bad, @limits)
    end
  end

  test "a truncated header is refused as corrupt" do
    assert {:error, {:corrupt, _}} =
             ImageGuard.check(<<137, 80, 78, 71, 13, 10, 26, 10, 0, 0>>, @limits)
  end

  test "a png with no IEND or no IDAT is corrupt, not passed through" do
    magic = <<137, 80, 78, 71, 13, 10, 26, 10>>
    ihdr = chunk("IHDR", <<4::32, 3::32, 8, 6, 0, 0, 0>>)

    assert {:error, {:corrupt, _}} =
             ImageGuard.check(magic <> ihdr <> chunk("IDAT", "x"), @limits)

    assert {:error, {:corrupt, _}} = ImageGuard.check(magic <> ihdr <> chunk("IEND", ""), @limits)
  end

  test "dimension limits are enforced" do
    assert {:error, {:dimensions, _}} = ImageGuard.check(png(3841, 10), @limits)
    assert {:error, {:dimensions, _}} = ImageGuard.check(png(10, 8001), @limits)
    assert {:ok, _} = ImageGuard.check(png(3840, 8000), @limits)
  end

  test "the per-image size limit is enforced on the bytes" do
    assert {:error, {:too_large, _}} =
             ImageGuard.check(png(4, 3, 1_001), %{@limits | max_image_bytes: 1_000})
  end

  test "the output is what is sized: padding after IEND does not count against the limit" do
    padded = png(4, 3, 100) <> :binary.copy(<<0>>, 5_000)
    assert {:ok, out} = ImageGuard.check(padded, %{@limits | max_image_bytes: 1_000})
    assert byte_size(out.data) < 1_000
  end
end

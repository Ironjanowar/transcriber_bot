defmodule TranscriptorBot.GuestFormattingTest do
  use ExUnit.Case, async: true

  alias TranscriptorBot.Formatting

  # Guest Mode contract for the single editable placeholder:
  # `Formatting.render_guest(text)` returns `:empty` or `{:ok, html}` with one
  # Telegram-safe HTML message using the existing expandable blockquote style.
  # If the transcript does not fit in Telegram's 4096-byte message limit it is
  # truncated safely (no split UTF-8 or HTML entity), never summarized, and the
  # output ends with the explicit Spanish notice followed by `</blockquote>`:
  #   "Transcripción incompleta: el texto es demasiado largo para mostrarse completo."

  @notice "Transcripción incompleta: el texto es demasiado largo para mostrarse completo."

  test "nil and blank transcripts render as empty" do
    assert :empty = Formatting.render_guest(nil)
    assert :empty = Formatting.render_guest("   \n\t ")
  end

  test "short transcript renders as a single escaped expandable blockquote" do
    assert {:ok, html} = Formatting.render_guest("Hola mundo.")

    assert html == "<blockquote expandable>Hola mundo.</blockquote>"
    assert byte_size(html) <= Formatting.telegram_limit()

    assert {:ok, escaped} = Formatting.render_guest("1 < 2 & 3 > 2")
    assert escaped == "<blockquote expandable>1 &lt; 2 &amp; 3 &gt; 2</blockquote>"
  end

  test "long transcript is truncated in one message with the Spanish incomplete notice" do
    sentences =
      for index <- 0..399 do
        "Frase #{String.pad_leading(Integer.to_string(index), 3, "0")} con contenido distinto."
      end

    transcript = Enum.join(sentences, " ")

    assert {:ok, html} = Formatting.render_guest(transcript)

    assert byte_size(html) <= Formatting.telegram_limit()
    assert String.valid?(html)
    assert String.starts_with?(html, "<blockquote expandable>")
    assert String.ends_with?(html, @notice <> "</blockquote>")

    # Preserve the verbatim beginning instead of replacing it with a summary.
    assert html =~ String.slice(transcript, 0, 1_500)
    assert html =~ "Frase 000 con contenido distinto."
    assert html =~ "Frase 050 con contenido distinto."

    # The overflow tail is genuinely omitted from the single-message output.
    refute html =~ "Frase 399 con contenido distinto."

    # Exactly one message wrapper.
    assert length(String.split(html, "<blockquote expandable>")) == 2
  end

  test "truncation escapes special characters and never splits an HTML entity or grapheme" do
    transcript = String.duplicate("A&<>😀 ", 1_500)

    assert {:ok, html} = Formatting.render_guest(transcript)

    assert byte_size(html) <= Formatting.telegram_limit()
    assert String.valid?(html)
    assert String.ends_with?(html, @notice <> "</blockquote>")
    assert html =~ "Transcripción incompleta"
    assert html =~ "&amp;&lt;&gt;"
    refute html =~ "�"
    refute Regex.match?(~r/&(?!amp;|lt;|gt;)/, html)
  end
end

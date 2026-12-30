defmodule Hub.Slack.Format do
  @moduledoc false

  def post(key, content, mode \\ "enabled") do
    {preview, blocks} = render(content, mode)
    {preview, Enum.with_index(blocks, &Map.put(&1, "block_id", "hub:#{key}:#{&2}"))}
  end

  def plain_caption({:question, label, deadline}), do: "Question #{label} · Due #{utc(deadline)}"
  def plain_caption(text) when is_binary(text), do: text

  defp utc(deadline), do: Calendar.strftime(deadline, "%Y-%m-%d %H:%M UTC")

  # Threads generates the label from a turn count and reads the deadline
  # from the ledger. Never interpret a free-text caption as mrkdwn.
  defp caption_element({:question, label, deadline}) do
    date = "<!date^#{DateTime.to_unix(deadline)}^{date_short_pretty} at {time}|#{utc(deadline)}>"
    markup("Question #{label} · Due #{date}")
  end

  defp caption_element(text), do: plain(text)

  defp render({:agent, caption, body}, "refused") do
    text = plain_caption(caption)
    {preview, blocks} = render(text <> "\n" <> body, "refused")
    if match?({:question, _, _}, caption), do: {text, blocks}, else: {preview, blocks}
  end

  defp render(text, "refused") when is_binary(text),
    do: {"Hub person thread", Enum.map(chunks(text), &section(plain(&1)))}

  # The caption and preview never contain the body. Only Hub writes context
  # blocks. Agent text cannot create a second caption or status line.
  defp render({:agent, caption, body}, "enabled") do
    {plain_caption(caption), [context([caption_element(caption)]) | agent(body)]}
  end

  defp render({:names, reason, names}, mode) do
    count = length(names)
    lead = if count == 1, do: "1 available name", else: "#{count} available names"

    refusal =
      case reason do
        "names" -> ""
        "unavailable" -> "Not sent. Choose a name with one online session. "
        _ -> "Not sent. "
      end

    # reachable/1 admits only Hub names (1–64 ASCII letters, digits, ._-).
    # 40 names fit in 2,599 characters (79 rich leaves). At most 14 groups
    # plus title and tip, below Slack's 50-block limit for messages.
    names = Enum.take(names, 560)
    extra = if count > 560, do: " (showing the first 560)", else: ""

    if mode == "refused" do
      rows = [refusal <> lead <> extra | names] ++ ["Start a thread with name: message."]
      blocks = for group <- Enum.chunk_every(rows, 40), do: section(plain(Enum.join(group, "\n")))
      {"Hub person thread", blocks}
    else
      rows =
        for group <- Enum.chunk_every(names, 40) do
          codes = Enum.map(group, &Map.put(leaf(&1), "style", %{"code" => true}))
          part("rich_text", [part("rich_text_section", Enum.intersperse(codes, leaf("\n")))])
        end

      title = section(markup(refusal <> "*#{lead}*" <> extra))
      tip = context([markup("Start a thread with `name: message`.")])
      {refusal <> lead <> extra <> ". Use name: message.", [title | rows] ++ [tip]}
    end
  end

  defp render(text, "enabled") when is_binary(text) do
    preview =
      if byte_size(text) <= 3000,
        do: "Hub: " <> text,
        else: "Hub: Check the thread for the current questions."

    {preview, [context(notice(text))]}
  end

  # Only closed history grows without bound. Keep recent labels, count older
  # outcomes and never omit waiting labels or a disconnected-history warning.
  # Summarize before hashing so a new closure still moves the reply cutoff.
  def thread_status(closed, instructions) do
    {older, recent} = Enum.split(closed, -100)

    summary =
      older
      |> Enum.frequencies_by(& &1.state)
      |> Enum.sort()
      |> Enum.map_join(fn {state, count} -> "#{count} earlier #{state}. " end)

    summary <> Enum.map_join(recent, &"#{&1.label}: #{&1.state}. ") <> instructions
  end

  def status(text, hash, mode) do
    if byte_size(text) > 28_000, do: throw({:stop, :thread_full})
    {preview, blocks} = render(text, mode)
    {preview, Enum.with_index(blocks, &Map.put(&1, "block_id", status_id(hash, &2)))}
  end

  def status_id(hash, 0), do: "status:" <> hash
  def status_id(hash, index), do: "status:#{hash}:#{index}"

  # Status hashes cover the original visible words, not Slack markup or
  # block IDs. Old roots use a plain section. Check the entire new context
  # against the canonical rendering before accepting its reply cutoff.
  def read_status(%{"type" => "section", "text" => %{"type" => "plain_text", "text" => text}}),
    do: text

  def read_status(%{"type" => "context", "elements" => elements}) when is_list(elements) do
    if Enum.all?(elements, &match?(%{"text" => t} when is_binary(t), &1)) do
      raw = Enum.map_join(elements, & &1["text"])
      text = raw |> String.replace_prefix("*Hub* · ", "") |> String.replace(["*", "`"], "")

      if Enum.map(elements, &Map.take(&1, ["type", "text"])) ==
           Enum.map(notice(text), &Map.take(&1, ["type", "text"])),
         do: text
    end
  end

  def read_status(_), do: nil

  defp notice(text) do
    styled =
      text
      |> String.replace(
        ~r/\A(Not applied|Not sent|Request sent|Answer withheld|Hub connection test|Interrupted)\b/,
        "*\\1*"
      )
      |> String.replace("Waiting:", "*Waiting:*")
      |> String.replace(~r/Use (answer [A-Z]+:)/, "Use `\\1`")
      |> String.replace(
        "Replies sent while disconnected may not be seen.",
        "*Replies sent while disconnected may not be seen.*"
      )

    cond do
      byte_size(styled) <= 2980 -> [markup("*Hub* · " <> styled)]
      byte_size(text) <= 28_000 -> Enum.map(chunks(text), &plain/1)
      true -> throw({:stop, :thread_full})
    end
  end

  defp context(items), do: %{"type" => "context", "elements" => items}
  defp section(item), do: %{"type" => "section", "text" => item}
  defp markup(text), do: %{"type" => "mrkdwn", "text" => text, "verbatim" => true}
  defp plain(text), do: %{"type" => "plain_text", "text" => text, "emoji" => false}

  defp chunks(text),
    do: text |> String.codepoints() |> Enum.chunk_every(2800) |> Enum.map(&Enum.join/1)

  # Parse only presentation. Never pass a body through Slack's Markdown or
  # mrkdwn parsers: even verbatim mrkdwn accepts explicit mentions and links.
  defp agent(body) do
    elements = if byte_size(body) <= 2800, do: lines(String.split(body, ~r/\r?\n/), [])

    if elements && elements != [] && length(elements) <= 50 &&
         byte_size(JSON.encode!(elements)) <= 12_000 do
      [%{"type" => "rich_text", "elements" => elements}]
    else
      Enum.map(chunks(body), &section(plain(&1)))
    end
  end

  defp lines([], acc), do: Enum.reverse(acc)

  defp lines([line | rest], acc) do
    case row(line) do
      :fence ->
        case Enum.split_while(rest, &(String.trim(&1) != "```")) do
          {[_ | _] = code, [_ | tail]} when code != [""] ->
            block = part("rich_text_preformatted", [leaf(Enum.join(code, "\n"))])
            lines(tail, [block | acc])

          _ ->
            nil
        end

      {style, start, first} ->
        {group, tail} = Enum.split_while(rest, &match?({^style, _, _}, row(&1)))
        rows = Enum.map(group, &row/1)
        # Do not silently renumber a discontinuous sequence of values.
        if style == "bullet" or
             Enum.with_index(rows, start + 1) |> Enum.all?(fn {{_, n, _}, i} -> n == i end) do
          items = [first | Enum.map(rows, &elem(&1, 2))]
          list = part("rich_text_list", Enum.map(items, &part("rich_text_section", inline(&1))))
          list = Map.put(list, "style", style)
          lines(tail, [if(start > 1, do: Map.put(list, "offset", start - 1), else: list) | acc])
        end

      kind ->
        {group, tail} = Enum.split_while(rest, &(row(&1) == kind))
        text = Enum.join([line | group], "\n")
        text = if kind == "rich_text_quote", do: String.replace(text, ~r/^> ?/m, ""), else: text

        cond do
          text != "" -> lines(tail, [part(kind, inline(text)) | acc])
          kind == "rich_text_quote" -> nil
          true -> lines(tail, acc)
        end
    end
  end

  defp row("> " <> _), do: "rich_text_quote"

  defp row(<<bullet, 32, body::binary>>) when bullet in [?-, ?+, ?*] and body != "",
    do: {"bullet", 1, body}

  defp row(line) do
    cond do
      line =~ ~r/\A```[\w.+-]*\s*\z/ ->
        :fence

      match = Regex.run(~r/\A([1-9]\d{0,2})[.)] (.+)\z/, line) ->
        [_, n, text] = match
        {"ordered", String.to_integer(n), text}

      true ->
        "rich_text_section"
    end
  end

  @inline ~r/`[^`\n]+`|(?<!\w)(?:\*\*[^*\n]+\*\*|__[^_\n]+__|\*[^*\s][^*\n]*\*|_[^_\s][^_\n]*_)(?!\w)/u
  defp inline(text) do
    # Markup punctuation can be part of a literal address. Keep the whole
    # span readable and copyable rather than changing the destination.
    if String.contains?(text, ["://", "](", "www.", "mailto:"]),
      do: [leaf(text)],
      else: emphasis(text)
  end

  defp emphasis(text) do
    @inline
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index(fn token, i ->
      if rem(i, 2) == 1 do
        {style, size} =
          case token do
            "`" <> _ -> {"code", 1}
            "**" <> _ -> {"bold", 2}
            "__" <> _ -> {"bold", 2}
            _ -> {"italic", 1}
          end

        leaf(binary_part(token, size, byte_size(token) - 2 * size))
        |> Map.put("style", %{style => true})
      else
        leaf(token)
      end
    end)
    |> Enum.reject(&(&1["text"] == ""))
  end

  defp part(type, elements), do: %{"type" => type, "elements" => elements}
  defp leaf(text), do: %{"type" => "text", "text" => text}
end

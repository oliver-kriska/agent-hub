defmodule Hub.Thread.Render do
  @moduledoc """
  Draws `Hub.Thread.rows/1` three ways:

    * `text(rows, ansi: false)` – plain box-drawing tree, for pipes, logs and tests;
    * `text(rows, ansi: true)` – the same tree with colour, for a terminal;
    * `svg(rows)` – a picture of it; `png/1` rasterises it with `rsvg-convert` and
      `kitty/2` wraps PNG bytes in the kitty graphics protocol, which Rex draws inline.
  """

  @ok ~w(answered done completed nothing)
  @open ~w(pending delivered waiting running launching queued)
  @bad ~w(failed blocked expired cancelled timed_out failed_runtime unknown needs_attention interrupted usage_limited)

  # ---------------------------------------------------------------- text

  def text(rows, opts \\ []) do
    ansi? = Keyword.get(opts, :ansi, false)
    [header | rows] = rows
    width = rows |> Enum.map(&String.length(prefix(&1) <> &1.title)) |> Enum.max(fn -> 0 end)
    width = min(width, 64)

    body =
      Enum.flat_map(rows, fn row ->
        pre = prefix(row)
        pad = String.duplicate(" ", max(width - String.length(pre <> row.title), 0))

        line =
          [
            paint(pre, :faint, ansi?),
            paint(row.title, title_style(row.type), ansi?),
            pad,
            if(row.status,
              do: "  " <> paint(pad_status(row.status), status_style(row.status), ansi?),
              else: "  " <> String.duplicate(" ", 10)
            ),
            if(row.meta, do: "  " <> paint(row.meta, :faint, ansi?), else: "")
          ]
          |> IO.iodata_to_binary()
          |> String.trim_trailing()

        if row.text,
          do: [line, paint(continuation(row), :faint, ansi?) <> paint(row.text, :text, ansi?)],
          else: [line]
      end)

    head = paint(header.title, :bold, ansi?) <> paint(" · " <> header.meta, :faint, ansi?)
    Enum.join([head, "" | body], "\n") <> "\n"
  end

  defp prefix(%{depth: 0}), do: ""

  defp prefix(row),
    do: guides(row) <> if(row.last?, do: "└── ", else: "├── ")

  defp continuation(%{depth: 0} = row), do: if(row.kids?, do: "│   ", else: "    ")

  defp continuation(row),
    do:
      guides(row) <>
        if(row.last?, do: "    ", else: "│   ") <> if(row.kids?, do: "│   ", else: "    ")

  defp guides(row), do: Enum.map_join(row.guides, &if(&1, do: "│   ", else: "    "))

  defp pad_status(s), do: String.pad_trailing(to_string(s), 10)

  defp title_style(:call), do: :bold
  defp title_style(:answer), do: :magenta
  defp title_style(_), do: :plain

  defp status_style(s) do
    s = to_string(s)

    cond do
      s in @ok -> :green
      s in @open -> :yellow
      s in @bad -> :red
      true -> :plain
    end
  end

  defp paint(s, _, false), do: s
  defp paint(s, :plain, true), do: s

  defp paint(s, style, true) do
    code =
      case style do
        :bold -> IO.ANSI.bright()
        :faint -> IO.ANSI.faint()
        :text -> IO.ANSI.light_black()
        :cyan -> IO.ANSI.cyan()
        :magenta -> IO.ANSI.magenta()
        :green -> IO.ANSI.green()
        :yellow -> IO.ANSI.yellow()
        :red -> IO.ANSI.red() <> IO.ANSI.bright()
      end

    code <> s <> IO.ANSI.reset()
  end

  # ---------------------------------------------------------------- svg

  @pad 24
  @indent 26
  @char 7.8
  @row_h 30
  @text_h 20
  @head_h 64

  @colors %{
    bg: "#0d1117",
    line: "#30363d",
    title: "#e6edf3",
    meta: "#8b949e",
    text: "#a5b0bd",
    answer: "#d2a8ff",
    green: "#3fb950",
    yellow: "#d29922",
    red: "#f85149",
    plain: "#8b949e"
  }

  def svg(rows) do
    [header | rows] = rows

    {elements, height} =
      Enum.reduce(rows, {[], @head_h}, fn row, {acc, y} ->
        h = @row_h + if(row.text, do: @text_h, else: 0)
        {[row_svg(row, y, h) | acc], y + h}
      end)

    width =
      rows
      |> Enum.map(&row_width/1)
      |> Enum.concat([@pad * 2 + String.length(header.meta) * @char])
      |> Enum.max()
      |> ceil()

    height = height + @pad

    """
    <svg xmlns="http://www.w3.org/2000/svg" width="#{width}" height="#{height}" viewBox="0 0 #{width} #{height}" font-family="Menlo, 'SF Mono', monospace" font-size="13">
    <rect width="100%" height="100%" rx="10" fill="#{@colors.bg}"/>
    <text x="#{@pad}" y="30" font-size="16" font-weight="bold" fill="#{@colors.title}">#{esc(header.title)}</text>
    <text x="#{@pad}" y="50" fill="#{@colors.meta}">#{esc(header.meta)}</text>
    <line x1="#{@pad}" y1="#{@head_h - 4}" x2="#{width - @pad}" y2="#{@head_h - 4}" stroke="#{@colors.line}"/>
    #{elements |> Enum.reverse() |> Enum.join("\n")}
    </svg>
    """
  end

  defp mx(depth), do: @pad + depth * @indent + 6

  defp row_svg(row, top, h) do
    my = top + 15
    x = mx(row.depth)
    tx = x + 14
    stroke = ~s(stroke="#{@colors.line}" stroke-width="1.5")

    guides =
      for {true, i} <- Enum.with_index(row.guides, 1),
          do:
            ~s(<line x1="#{mx(i - 1)}" y1="#{top}" x2="#{mx(i - 1)}" y2="#{top + h}" #{stroke}/>)

    elbow =
      if row.depth > 0 do
        px = mx(row.depth - 1)
        down = if row.last?, do: my, else: top + h

        [
          ~s(<line x1="#{px}" y1="#{top}" x2="#{px}" y2="#{down}" #{stroke}/>),
          ~s(<line x1="#{px}" y1="#{my}" x2="#{x - 6}" y2="#{my}" #{stroke}/>)
        ]
      else
        []
      end

    stem =
      if row.kids?,
        do: [~s(<line x1="#{x}" y1="#{my}" x2="#{x}" y2="#{top + h}" #{stroke}/>)],
        else: []

    title_color =
      case row.type do
        :answer -> @colors.answer
        _ -> @colors.title
      end

    weight = if row.type == :call, do: ~s( font-weight="bold"), else: ""
    title_end = tx + String.length(row.title) * @char

    {pill, meta_x} =
      case row.status do
        nil ->
          {[], title_end + 12}

        status ->
          s = to_string(status)
          c = @colors[status_style(s)]
          pw = String.length(s) * 7 + 16
          px = title_end + 12

          {[
             ~s(<rect x="#{px}" y="#{my - 9}" width="#{pw}" height="18" rx="9" fill="#{c}" fill-opacity="0.18" stroke="#{c}" stroke-opacity="0.5"/>),
             ~s(<text x="#{px + 8}" y="#{my + 4}" font-size="12" fill="#{c}">#{esc(s)}</text>)
           ], px + pw + 10}
      end

    marker =
      case row.type do
        :answer ->
          ~s(<path d="M#{x} #{my - 6} L#{x + 6} #{my} L#{x} #{my + 6} L#{x - 6} #{my} Z" fill="#{@colors.answer}"/>)

        _ ->
          c = @colors[if(row.status, do: status_style(to_string(row.status)), else: :plain)]
          ~s(<circle cx="#{x}" cy="#{my}" r="5" fill="#{c}"/>)
      end

    meta =
      if row.meta,
        do: [~s(<text x="#{meta_x}" y="#{my + 4}" fill="#{@colors.meta}">#{esc(row.meta)}</text>)],
        else: []

    text =
      if row.text,
        do: [
          ~s(<text x="#{tx}" y="#{my + 22}" font-size="12" fill="#{@colors.text}">#{esc(row.text)}</text>)
        ],
        else: []

    Enum.join(
      guides ++
        elbow ++
        stem ++
        [
          marker,
          ~s(<text x="#{tx}" y="#{my + 4}" fill="#{title_color}"#{weight}>#{esc(row.title)}</text>)
        ] ++
        pill ++ meta ++ text,
      "\n"
    )
  end

  defp row_width(row) do
    tx = mx(row.depth) + 14
    status = if row.status, do: String.length(to_string(row.status)) * 7 + 38, else: 12
    line = tx + String.length(row.title) * @char + status + String.length(row.meta || "") * @char
    text = tx + String.length(row.text || "") * 7.2
    max(line, text) + @pad
  end

  defp esc(s),
    do:
      s
      |> to_string()
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")
      |> String.replace("\"", "&quot;")

  # ---------------------------------------------------------------- png + kitty

  @doc "Rasterise SVG with `rsvg-convert` (2× for sharp text). `{:ok, png}` or `{:error, text}`."
  def png(svg) do
    case System.find_executable("rsvg-convert") do
      nil ->
        {:error, "rsvg-convert not found (brew install librsvg); use --svg PATH instead"}

      exe ->
        dir =
          Path.join(
            System.tmp_dir!(),
            "hub-thread-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
          )

        File.mkdir!(dir)

        try do
          File.chmod!(dir, 0o700)
          # A permissive umask may have allowed a file to be planted before chmod.
          if File.ls!(dir) != [],
            do: raise("#{dir} was written to by someone else as it was made")

          input = Path.join(dir, "thread.svg")
          output = Path.join(dir, "thread.png")
          File.write!(input, svg, [:exclusive])

          case System.cmd(exe, ["-z", "2", "-o", output, input],
                 stderr_to_stdout: true,
                 env: Hub.ChildEnv.cmd_env()
               ) do
            {_, 0} -> {:ok, File.read!(output)}
            {out, code} -> {:error, "rsvg-convert exited #{code}: #{String.trim(out)}"}
          end
        after
          File.rm_rf!(dir)
        end
    end
  end

  @doc """
  PNG bytes as kitty graphics protocol escapes (transmit and display, `f=100`), scaled to
  `cols` terminal columns; the height follows the aspect ratio.
  """
  def kitty(png, cols) do
    chunks = png |> Base.encode64() |> chunk(4096)
    n = length(chunks)

    chunks
    |> Enum.with_index(1)
    |> Enum.map(fn {data, i} ->
      more = if i < n, do: 1, else: 0
      ctl = if i == 1, do: "f=100,a=T,q=2,c=#{cols},m=#{more}", else: "m=#{more}"
      "\e_G#{ctl};#{data}\e\\"
    end)
    |> IO.iodata_to_binary()
  end

  defp chunk(<<part::binary-size(4096), rest::binary>>, size) when rest != "",
    do: [part | chunk(rest, size)]

  defp chunk(rest, _), do: [rest]
end

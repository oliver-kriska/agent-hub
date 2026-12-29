defmodule Hub.Endpoint do
  @moduledoc """
  A registered endpoint: a live session (Claude Code, Amp, Codex or anything else speaking MCP
  or the CLI), an Amp thread or a Codex session the hub can start turns in. Kinds: `session`,
  `amp_thread`, `codex_thread`. Remote endpoints come from peer hubs.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  @kinds ~w(session amp_thread codex_thread)
  def kinds, do: @kinds

  schema "hub_endpoints" do
    field :name, :string
    field :kind, :string
    field :description, :string
    field :harness, :string
    # amp_thread: the thread id; codex_thread: the session id
    field :address, :string
    # amp_thread, codex_thread: the directory its turns run in; session: its client's working
    # folder (`Hub.Tools.attach/1`), and the project that folder is in (a git checkout's root)
    field :cwd, :string
    field :project, :string
    # codex_thread: read-only (default) or workspace-write
    field :sandbox, :string
    # codex_thread: the Codex profile its turns run with, or nil (the default Codex config)
    field :codex_profile, :string
    field :last_seen_at, :utc_datetime_usec
    # session: the agent process a name the hub chose (or a Rex pane gave) belongs to,
    # `PID@START`; the harness's session id; where the name came from (`folder`, `pane`).
    # Set only by `Hub.Tools.attach`, never cast.
    field :agent_key, :string
    field :agent_session, :string
    field :name_source, :string

    # how the connection holding this struct got its name (as, env, pane, folder, user); not stored
    field :source, :string, virtual: true

    # the project this connection's client is in (its attach's), for `here` in `agents`; not stored
    field :caller_project, :string, virtual: true
    # The same name can have both an MCP server and a CLI connection.
    field :mcp, :boolean, virtual: true, default: false
    # this connection's session number and where its client took it from, and its agent
    # process's key (`Hub.Numbers`); not stored
    field :number, :string, virtual: true
    field :number_from, :string, virtual: true
    field :number_key, :string, virtual: true
    # the answers this connection's own `ask` or `await` is about to give, or has given and
    # the hub has not marked yet: `%{waiting: ids, given: ids}` (`Hub.inbox/3`); not stored
    field :own_answers, :map, virtual: true
    # SHA-256 (hex) of the name's secret; set only by `Hub.Tools.attach`, never cast.
    field :secret_hash, :string, redact: true
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(endpoint, attrs) do
    endpoint
    |> cast(attrs, [
      :name,
      :kind,
      :description,
      :harness,
      :address,
      :cwd,
      :project,
      :sandbox,
      :codex_profile,
      :last_seen_at
    ])
    |> validate_required([:name, :kind])
    |> validate_format(:name, Hub.name_format(),
      message: "use letters, digits, dot, dash or underscore (max 64)"
    )
    |> validate_inclusion(:kind, @kinds)
    |> validate_length(:description, max: 500, count: :graphemes)
    |> validate_change(:harness, fn :harness, label ->
      if person_label?(label), do: [harness: "is reserved for `hub person add`"], else: []
    end)
    |> validate_length(:harness, max: 40, count: :graphemes)
    |> validate_amp_thread()
    |> validate_codex_thread()
    |> unique_constraint(:name)
    |> protect_secret_path()
  end

  def person_label?(label),
    do: is_binary(label) and String.downcase(String.trim(label)) == "person"

  # Names are ASCII. Two spellings can share one secret file on a case-insensitive disk.
  # Check in the insert's immediate transaction, including for automatically chosen names.
  def matching_name(name),
    do: from(e in __MODULE__, where: fragment("? = ? COLLATE NOCASE", e.name, ^name))

  defp protect_secret_path(%{changes: %{name: name}} = cs) do
    prepare_changes(cs, fn cs ->
      matches = matching_name(name)

      conflicts =
        if get_field(cs, :harness) == "person",
          do: matches,
          else: from(e in matches, where: e.harness == "person")

      if cs.repo.exists?(conflicts),
        do:
          add_error(cs, :name, "is already registered (ignoring case); choose a fresh name",
            validation: :secret_path
          ),
        else: cs
    end)
  end

  defp protect_secret_path(cs), do: cs

  # The session id goes into Codex's argv and the directory is where its turns run: a UUID
  # and an absolute path, nothing that could read as an option.
  defp validate_codex_thread(cs) do
    if get_field(cs, :kind) == "codex_thread" do
      cs
      |> validate_required([:address, :cwd])
      |> validate_format(
        :address,
        ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/,
        message: "must be a Codex session id (a UUID)"
      )
      |> validate_change(:cwd, fn :cwd, cwd ->
        if Path.type(cwd) == :absolute, do: [], else: [cwd: "must be an absolute path"]
      end)
      |> validate_change(:sandbox, fn :sandbox, sandbox ->
        if sandbox in Hub.Adapter.CodexThread.sandboxes(),
          do: [],
          else: [sandbox: "must be read-only or workspace-write"]
      end)
      |> validate_change(:cwd, &turn_dir_errors/2)
      |> validate_writable_dir()
      |> validate_profile()
    else
      validate_change(cs, :codex_profile, fn :codex_profile, _ ->
        [codex_profile: "is for a Codex thread only"]
      end)
    end
  end

  # every save, a profile registered again too: its file may have gone since
  defp validate_profile(cs) do
    name = get_field(cs, :codex_profile)

    errors =
      case Hub.Adapter.CodexThread.profile_check(name) do
        :ok ->
          []

        {:error, :name} ->
          [
            codex_profile:
              "must be a Codex profile name: letters, digits, _ or -, not first, at most 64"
          ]

        {:error, :missing} ->
          [
            codex_profile:
              "names no Codex profile: #{name}.config.toml is not in the Codex home " <>
                "(CODEX_HOME, an absolute path, else ~/.codex) of the user registering it"
          ]
      end

    Enum.reduce(errors, cs, fn {field, msg}, cs -> add_error(cs, field, msg) end)
  end

  # Turns run outside git too (`--skip-git-repo-check`), so nothing else keeps a
  # workspace-write turn out of the home directory, where it could change shell startup files
  # or the Codex configuration (an MCP server or hook the next turn runs outside the sandbox).
  defp validate_writable_dir(cs) do
    cwd = get_field(cs, :cwd)

    if get_field(cs, :sandbox) == "workspace-write" and is_binary(cwd) and
         Path.type(cwd) == :absolute and covers_home?(cwd) do
      add_error(
        cs,
        :cwd,
        "must not hold your home directory or Codex's for a workspace-write session"
      )
    else
      cs
    end
  end

  # Turns run in the directory: it must be there, and not inside the release that runs the
  # hub (`bin/hubctl hub.register_codex` without --cwd used to store it), which the next
  # upgrade replaces and a workspace-write turn could change.
  defp turn_dir_errors(:cwd, cwd) do
    root = release_root()

    cond do
      Path.type(cwd) != :absolute ->
        []

      not File.dir?(cwd) ->
        [cwd: "must be an existing directory"]

      root && within?(real_path(cwd), real_path(root)) ->
        [cwd: "must not be inside the release that runs the hub (#{real_path(root)})"]

      true ->
        []
    end
  end

  # This VM's release root, or nil from a checkout (where :code.root_dir() is the Erlang
  # install). The same check as Hub.Release.root/0. RELEASE_ROOT alone is not enough,
  # children inherit it.
  @doc false
  def release_root do
    root = System.get_env("RELEASE_ROOT")

    if root not in [nil, ""] and Path.expand(root) == to_string(:code.root_dir()),
      do: Path.expand(root)
  end

  @doc false
  # PATH with every symlink on the way resolved (the release is reached through `current`)
  def real_path(path), do: path |> Path.expand() |> Path.split() |> resolve("/", 0)

  defp resolve(_parts, at, hops) when hops > 40, do: at
  defp resolve([], at, _hops), do: at
  defp resolve(["/" | rest], _at, hops), do: resolve(rest, "/", hops)

  defp resolve([part | rest], at, hops) do
    next = Path.join(at, part)

    case File.read_link(next) do
      {:ok, target} -> resolve(Path.split(Path.expand(target, at)) ++ rest, "/", hops + 1)
      {:error, _} -> resolve(rest, next, hops)
    end
  end

  @doc false
  # A folder's path in the one form in which two of them can be compared (the client's
  # `HubCli.composed/1`). macOS keeps a name as its maker wrote it, "č" as one character or as
  # "c" and a caron, and finds the folder by either: OTP gives mostly the first, a path typed
  # in a shell or sent by an older client may be the second. Elsewhere the two are two folders:
  # unchanged.
  def composed(path),
    do: if(:os.type() == {:unix, :darwin}, do: String.normalize(path, :nfc), else: path)

  @doc false
  # Compared as written and with every link resolved: a folder that is a link to the home, or
  # reaches it through one, holds the home as much as the home itself.
  def covers_home?(cwd) do
    codex = System.get_env("CODEX_HOME") || Path.join(System.user_home!(), ".codex")
    homes = [System.user_home!(), codex]

    Enum.any?(homes, &within?(Path.expand(&1), Path.expand(cwd))) or
      Enum.any?(homes, &within?(real_path(&1), real_path(cwd)))
  end

  defp within?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  defp validate_amp_thread(cs) do
    if get_field(cs, :kind) == "amp_thread" do
      cs
      |> validate_required([:address, :cwd])
      |> validate_format(
        :address,
        ~r/\AT-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/,
        message: "must be an Amp thread id (T-…)"
      )
    else
      cs
    end
  end
end

defmodule Hub.Call do
  @moduledoc """
  One request from one endpoint to another and its answer. Statuses: `pending` →
  `delivered` → `answered` | `failed` | `expired` | `cancelled`. The answer (or the reason
  there is none) is then handed back to the caller; `answer_delivered_at` records that.

  A line (`Hub.say/2`, a message that owes no answer) is a row with status `said` from the
  start, in neither list below: never open, never answered. Its `deadline_at` is how long it
  is offered to its receiver; `line_shown` events say when it was shown.

  A call its callee holds for its user's decision (`Hub.hold_call/3`) has `held_at` and
  `held_reason` set: a mark on a `delivered` call, not a status, so nothing that reads statuses
  changes. The callee's next `progress` or `answer` clears it.
  """
  use Ecto.Schema

  @open ~w(pending delivered)
  @closed ~w(answered failed expired cancelled)
  def open_statuses, do: @open
  def closed_statuses, do: @closed

  # History kept from a hub that also served the agents of a client application: rows of
  # that time may have `to_kind` or `from_kind` "agent" (`Hub` hands such a call the
  # `Hub.Adapter.Gone` adapter: a request fails once, an owed answer settles), `from_ref`
  # was that application's reference for its caller and is no longer written, and
  # `hub_events` may hold the kinds `cancel_propagated`, `cancel_propagation_failed`,
  # `provider_notice_failed` and `answer_returned`, which nothing writes any more.
  schema "hub_calls" do
    field :from_name, :string
    field :from_kind, :string
    field :from_via, :string
    field :from_ref, :string
    field :to_name, :string
    field :to_kind, :string
    field :body, :string
    field :hop, :integer, default: 1
    field :parent_call_id, :integer
    field :status, :string, default: "pending"
    field :answer, :string
    field :answer_from, :string
    field :answer_via, :string
    field :delivered_at, :utc_datetime_usec
    field :answered_at, :utc_datetime_usec
    field :answer_delivered_at, :utc_datetime_usec
    field :attempts, :integer, default: 0
    field :answer_attempts, :integer, default: 0
    field :next_attempt_at, :utc_datetime_usec
    field :last_error, :string
    field :deadline_at, :utc_datetime_usec
    field :undelivered_at, :utc_datetime_usec
    # the caller's second `undelivered` notice (`Hub.undelivered_again/1`)
    field :still_undelivered_at, :utc_datetime_usec
    # its last one, shortly before the deadline (`Hub.undelivered_last/1`)
    field :last_undelivered_at, :utc_datetime_usec
    field :held_at, :utc_datetime_usec
    field :held_reason, :string
    field :held_shown_at, :utc_datetime_usec
    field :origin_host, :string
    field :origin_call_id, :integer
    # the session numbers of its two ends (`Hub.Numbers`), nil where an end has none
    field :from_session, :string
    field :to_session, :string
    # a follow-up (`ask --re N`) names the caller's earlier call N; `replaces` when it replaced
    # N (`ask --replaces N`, which cancelled N as it opened this one)
    field :re_call_id, :integer
    field :replaces, :boolean, default: false
    # For the sender's receipt only, from the name resolved inside Hub.say/2.
    field :to_person, :boolean, virtual: true, default: false
    # a quiet line (`Hub.say/2` with `quiet: true`), as read by `Hub.inbox/2`; not stored here
    # (its `line` event's meta says it)
    field :quiet, :boolean, virtual: true, default: false
    # a quiet line that may wake its receiver when it sits idle (`if_idle: true`), read and said
    # the same way
    field :if_idle, :boolean, virtual: true, default: false
    # A not_running notice recovered after a restart, read from the event, never the call.
    field :restart_notice, :boolean, virtual: true, default: false
    # the parent the caller named, when it was closed already (`parent_call_id` stays nil);
    # only on the call as `Hub.call/2` returns it
    field :closed_parent, :integer, virtual: true
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Who owes the next move on an ask, as of this snapshot."
  def next_move(%__MODULE__{status: "pending"}), do: "hub to deliver the request"

  def next_move(%__MODULE__{status: "delivered", held_at: nil}),
    do: "callee to answer the request"

  def next_move(%__MODULE__{status: "delivered"}), do: "callee's user to decide in that session"

  def next_move(%__MODULE__{status: status, answer_delivered_at: receipt}) when status in @closed,
    do: if(receipt, do: "no reply owed", else: "hub to hand the outcome to the caller")
end

defmodule Hub.Event do
  @moduledoc "Append-only switchboard ledger (UPDATE/DELETE blocked by triggers)."
  use Ecto.Schema

  schema "hub_events" do
    field :call_id, :integer
    field :kind, :string
    field :sender_kind, :string
    field :sender_principal, :string
    field :sender_via, :string
    field :body, :string
    field :meta, :map
    # a channel post's channel (kind `posted`, `Hub.post/2`); nil for every other event
    field :channel, :string
    field :inserted_at, :utc_datetime_usec
  end
end

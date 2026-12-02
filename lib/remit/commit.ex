defmodule Remit.Commit do
  @moduledoc false
  use Remit, :schema

  schema "commits" do
    field :sha, :string
    field :usernames, {:array, :string}, default: []
    field :owner, :string
    field :repo, :string
    field :message, :string
    field :committed_at, :utc_datetime_usec
    field :url, :string
    field :payload, :map
    field :unlisted, :boolean

    field :review_started_at, :utc_datetime_usec
    field :reviewed_at, :utc_datetime_usec
    field :review_started_by_username, :string
    field :reviewed_by_username, :string

    field :date_separator_before, :date, virtual: true

    timestamps()
  end

  def latest_listed(q \\ __MODULE__, count), do: q |> latest(count) |> listed()
  def latest(q \\ __MODULE__, count), do: from(q, limit: ^count, order_by: [desc: :id])
  def listed(q \\ __MODULE__), do: from(q, where: [unlisted: false])

  def apply_filter(q, {:projects_of_team, team}) do
    # This includes projects that have not been assigned to any team, so that they don't slip through unseen by anybody.
    from c in q,
      where:
        c.repo in subquery(Remit.Team.team_projects_query(team)) or
          c.repo not in subquery(Remit.Team.all_claimed_projects_query())
  end

  def apply_filter(q, {:members_of_team, team}) do
    from c in q,
      where: fragment("? && ?", c.usernames, subquery(Remit.Team.team_members_query(team)))
  end

  def apply_filter(q, {:author, author}) do
    from c in q,
      where: ^author in c.usernames
  end

  # Multi-select filters, used by the advanced filter bar. The team-derived lists are computed in
  # memory from the already-loaded teams rather than via subqueries, since the caller has them.

  def apply_filter(q, {:repos, repos}) when is_list(repos) do
    from c in q, where: c.repo in ^repos
  end

  def apply_filter(q, {:authors, authors}) when is_list(authors) do
    from c in q, where: fragment("? && ?", c.usernames, ^authors)
  end

  def apply_filter(q, {:projects_of_teams, {team_projects, all_claimed_projects}}) do
    # As with :projects_of_team, unclaimed projects are included so they don't slip through unseen.
    from c in q,
      where: c.repo in ^team_projects or c.repo not in ^all_claimed_projects
  end

  def apply_filter(q, {:members_of_teams, usernames}) when is_list(usernames) do
    from c in q, where: fragment("? && ?", c.usernames, ^usernames)
  end

  def apply_filter(q, {:search, term}) when is_binary(term) do
    pattern = "%#{escape_like(term)}%"

    from c in q,
      where:
        ilike(c.message, ^pattern) or
          ilike(c.sha, ^pattern) or
          ilike(c.repo, ^pattern) or
          fragment("array_to_string(?, ' ') ILIKE ?", c.usernames, ^pattern)
  end

  def apply_filter(q, _), do: q

  defp escape_like(term), do: String.replace(term, ~r/([\\%_])/, "\\\\\\1")

  def apply_reviewed_cutoff(q, filters) when is_list(filters),
    do: Enum.reduce(filters, q, &apply_reviewed_cutoff(&2, &1))

  def apply_reviewed_cutoff(q, {:reviewed_commit_cutoff_days, days}),
    do: q |> where([c], c.committed_at > ago(^days, "day"))

  def apply_reviewed_cutoff(q, {:reviewed_commit_cutoff_commits, commits}), do: q |> limit(^commits)
  def apply_reviewed_cutoff(q, _), do: q

  def authored_by?(_commit, nil), do: false

  def authored_by?(commit, username) do
    author_in_email?(commit, username) || author_in_commit_trailer?(commit, username)
  end

  def being_reviewed_by?(%Commit{review_started_by_username: username, reviewed_at: nil}, username)
      when not is_nil(username),
      do: true

  def being_reviewed_by?(_, _), do: false

  def oldest_unreviewed_for(_commits, nil), do: nil

  def oldest_unreviewed_for(commits, username) do
    commits
    |> Enum.reverse()
    |> Enum.find(
      &(!&1.reviewed_at && !authored_by?(&1, username) && (being_reviewed_by?(&1, username) || !&1.review_started_at))
    )
  end

  @overlong_in_review_over_minutes 15
  @overlong_in_review_over_seconds @overlong_in_review_over_minutes * 60
  def oldest_overlong_in_review_by(commits, username, now \\ DateTime.utc_now())
  def oldest_overlong_in_review_by(_commits, nil, _now), do: nil

  def oldest_overlong_in_review_by(commits, username, now) do
    commits
    |> Enum.reverse()
    |> Enum.find(
      &(being_reviewed_by?(&1, username) && DateTime.diff(now, &1.review_started_at) > @overlong_in_review_over_seconds)
    )
  end

  def bot?(username), do: String.ends_with?(username, "[bot]")

  def botless_username(username), do: String.replace_trailing(username, "[bot]", "")

  def message_summary(commit), do: commit.message |> String.split(~r/[\r\n]/) |> hd

  def add_date_separators(commits) do
    {new_commits, _acc} =
      Enum.map_reduce(commits, nil, fn commit, prev_date ->
        date = Remit.Utils.to_date(commit.committed_at)
        separator = if date == prev_date, do: nil, else: date
        commit = %{commit | date_separator_before: separator}
        {commit, date}
      end)

    new_commits
  end

  @max_run_length 10
  @max_run_gap_seconds 60

  # Turns commits into display rows, collapsing long runs of commits by the same authors in the same repo made at about the same time (e.g. a big batch pushed at once), so they don't crowd out everything else.
  #
  # Returns a list of `{:commit, commit}`, `{:show_more, run_key, hidden_count, author_count}` and `{:show_less, run_key, hidden_count, author_count}`.
  # A run's key is the ID of its oldest commit, which stays the same when newer commits join the run.
  def collapse_runs(commits, expanded_run_keys) do
    commits |> runs() |> Enum.flat_map(&run_rows(&1, expanded_run_keys))
  end

  def run_key_for(commits, commit_id) do
    commits
    |> runs()
    |> Enum.find_value(fn run -> if Enum.any?(run, &(&1.id == commit_id)), do: List.last(run).id end)
  end

  defp runs(commits), do: Enum.chunk_while(commits, [], &chunk_run/2, &{:cont, Enum.reverse(&1), []})

  defp chunk_run(commit, []), do: {:cont, [commit]}

  defp chunk_run(commit, [prev | _] = acc) do
    if same_run?(prev, commit), do: {:cont, [commit | acc]}, else: {:cont, Enum.reverse(acc), [commit]}
  end

  defp same_run?(prev, commit) do
    commit.usernames != [] &&
      !commit.date_separator_before &&
      prev.repo == commit.repo &&
      author_set(prev) == author_set(commit) &&
      abs(DateTime.diff(prev.committed_at, commit.committed_at)) <= @max_run_gap_seconds
  end

  defp author_set(commit), do: commit.usernames |> Enum.map(&String.downcase/1) |> MapSet.new()

  defp run_rows(run, _expanded_run_keys) when length(run) <= @max_run_length, do: Enum.map(run, &{:commit, &1})

  defp run_rows(run, expanded_run_keys) do
    key = List.last(run).id
    hidden_count = length(run) - (@max_run_length - 1)
    author_count = run |> hd() |> author_set() |> MapSet.size()

    if key in expanded_run_keys do
      Enum.map(run, &{:commit, &1}) ++ [{:show_less, key, hidden_count, author_count}]
    else
      (run |> Enum.take(@max_run_length - 1) |> Enum.map(&{:commit, &1})) ++
        [{:show_more, key, hidden_count, author_count}]
    end
  end

  defp author_in_email?(commit, username) do
    commit.usernames
    |> Enum.map(&String.downcase/1)
    |> Enum.member?(String.downcase(username))
  end

  defp author_in_commit_trailer?(commit, username) do
    if commit.message,
      do: String.contains?(commit.message, "Co-authored-by: #{username}"),
      else: false
  end
end

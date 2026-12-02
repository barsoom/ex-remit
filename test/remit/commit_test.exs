defmodule Remit.CommitTest do
  use ExUnit.Case, async: true
  alias Remit.Commit

  describe "message_summary" do
    test "extracts the first line of the message" do
      assert Commit.message_summary(%Commit{message: "My summary\nMore info"}) == "My summary"
      assert Commit.message_summary(%Commit{message: "My summary\rMore info"}) == "My summary"
      assert Commit.message_summary(%Commit{message: "My summary\r\nMore info"}) == "My summary"
    end

    # Regression.
    test "doesn't make a mess when encountering the letter 'Å'" do
      assert Commit.message_summary(%Commit{message: "Åland\nIt's a place."}) == "Åland"
    end
  end

  describe "authored_by?" do
    test "is true if you're among the usernames, case-insensitive" do
      commit = %Commit{usernames: ["foo", "bar"]}
      assert Commit.authored_by?(commit, "foo")
      assert Commit.authored_by?(commit, "bar")
      assert Commit.authored_by?(commit, "BAr")
      refute Commit.authored_by?(commit, "baz")
      refute Commit.authored_by?(commit, nil)
    end

    test "is true if you're among the 'Co-authored-by' commit trailers" do
      commit = %Commit{
        message: Faker.message_with_co_authors("Some message", ["foo", "bar"])
      }

      assert Commit.authored_by?(commit, "foo")
      assert Commit.authored_by?(commit, "bar")
      refute Commit.authored_by?(commit, "baz")
      refute Commit.authored_by?(commit, "qux")
    end
  end

  describe "add_date_separators" do
    test "sets 'date_separator_before' to the date, in the first commit on each date" do
      assert(
        Commit.add_date_separators([
          %Commit{id: 5, committed_at: ~U[2020-06-12 13:00:00.000000Z]},
          %Commit{id: 4, committed_at: ~U[2020-06-12 12:00:00.000000Z]},
          %Commit{id: 3, committed_at: ~U[2020-06-11 13:00:00.000000Z]},
          %Commit{id: 2, committed_at: ~U[2020-06-11 12:00:00.000000Z]},
          %Commit{id: 1, committed_at: ~U[2020-06-10 12:00:00.000000Z]}
        ])
        |> Enum.map(&{&1.id, &1.date_separator_before}) == [
          {5, ~D[2020-06-12]},
          {4, nil},
          {3, ~D[2020-06-11]},
          {2, nil},
          {1, ~D[2020-06-10]}
        ]
      )
    end

    test "uses CET dates" do
      assert(
        Commit.add_date_separators([
          %Commit{id: 2, committed_at: ~U[2020-06-12 23:01:00.000000Z]},
          %Commit{id: 1, committed_at: ~U[2020-06-12 23:00:00.000000Z]}
        ])
        |> Enum.map(&{&1.id, &1.date_separator_before}) == [
          {2, ~D[2020-06-13]},
          {1, nil}
        ]
      )
    end

    test "overwrites any previous 'date_separator_before'" do
      assert(
        Commit.add_date_separators([
          %Commit{id: 2, committed_at: ~U[2020-06-12 23:01:00.000000Z], date_separator_before: nil},
          %Commit{id: 1, committed_at: ~U[2020-06-12 23:00:00.000000Z], date_separator_before: :foo}
        ])
        |> Enum.map(&{&1.id, &1.date_separator_before}) == [
          {2, ~D[2020-06-13]},
          {1, nil}
        ]
      )
    end
  end

  describe "collapse_runs" do
    @time ~U[2020-06-12 12:00:00.000000Z]

    defp run(ids, usernames, time \\ @time),
      do: Enum.map(ids, &%Commit{id: &1, usernames: usernames, committed_at: time})

    defp summarize(rows) do
      Enum.map(rows, fn
        {:commit, commit} -> commit.id
        other -> other
      end)
    end

    test "leaves runs of up to 10 commits alone" do
      commits = run(10..1//-1, ["foo"])

      assert commits |> Commit.collapse_runs(MapSet.new()) |> summarize() == Enum.to_list(10..1//-1)
    end

    test "collapses longer runs by the same authors at about the same time, keyed by the oldest commit" do
      commits =
        run([13], ["bar"]) ++
          run(12..6//-1, ["foo", "baz"]) ++
          run(5..2//-1, ["Baz", "foo"], DateTime.add(@time, -60)) ++
          run([1], ["foo", "baz"])

      assert commits |> Commit.collapse_runs(MapSet.new()) |> summarize() ==
               [13, 12, 11, 10, 9, 8, 7, 6, 5, 4, {:show_more, 1, 3, 2}]

      assert commits |> Commit.collapse_runs(MapSet.new([1])) |> summarize() ==
               Enum.to_list(13..1//-1) ++ [{:show_less, 1, 3, 2}]
    end

    test "splits runs on different authors, time gaps over a minute and date separators" do
      commits =
        run(30..20//-1, ["foo"]) ++
          run(19..9//-1, ["bar"]) ++
          run(8..3//-1, ["bar"], DateTime.add(@time, -61)) ++
          [
            %Commit{
              id: 2,
              usernames: ["bar"],
              committed_at: DateTime.add(@time, -61),
              date_separator_before: ~D[2020-06-12]
            }
          ] ++
          run([1], [])

      assert commits |> Commit.collapse_runs(MapSet.new()) |> summarize() ==
               Enum.to_list(30..22//-1) ++
                 [{:show_more, 20, 2, 1}] ++
                 Enum.to_list(19..11//-1) ++ [{:show_more, 9, 2, 1}] ++ Enum.to_list(8..1//-1)
    end
  end

  describe "collapse_runs across repos" do
    test "splits runs on different repos" do
      commits =
        Enum.map(12..1//-1, fn id ->
          %Commit{
            id: id,
            usernames: ["foo"],
            repo: if(id > 6, do: "a", else: "b"),
            committed_at: ~U[2020-06-12 12:00:00.000000Z]
          }
        end)

      assert commits |> Commit.collapse_runs(MapSet.new()) |> Enum.all?(&match?({:commit, _}, &1))
    end
  end

  describe "run_key_for" do
    test "returns the key of the run containing the commit" do
      commits = Enum.map(3..1//-1, &%Commit{id: &1, usernames: ["foo"], committed_at: ~U[2020-06-12 12:00:00.000000Z]})

      assert Commit.run_key_for(commits, 3) == 1
      assert Commit.run_key_for(commits, 4) == nil
    end
  end

  describe "oldest_unreviewed_for" do
    test "it returns the oldest (by list order) commit for the given user to review" do
      time = DateTime.utc_now()

      commits = [
        _newer = %Commit{id: 5},
        oldest_unreviewed_for_me = %Commit{id: 4},
        _older_but_authored_by_me = %Commit{id: 3, usernames: ["myname"]},
        _older_but_review_started = %Commit{id: 2, review_started_at: time},
        _older_but_reviewed = %Commit{id: 1, reviewed_at: time}
      ]

      assert Commit.oldest_unreviewed_for(commits, "myname") == oldest_unreviewed_for_me
    end

    test "it can find a review-started commit if the given user started it" do
      time = DateTime.utc_now()

      commits = [
        _review_not_started = %Commit{id: 3},
        oldest_unreviewed_for_me = %Commit{id: 2, review_started_at: time, review_started_by_username: "myname"},
        _older_but_started_by_someone_else = %Commit{id: 1, review_started_at: time}
      ]

      assert Commit.oldest_unreviewed_for(commits, "myname") == oldest_unreviewed_for_me
    end

    test "returns nil when there's nothing" do
      assert Commit.oldest_unreviewed_for([], "myname") == nil
    end

    test "returns nil for a nil user" do
      commits = [
        %Commit{id: 1}
      ]

      assert Commit.oldest_unreviewed_for(commits, nil) == nil
    end
  end

  describe "oldest_overlong_in_review_by" do
    setup do: %{now: ~U[2020-06-30 12:00:00.000000Z]}

    test "returns the oldest (by list order) commit that has been in review by the given user for over 15 minutes", %{
      now: now
    } do
      commits = [
        _just_under = %Commit{review_started_by_username: "myname", review_started_at: ~U[2020-06-30 11:45:00.000000Z]},
        _overlong_but_newer = %Commit{
          review_started_by_username: "myname",
          review_started_at: ~U[2020-06-30 11:44:59.999999Z]
        },
        overlong = %Commit{review_started_by_username: "myname", review_started_at: ~U[2020-06-30 11:44:59.000000Z]},
        _by_another = %Commit{
          review_started_by_username: "theirname",
          review_started_at: ~U[2020-06-30 11:44:57.000000Z]
        },
        _reviewed = %Commit{
          review_started_by_username: "myname",
          review_started_at: ~U[2020-06-30 11:44:57.000000Z],
          reviewed_at: now
        }
      ]

      assert Commit.oldest_overlong_in_review_by(commits, "myname", now) == overlong
    end

    test "returns nil when there's nothing", %{now: now} do
      assert Commit.oldest_overlong_in_review_by([], "myname", now) == nil
    end

    test "returns nil for a nil user", %{now: now} do
      commits = [
        %Commit{id: 1}
      ]

      assert Commit.oldest_overlong_in_review_by(commits, nil, now) == nil
    end
  end
end

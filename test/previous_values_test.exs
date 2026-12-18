# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.PreviousValuesTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.Post

  require Ash.Query
  require Ash.Expr

  defmodule Domain do
    @moduledoc false
    use Ash.Domain

    resources do
      allow_unregistered?(true)
    end
  end

  # `department` is only visible to admins.
  defmodule SecretOrg do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      primary_read_warning?: false

    postgres do
      table("orgs")
      repo(AshPostgres.TestRepo)
    end

    policies do
      policy always() do
        authorize_if(always())
      end
    end

    field_policies do
      field_policy :department do
        authorize_if(actor_attribute_equals(:admin?, true))
      end

      field_policy :* do
        authorize_if(always())
      end
    end

    actions do
      default_accept([:name, :department])
      defaults([:read, :destroy, create: :*, update: :*])
    end

    attributes do
      uuid_primary_key(:id, writable?: true)
      attribute(:name, :string, public?: true)
      attribute(:department, :string, public?: true)
    end
  end

  defp meta(record) do
    {Ash.Resource.get_metadata(record, :changed?),
     Ash.Resource.get_metadata(record, :changed_attributes),
     Ash.Resource.get_metadata(record, :previous_record)}
  end

  defp upsert(attrs) do
    Post
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(upsert?: true, upsert_fields: [:title, :score], return_previous?: true)
  end

  describe "upserts" do
    test "an insert has no previous record and counts as a change" do
      post = upsert(%{id: Ash.UUID.generate(), title: "a", score: 1})

      assert {true, changed, nil} = meta(post)
      assert :title in changed
      assert :score in changed
      assert :updated_at in changed
    end

    test "an update reports the previous record and only the attributes that changed" do
      id = Ash.UUID.generate()
      upsert(%{id: id, title: "a", score: 1})

      post = upsert(%{id: id, title: "a", score: 2})

      assert {true, [:score, :updated_at], previous} = meta(post)
      assert previous.id == id
      assert previous.score == 1
      assert previous.title == "a"
      assert post.score == 2
    end

    test "an update that writes the same values only changes `updated_at`" do
      id = Ash.UUID.generate()
      first = upsert(%{id: id, title: "a", score: 1})
      Process.sleep(2)

      post = upsert(%{id: id, title: "a", score: 1})

      assert {true, [:updated_at], previous} = meta(post)
      assert previous.score == 1
      assert previous.updated_at == first.updated_at
      assert DateTime.after?(post.updated_at, first.updated_at)

      refute Ash.Resource.changed?(post, except: [:updated_at])
      refute Ash.Resource.changed?(post, only: [:title, :score])
    end

    test "an upsert skipped by its condition is not a change" do
      id = Ash.UUID.generate()
      upsert(%{id: id, title: "a", score: 1})

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{id: id, title: "b", score: 1})
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title],
          upsert_condition: Ash.Expr.expr(score != upsert_conflict(:score)),
          return_skipped_upsert?: true,
          return_previous?: true
        )

      assert Ash.Resource.get_metadata(post, :upsert_skipped)
      assert post.title == "a"
      assert {false, [], %{title: "a"}} = meta(post)
    end

    test "a case-only change to a ci_string is not a change to it, as Ash compares them" do
      id = Ash.UUID.generate()

      Post
      |> Ash.Changeset.for_create(:create, %{id: id, title: "a", category: "foo"})
      |> Ash.create!()

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{id: id, title: "a", category: "FOO"})
        |> Ash.create!(upsert?: true, upsert_fields: [:category], return_previous?: true)

      assert to_string(post.category) == "FOO"
      assert {true, [:updated_at], previous} = meta(post)
      assert to_string(previous.category) == "foo"
    end

    test "without the context, no metadata is returned" do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "a"})
        |> Ash.create!(upsert?: true, upsert_fields: [:title])

      assert {nil, nil, nil} = meta(post)
    end

    test "bulk upserts report per record" do
      existing = upsert(%{id: Ash.UUID.generate(), title: "a", score: 1})
      unchanged = upsert(%{id: Ash.UUID.generate(), title: "b", score: 1})
      new_id = Ash.UUID.generate()

      %Ash.BulkResult{records: records, status: :success} =
        Ash.bulk_create!(
          [
            %{id: existing.id, title: "a2", score: 1},
            %{id: unchanged.id, title: "b", score: 1},
            %{id: new_id, title: "c", score: 1}
          ],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title, :score],
          return_records?: true,
          return_previous?: true
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert {true, [:title, :updated_at], %{title: "a"}} = meta(by_id[existing.id])
      # Rewritten with the same values: only `updated_at` changed.
      assert {true, [:updated_at], %{title: "b"}} = meta(by_id[unchanged.id])
      refute Ash.Resource.changed?(by_id[unchanged.id], except: [:updated_at])
      assert {true, _, nil} = meta(by_id[new_id])
    end
  end

  describe "updates" do
    setup do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "a", score: 1})
        |> Ash.create!()

      %{post: post}
    end

    test "a single update reports the stored previous values", %{post: post} do
      # Change the row behind the record's back: the previous record is what was stored,
      # not the (stale) data the changeset was built from.
      AshPostgres.TestRepo.query!("UPDATE posts SET score = 5 WHERE id = $1", [
        Ecto.UUID.dump!(post.id)
      ])

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{title: "b"})
        |> Ash.update!(return_previous?: true)

      assert {true, [:title, :updated_at], previous} = meta(updated)
      assert previous.title == "a"
      assert previous.score == 5
    end

    test "an atomic update with the same value is not a change", %{post: post} do
      updated =
        post
        |> Ash.Changeset.for_update(:atomic_update, %{score: 1})
        |> Ash.update!(return_previous?: true)

      assert {false, [], %{score: 1}} = meta(updated)
    end

    test "an update that selects some fields still compares all of them", %{post: post} do
      updated =
        post
        |> Ash.Changeset.for_update(:atomic_update, %{score: 3})
        |> Ash.Changeset.select([:score])
        |> Ash.update!(return_previous?: true)

      assert {true, [:score, :updated_at], previous} = meta(updated)
      assert previous.id == post.id
      assert previous.score == 1
    end

    test "an atomic update with an expression reports the previous value", %{post: post} do
      updated =
        post
        |> Ash.Changeset.new()
        |> Ash.Changeset.atomic_update(:score, Ash.Expr.expr(score + 10))
        |> Ash.Changeset.for_update(:atomic_update, %{})
        |> Ash.update!(return_previous?: true)

      assert updated.score == 11
      assert {true, [:score, :updated_at], %{score: 1}} = meta(updated)
    end

    test "an atomic bulk update of a query reports per record", %{post: post} do
      other =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "z", score: 2})
        |> Ash.create!()

      %Ash.BulkResult{records: records} =
        Post
        |> Ash.Query.filter(id in ^[post.id, other.id])
        |> Ash.bulk_update!(:atomic_update, %{score: 2},
          strategy: :atomic,
          return_records?: true,
          return_previous?: true
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert {true, [:score, :updated_at], %{score: 1}} = meta(by_id[post.id])
      assert {false, [], %{score: 2}} = meta(by_id[other.id])
    end

    test "a bulk update of a list reports per record", %{post: post} do
      other =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "z", score: 2})
        |> Ash.create!()

      %Ash.BulkResult{records: records} =
        Ash.bulk_update!([post, other], :update, %{score: 2},
          strategy: :stream,
          return_records?: true,
          return_previous?: true
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert {true, [:score, :updated_at], %{score: 1}} = meta(by_id[post.id])
      assert {false, [], %{score: 2}} = meta(by_id[other.id])
    end
  end

  describe "only touching updated_at when values change" do
    # An update only touches `updated_at` when a value changes: Ash renders the update default
    # as `CASE WHEN <new> IS DISTINCT FROM <old> THEN now ELSE updated_at END`.
    test "an update with the same values leaves updated_at alone" do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "a", score: 1})
        |> Ash.create!()

      Process.sleep(2)

      updated =
        post
        |> Ash.Changeset.for_update(:atomic_update, %{score: 1})
        |> Ash.update!(return_previous?: true)

      assert updated.updated_at == post.updated_at
      assert {false, [], _} = meta(updated)

      %Ash.BulkResult{records: [bulk_updated]} =
        Post
        |> Ash.Query.filter(id == ^post.id)
        |> Ash.bulk_update!(:atomic_update, %{score: 1},
          strategy: :atomic,
          return_records?: true,
          return_previous?: true
        )

      assert bulk_updated.updated_at == post.updated_at
      assert {false, [], _} = meta(bulk_updated)
      assert Ash.get!(Post, post.id).updated_at == post.updated_at

      changed =
        post
        |> Ash.Changeset.for_update(:atomic_update, %{score: 2})
        |> Ash.update!(return_previous?: true)

      assert DateTime.after?(changed.updated_at, post.updated_at)
      assert {true, [:score, :updated_at], _} = meta(changed)
    end

    # An upsert always sets its upsert fields and update defaults. To leave the row, and so
    # `updated_at`, alone when nothing would change, skip the upsert with an `upsert_condition`
    # comparing each upserted field to the incoming value. `is_distinct_from` treats two `nil`s
    # as equal and `nil` against a value as different, unlike `!=`.
    @upsert_if_changed Ash.Expr.expr(
                         is_distinct_from(title, upsert_conflict(:title)) or
                           is_distinct_from(score, upsert_conflict(:score))
                       )

    test "an upsert with an upsert_condition leaves updated_at alone when nothing changes" do
      id = Ash.UUID.generate()

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{id: id, title: "a", score: nil})
        |> Ash.create!()

      Process.sleep(2)

      upsert = fn attrs ->
        Post
        |> Ash.Changeset.for_create(:create, attrs)
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title, :score],
          upsert_condition: @upsert_if_changed,
          return_skipped_upsert?: true,
          return_previous?: true
        )
      end

      unchanged = upsert.(%{id: id, title: "a", score: nil})

      assert Ash.Resource.get_metadata(unchanged, :upsert_skipped)
      assert unchanged.updated_at == post.updated_at
      assert Ash.get!(Post, id).updated_at == post.updated_at
      assert {false, [], _} = meta(unchanged)

      changed = upsert.(%{id: id, title: "a", score: 1})

      refute Ash.Resource.get_metadata(changed, :upsert_skipped)
      assert DateTime.after?(changed.updated_at, post.updated_at)
      assert {true, [:score, :updated_at], %{score: nil}} = meta(changed)
    end

    test "a bulk upsert with an upsert_condition only touches the rows that change" do
      same =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "a", score: 1})
        |> Ash.create!()

      different =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "b", score: 1})
        |> Ash.create!()

      Process.sleep(2)

      %Ash.BulkResult{records: records, status: :success} =
        Ash.bulk_create!(
          [
            %{id: same.id, title: "a", score: 1},
            %{id: different.id, title: "b", score: 2}
          ],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title, :score],
          upsert_condition: @upsert_if_changed,
          return_skipped_upsert?: true,
          return_records?: true,
          return_previous?: true
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert by_id[same.id].updated_at == same.updated_at
      assert {false, [], _} = meta(by_id[same.id])

      assert DateTime.after?(by_id[different.id].updated_at, different.updated_at)
      assert {true, [:score, :updated_at], %{score: 1}} = meta(by_id[different.id])
    end
  end

  describe "previous_fields" do
    setup do
      parent = self()
      handler = "previous-fields-sql-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ash_postgres, :test_repo, :query],
        fn _, _, %{query: query}, _ ->
          if String.contains?(query, "old.") do
            send(parent, {:previous_sql, query})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp previous_sql do
      assert_received {:previous_sql, sql}
      sql
    end

    # `score` (integer) and `stuff` (map, stored as jsonb) are compared by the database. The
    # custom `composite_point` type returns its old value, to be compared in Elixir.
    defp assert_compared_in_returning(sql, flagged, returned) do
      for column <- flagged do
        assert sql =~ ~s|(old."#{column}" IS DISTINCT FROM new."#{column}")|
      end

      for column <- returned do
        assert sql =~ ~r/old\."#{column}"(?! IS DISTINCT)/
      end
    end

    defp rich_post(attrs \\ %{}) do
      Post
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{title: "a", score: 1, stuff: %{"a" => 1}, composite_point: %{x: 1, y: 2}},
          attrs
        )
      )
      |> Ash.create!()
    end

    test "an update returns only the chosen previous values, and still reports every change" do
      post = rich_post()
      Process.sleep(2)

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{
          title: "b",
          score: 2,
          stuff: %{"a" => 2},
          composite_point: %{x: 3, y: 4}
        })
        |> Ash.update!(return_previous?: true, previous_fields: [:title])

      assert {true, changed, previous} = meta(updated)
      assert [:title, :score, :composite_point, :stuff, :updated_at] -- changed == []
      assert previous.title == "a"
      assert %Ash.NotLoaded{field: :score} = previous.score
      assert %Ash.NotLoaded{field: :stuff} = previous.stuff
      assert %Ash.NotLoaded{field: :composite_point} = previous.composite_point

      assert_compared_in_returning(previous_sql(), [:score, :stuff], [
        :title_column,
        :composite_point,
        :id
      ])
    end

    test "fields that did not change are not reported" do
      post = rich_post()

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{title: "b", stuff: %{"a" => 1}})
        |> Ash.update!(return_previous?: true, previous_fields: [:title])

      assert {true, [:title, :updated_at], %{title: "a"}} = meta(updated)
    end

    test "a bulk upsert compares the excluded fields in the database" do
      post = rich_post()
      Process.sleep(2)

      %Ash.BulkResult{records: [upserted], status: :success} =
        Ash.bulk_create!(
          [%{id: post.id, title: "a", score: 1, stuff: %{"a" => 2}}],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title, :score, :stuff],
          return_records?: true,
          return_previous?: true,
          previous_fields: {:all_except, [:stuff, :score]}
        )

      assert {true, [:stuff, :updated_at], previous} = meta(upserted)
      assert previous.title == "a"
      assert %Ash.NotLoaded{} = previous.stuff
      assert %Ash.NotLoaded{} = previous.score

      assert_compared_in_returning(previous_sql(), [:score, :stuff], [:title_column, :id])
    end

    test "an upsert that inserts has no previous record" do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{id: Ash.UUID.generate(), title: "a", score: nil})
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title, :score],
          return_previous?: true,
          previous_fields: [:title]
        )

      assert {true, changed, nil} = meta(post)
      assert [:id, :title, :score, :updated_at] -- changed == []
    end

    test "an atomic bulk update of a query compares the excluded fields in the database" do
      post = rich_post()
      other = rich_post(%{score: 5})

      %Ash.BulkResult{records: records, status: :success} =
        Post
        |> Ash.Query.filter(id in ^[post.id, other.id])
        |> Ash.bulk_update!(:update, %{score: 5},
          strategy: :atomic,
          return_records?: true,
          return_previous?: true,
          previous_fields: [:title]
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert {true, changed, %{title: "a", score: %Ash.NotLoaded{}}} = meta(by_id[post.id])
      assert :score in changed
      assert {false, [], %{title: "a", score: %Ash.NotLoaded{}}} = meta(by_id[other.id])

      assert_compared_in_returning(previous_sql(), [:score, :stuff], [
        :title_column,
        :composite_point,
        :id
      ])
    end

    test "update_many (a MERGE) compares the excluded fields in the database" do
      post = rich_post()
      other = rich_post()
      same = rich_post()

      %Ash.BulkResult{records: records, status: :success} =
        Ash.update_many!(
          [{post, %{score: 2}}, {other, %{stuff: %{"a" => 2}}}, {same, %{score: 1}}],
          Post,
          :update,
          strategy: :atomic,
          return_records?: true,
          return_previous?: true,
          previous_fields: [:title]
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert {true, changed, %{title: "a", score: %Ash.NotLoaded{}}} = meta(by_id[post.id])
      assert :score in changed
      refute :stuff in changed

      assert {true, changed, %{title: "a", stuff: %Ash.NotLoaded{}}} = meta(by_id[other.id])
      assert :stuff in changed
      refute :score in changed

      assert {false, [], %{title: "a"}} = meta(by_id[same.id])

      sql = previous_sql()
      assert sql =~ "MERGE"
      assert_compared_in_returning(sql, [:score, :stuff], [:title_column, :composite_point, :id])
    end

    test "previous_fields: [] returns only whether each column changed" do
      post = rich_post()

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{score: 2})
        |> Ash.update!(return_previous?: true, previous_fields: [])

      assert {true, changed, previous} = meta(updated)
      assert :score in changed
      refute :title in changed
      assert %Ash.NotLoaded{} = previous.title
      assert %Ash.NotLoaded{} = previous.id

      # Only the primary key and the custom type, compared in Elixir, give old values.
      assert_compared_in_returning(previous_sql(), [:score, :stuff, :title_column], [
        :composite_point,
        :id
      ])
    end

    test "select limits what is returned, not what is compared" do
      post = rich_post()

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{title: "b", composite_point: %{x: 5, y: 2}})
        |> Ash.Changeset.select([:id, :score])
        |> Ash.update!(return_previous?: true)

      assert {true, changed, previous} = meta(updated)
      assert :title in changed
      assert :composite_point in changed
      refute :score in changed
      assert previous.score == 1
      assert %Ash.NotLoaded{} = previous.title
      assert %Ash.NotLoaded{} = previous.composite_point

      sql = previous_sql()
      assert_compared_in_returning(sql, [:title_column, :stuff], [:score, :id])
      # A column not returned, whose type the database can't compare the way Ash does, is
      # compared as text.
      assert sql =~
               ~s|(old."composite_point"::text IS DISTINCT FROM new."composite_point"::text)|

      unchanged =
        Post
        |> Ash.get!(post.id)
        |> Ash.Changeset.for_update(:update, %{title: "b"})
        |> Ash.Changeset.select([:id])
        |> Ash.update!(return_previous?: true, previous_fields: [])

      assert {false, [], _} = meta(unchanged)
    end

    test "previous_fields can name fields the write doesn't return" do
      post = rich_post()

      for previous_fields <- [:all, [:title, :composite_point]] do
        updated =
          Post
          |> Ash.get!(post.id)
          |> Ash.Changeset.for_update(:update, %{title: "b", composite_point: %{x: 9, y: 9}})
          |> Ash.Changeset.select([:id])
          |> Ash.update!(return_previous?: true, previous_fields: previous_fields)

        assert {true, changed, previous} = meta(updated)
        assert :title in changed
        assert :composite_point in changed
        refute :score in changed
        assert previous.title == "a"
        assert previous.composite_point == %{x: 1, y: 2}

        # The old value, and whether it changed (the new value isn't returned to compare).
        sql = previous_sql()
        assert_compared_in_returning(sql, [:title_column], [:title_column, :id])

        assert sql =~
                 ~s|(old."composite_point"::text IS DISTINCT FROM new."composite_point"::text)|

        Post
        |> Ash.get!(post.id)
        |> Ash.Changeset.for_update(:update, %{title: "a", composite_point: %{x: 1, y: 2}})
        |> Ash.update!()

        flush_previous_sql()
      end

      %Ash.BulkResult{records: [upserted], status: :success} =
        Ash.bulk_create!([%{id: post.id, title: "u", score: 1}], Post, :create,
          upsert?: true,
          upsert_fields: [:title, :score],
          select: [:id],
          return_records?: true,
          return_previous?: true,
          previous_fields: [:title]
        )

      assert {true, changed, %{title: "a", score: %Ash.NotLoaded{}}} = meta(upserted)
      assert :title in changed
      assert previous_sql() =~ "INSERT"

      %Ash.BulkResult{records: [merged], status: :success} =
        Ash.update_many!([{Ash.get!(Post, post.id), %{title: "m"}}], Post, :update,
          strategy: :atomic,
          select: [:id],
          return_records?: true,
          return_previous?: true,
          previous_fields: [:title]
        )

      assert {true, changed, %{title: "u", score: %Ash.NotLoaded{}}} = meta(merged)
      assert :title in changed
      assert previous_sql() =~ "MERGE"
    end

    defp flush_previous_sql do
      receive do
        {:previous_sql, _} -> flush_previous_sql()
      after
        0 -> :ok
      end
    end

    test "a bulk upsert that selects some fields still compares all of them" do
      post = rich_post()
      other = rich_post()

      %Ash.BulkResult{records: records, status: :success} =
        Ash.bulk_create!(
          [%{id: post.id, title: "b", score: 1}, %{id: other.id, title: "a", score: 7}],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title, :score],
          select: [:id],
          return_records?: true,
          return_previous?: true,
          previous_fields: []
        )

      by_id = Map.new(records, &{&1.id, &1})
      assert {true, changed, _} = meta(by_id[post.id])
      assert :title in changed
      refute :score in changed
      assert {true, changed, _} = meta(by_id[other.id])
      assert :score in changed
      refute :title in changed

      sql = previous_sql()
      assert sql =~ "INSERT"
      assert_compared_in_returning(sql, [:title_column, :score], [:id])
    end

    test "update_many that selects some fields still compares all of them" do
      post = rich_post()

      %Ash.BulkResult{records: [record], status: :success} =
        Ash.update_many!([{post, %{title: "b"}}], Post, :update,
          strategy: :atomic,
          select: [:id],
          return_records?: true,
          return_previous?: true
        )

      assert {true, changed, previous} = meta(record)
      assert :title in changed
      assert %Ash.NotLoaded{} = previous.title

      sql = previous_sql()
      assert sql =~ "MERGE"
      assert_compared_in_returning(sql, [:title_column, :score], [:id])
    end

    test "a skipped upsert keeps only the chosen fields" do
      post = rich_post()

      skipped =
        Post
        |> Ash.Changeset.for_create(:create, %{id: post.id, title: "a", score: 1})
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title, :score],
          upsert_condition: Ash.Expr.expr(score != upsert_conflict(:score)),
          return_skipped_upsert?: true,
          return_previous?: true,
          previous_fields: [:score]
        )

      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert {false, [], %{score: 1, title: %Ash.NotLoaded{}}} = meta(skipped)
    end
  end

  describe "returning" do
    setup do
      parent = self()
      handler = "returning-sql-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ash_postgres, :test_repo, :query],
        fn _, _, %{query: query}, _ ->
          if String.contains?(query, "RETURNING") do
            send(parent, {:returning_sql, query})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp exprs do
      [
        jump: Ash.Expr.calc(score - previous(score), type: :integer),
        title_changed?: Ash.Expr.expr(title != previous(title)),
        inserted?: Ash.Expr.expr(is_nil(previous(id)))
      ]
    end

    defp returned(record), do: Ash.Resource.get_metadata(record, :returning)

    defp returning_sql do
      assert_received {:returning_sql, sql}
      sql
    end

    # The expressions are computed by the statement, from the old and new rows.
    defp assert_computed_in_returning(sql) do
      [_, returning] = String.split(sql, "RETURNING", parts: 2)
      assert returning =~ ~s|old."score"|
      assert returning =~ ~s|old."title_column"|
      assert returning =~ ~s|old."id"|
    end

    defp post(attrs \\ %{}) do
      Post
      |> Ash.Changeset.for_create(:create, Map.merge(%{title: "a", score: 1}, attrs))
      |> Ash.create!()
    end

    test "an update computes them in its RETURNING" do
      post = post()
      flush_sql()

      updated =
        post
        |> Ash.Changeset.for_update(:update, %{score: 9})
        |> Ash.update!(returning: exprs())

      assert returned(updated) == %{jump: 8, title_changed?: false, inserted?: false}
      assert_computed_in_returning(returning_sql())
      # They don't need `return_previous?`.
      assert Ash.Resource.get_metadata(updated, :previous_record) == nil
    end

    test "an atomic bulk update of a query computes them per record" do
      post = post()
      other = post(%{score: 5})
      flush_sql()

      %Ash.BulkResult{records: records, status: :success} =
        Post
        |> Ash.Query.filter(id in ^[post.id, other.id])
        |> Ash.bulk_update!(:update, %{},
          atomic_update: %{score: Ash.Expr.expr(score * 2)},
          strategy: :atomic,
          return_records?: true,
          returning: exprs()
        )

      by_id = Map.new(records, &{&1.id, &1})
      assert %{jump: 1} = returned(by_id[post.id])
      assert %{jump: 5} = returned(by_id[other.id])
      assert_computed_in_returning(returning_sql())
    end

    test "an upsert computes them in its RETURNING, with previous values nil when it inserts" do
      post = post()
      flush_sql()

      updated =
        Post
        |> Ash.Changeset.for_create(:create, %{id: post.id, title: "b", score: 4})
        |> Ash.create!(upsert?: true, upsert_fields: [:title, :score], returning: exprs())

      assert returned(updated) == %{jump: 3, title_changed?: true, inserted?: false}
      sql = returning_sql()
      assert sql =~ "INSERT"
      assert_computed_in_returning(sql)

      inserted =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "n", score: 2})
        |> Ash.create!(upsert?: true, upsert_fields: [:title, :score], returning: exprs())

      assert %{jump: nil, inserted?: true} = returned(inserted)
    end

    test "parameters in the expressions are numbered after the statement's own" do
      post = post()
      other = post(%{score: 10})

      %Ash.BulkResult{records: records, status: :success} =
        Ash.bulk_create!(
          [
            %{id: post.id, title: "b", score: 4},
            %{id: other.id, title: "z", score: 11},
            %{title: "new", score: 3}
          ],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title, :score],
          return_records?: true,
          returning: [
            big_jump?: Ash.Expr.expr(score - previous(score) > ^2),
            label: Ash.Expr.expr(^"was: " <> previous(title))
          ]
        )

      by_title = Map.new(records, &{&1.title, returned(&1)})
      assert by_title["b"] == %{big_jump?: true, label: "was: a"}
      assert by_title["z"] == %{big_jump?: false, label: "was: a"}
      assert by_title["new"] == %{big_jump?: nil, label: nil}
    end

    test "update_many (a MERGE) computes them in its RETURNING" do
      post = post()
      other = post(%{score: 5})
      flush_sql()

      %Ash.BulkResult{records: records, status: :success} =
        Ash.update_many!(
          [{post, %{score: 2}}, {other, %{title: "y"}}],
          Post,
          :update,
          strategy: :atomic,
          return_records?: true,
          returning: exprs() ++ [over: Ash.Expr.expr(score > ^3)]
        )

      by_id = Map.new(records, &{&1.id, &1})

      assert returned(by_id[post.id]) == %{
               jump: 1,
               title_changed?: false,
               inserted?: false,
               over: false
             }

      assert returned(by_id[other.id]) == %{
               jump: 0,
               title_changed?: true,
               inserted?: false,
               over: true
             }

      sql = returning_sql()
      assert sql =~ "MERGE"
      assert_computed_in_returning(sql)
    end

    test "records the write leaves as they were are evaluated in Elixir" do
      post = post()

      unchanged =
        post
        |> Ash.Changeset.for_update(:update, %{})
        |> Ash.update!(returning: exprs())

      assert returned(unchanged) == %{jump: 0, title_changed?: false, inserted?: false}

      skipped =
        Post
        |> Ash.Changeset.for_create(:create, %{id: post.id, title: "b", score: 4})
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title, :score],
          upsert_condition: Ash.Expr.expr(false),
          return_skipped_upsert?: true,
          returning: exprs()
        )

      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert returned(skipped) == %{jump: 0, title_changed?: false, inserted?: false}
    end

    test "a plain create has no previous values" do
      created =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "a", score: 1})
        |> Ash.create!(returning: exprs())

      assert returned(created) == %{jump: nil, title_changed?: nil, inserted?: true}
    end

    test "a result that reads a field the actor can't read is forbidden" do
      org =
        SecretOrg
        |> Ash.Changeset.for_create(:create, %{name: "a", department: "d1"})
        |> Ash.create!(authorize?: false)

      returning = [
        department_changed?: Ash.Expr.expr(department != previous(department)),
        name_changed?: Ash.Expr.expr(name != previous(name))
      ]

      updated =
        org
        |> Ash.Changeset.for_update(:update, %{name: "b", department: "d2"},
          actor: %{admin?: false}
        )
        |> Ash.update!(returning: returning)

      assert %{
               department_changed?: %Ash.ForbiddenField{},
               name_changed?: true
             } = returned(updated)

      updated =
        updated
        |> Ash.Changeset.for_update(:update, %{department: "d3"}, actor: %{admin?: true})
        |> Ash.update!(returning: returning)

      assert %{department_changed?: true, name_changed?: false} = returned(updated)
    end

    test "previous/1 can't be used outside of returning" do
      assert {:error, error} =
               Post
               |> Ash.Query.filter(previous(score) == 1)
               |> Ash.read()

      assert Exception.message(error) =~ "can only be used in the `returning` expressions"
    end

    defp flush_sql do
      receive do
        {:returning_sql, _} -> flush_sql()
      after
        0 -> :ok
      end
    end
  end

  describe "field policies" do
    @user %{admin?: false}
    @admin %{admin?: true}

    defp secret_org do
      SecretOrg
      |> Ash.Changeset.for_create(:create, %{name: "a", department: "d1"})
      |> Ash.create!(authorize?: false)
    end

    defp assert_department_hidden(org) do
      assert %Ash.ForbiddenField{field: :department} = org.department
      assert {true, [:name], previous} = meta(org)
      assert previous.name == "a"
      assert %Ash.ForbiddenField{field: :department} = previous.department
    end

    test "an update hides fields the actor can't read in the previous record" do
      secret_org()
      |> Ash.Changeset.for_update(:update, %{name: "b", department: "d2"}, actor: @user)
      |> Ash.update!(return_previous?: true)
      |> assert_department_hidden()
    end

    test "a bulk update hides fields the actor can't read in previous records" do
      org = secret_org()

      %Ash.BulkResult{records: [record]} =
        SecretOrg
        |> Ash.Query.filter(id == ^org.id)
        |> Ash.bulk_update!(:update, %{name: "b", department: "d2"},
          actor: @user,
          strategy: :atomic,
          return_records?: true,
          return_previous?: true
        )

      assert_department_hidden(record)
    end

    test "an upsert hides fields the actor can't read in previous records" do
      org = secret_org()

      %Ash.BulkResult{records: [record]} =
        Ash.bulk_create!([%{id: org.id, name: "b", department: "d2"}], SecretOrg, :create,
          actor: @user,
          upsert?: true,
          upsert_fields: [:name, :department],
          return_records?: true,
          return_previous?: true
        )

      assert_department_hidden(record)
    end

    test "an actor who can read the field sees its previous value" do
      org =
        secret_org()
        |> Ash.Changeset.for_update(:update, %{name: "b", department: "d2"}, actor: @admin)
        |> Ash.update!(return_previous?: true)

      assert {true, changed, previous} = meta(org)
      assert Enum.sort(changed) == [:department, :name]
      assert previous.department == "d1"
    end
  end

  describe "unsupported resources" do
    alias AshPostgres.Test.Temporal.Member

    test "temporal resources don't support it" do
      refute Ash.DataLayer.data_layer_can?(Member, :return_previous)
      assert Ash.DataLayer.data_layer_can?(Post, :return_previous)
    end

    test "asking for it on an unsupported resource is an error, before anything is written" do
      assert {:error,
              %Ash.Error.Invalid{
                errors: [%Ash.Error.Invalid.ReturnPreviousNotSupported{resource: Member}]
              }} =
               Member
               |> Ash.Changeset.for_create(:create, %{id: 1, email: "a@b.c"})
               |> Ash.create(upsert?: true, return_previous?: true)

      assert_raise Ash.Error.Invalid, ~r/does not support `return_previous\?`/, fn ->
        Ash.bulk_create([%{id: 1, email: "a@b.c"}], Member, :create,
          upsert?: true,
          upsert_fields: [:email],
          return_previous?: true
        )
      end
    end
  end
end

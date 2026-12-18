# SPDX-FileCopyrightText: 2024 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.PreviousValues do
  @moduledoc false
  # Reports, per written row, what it held before the write and which attributes the write
  # actually changed. Opt in with `return_previous?: true` on an update or upsert (single or
  # bulk), which Ash passes down as `return_previous?` in the changeset's private context.
  #
  # It reads the row as it was immediately before the write with PostgreSQL 18's
  # `RETURNING old.<col>`, in the same statement as the write: there is no extra round trip
  # and no window for a concurrent writer to change the row in between. For an
  # `INSERT ... ON CONFLICT DO UPDATE` that inserted, every `old` column is `NULL`.
  #
  # Returned records carry this metadata:
  #
  #   * `:previous_record` - the record as it was before the write, holding the same fields as
  #     the returned record (no calculations, aggregates or relationships), or `nil` if the
  #     write inserted it.
  #   * `:changed_attributes` - the attributes whose stored value differs from the previous
  #     record. For an insert, every returned attribute.
  #   * `:changed?` - whether `:changed_attributes` is non-empty.
  #
  # The metadata, and how values are compared, are shared with Ash's other data layers: see
  # `Ash.DataLayer.PreviousValues`.
  #
  # With `previous_fields`, the previous record only holds some attributes. For each other
  # returned column, `RETURNING` gives `(old.<col> IS DISTINCT FROM new.<col>)` instead of the
  # old value, so the write's changes are still known without returning the value (see
  # `plan/2`).

  @doc "Whether the changeset (or the first changeset of a batch) asks for previous values."
  defdelegate requested?(changeset), to: Ash.DataLayer.PreviousValues

  @doc "Whether previous values can be returned for this resource."
  def supported?(resource) do
    repo = AshPostgres.DataLayer.Info.repo(resource, :mutate)

    not Ash.Resource.Info.temporal?(resource) and
      (not function_exported?(repo, :min_pg_version, 0) or repo.min_pg_version().major >= 18)
  end

  @doc """
  Raises unless previous values can be returned for this resource. Ash checks
  `can?(resource, :return_previous)` before asking, so this only guards direct use.
  """
  def check!(resource, _repo) do
    if supported?(resource) do
      :ok
    else
      raise ArgumentError, """
      `return_previous?` is not supported for #{inspect(resource)}. It requires PostgreSQL 18 or \
      later (for `RETURNING old`), as declared by the repo's `min_pg_version/0`, and is not yet \
      supported for temporal resources.
      """
    end
  end

  # Storage types whose PostgreSQL equality matches `Ash.Type.equal?/3`, so the database can
  # compare their old and new values. `:map` is stored as `jsonb`. Others, such as geometric
  # types (whose `=` compares areas) or plain `json` (which has no `=`), return their old value
  # to be compared in Elixir.
  @db_comparable [
    :string,
    :ci_string,
    :citext,
    :integer,
    :bigint,
    :decimal,
    :float,
    :boolean,
    :uuid,
    :binary_id,
    :binary,
    :date,
    :time,
    :time_usec,
    :naive_datetime,
    :naive_datetime_usec,
    :utc_datetime,
    :utc_datetime_usec,
    :map
  ]

  @doc """
  Plans the previous values of a write, from the changeset's `previous_fields`:

    * `:keep` - the attributes the previous record holds.
    * `:flag_sources` - the columns for which `RETURNING` only gives whether the write changed
      them, `(old.<col> IS DISTINCT FROM new.<col>)`: those not kept, unless they are part of
      the primary key (which tells an inserted row apart, see `inserted?/2`), have a
      `migration_types` override, or have a storage type the database can't compare the way
      Ash does. The other columns give their old value.
  """
  def plan(resource, changeset) do
    keep = Ash.DataLayer.PreviousValues.previous_fields(changeset)
    pkey = Ash.Resource.Info.primary_key(resource)
    overridden = Keyword.keys(AshPostgres.DataLayer.Info.migration_types(resource))

    flag_sources =
      for attribute <- Ash.Resource.Info.attributes(resource),
          attribute.name not in keep,
          attribute.name not in pkey,
          attribute.name not in overridden,
          db_comparable?(Ash.Type.storage_type(attribute.type, attribute.constraints)),
          into: MapSet.new(),
          do: resource.__schema__(:field_source, attribute.name) || attribute.name

    %{keep: keep, flag_sources: flag_sources}
  end

  defp db_comparable?({:array, type}), do: db_comparable?(type)
  defp db_comparable?(type), do: type in @db_comparable

  @doc "Whether `RETURNING` gives only whether `source` changed (see `plan/2`)."
  def flag?(%{flag_sources: flag_sources}, source), do: MapSet.member?(flag_sources, source)

  @doc "The `RETURNING` expression for a column's previous value, or for whether it changed."
  def returning_sql(plan, source, quoted) do
    if flag?(plan, source) do
      "(old.#{quoted} IS DISTINCT FROM new.#{quoted})"
    else
      "old.#{quoted}"
    end
  end

  @doc """
  Puts the previous-values metadata on `record`, from the `RETURNING` values of its row's
  previous columns. `old_by_source` is a list of `{source, value}`, with a boolean value for
  each flagged column. `load` builds a record from `{source, value}` pairs.
  """
  def put_from_returning(record, resource, plan, old_by_source, load) do
    {flags, values} = Enum.split_with(old_by_source, fn {source, _} -> flag?(plan, source) end)
    previous = load.(values)

    previous =
      if inserted?(resource, Map.from_struct(previous)) do
        nil
      else
        previous
      end

    Ash.DataLayer.PreviousValues.put_metadata(record, previous,
      fields: Enum.map(values, fn {source, _} -> field_for_source(resource, source) end),
      changes:
        Map.new(flags, fn {source, changed?} -> {field_for_source(resource, source), changed?} end),
      keep: plan.keep
    )
  end

  defp field_for_source(resource, source) do
    Enum.find(resource.__schema__(:fields), source, fn field ->
      resource.__schema__(:field_source, field) == source
    end)
  end

  @doc """
  Puts the previous-values metadata on a record the write left as it was, keeping the
  attributes asked for. Takes a plan (see `plan/2`) or the changeset.
  """
  def put_unchanged(record, %{keep: keep}),
    do: Ash.DataLayer.PreviousValues.put_unchanged(record, keep: keep)

  def put_unchanged(record, changeset),
    do:
      Ash.DataLayer.PreviousValues.put_unchanged(record,
        keep: Ash.DataLayer.PreviousValues.previous_fields(changeset)
      )

  @doc """
  Whether a row of `old` values came from an inserted row: all of the primary key's previous
  values are `NULL`, which no stored row can have.
  """
  def inserted?(resource, old_values_by_field) do
    resource
    |> Ash.Resource.Info.primary_key()
    |> Enum.all?(&is_nil(Map.get(old_values_by_field, &1)))
  end
end

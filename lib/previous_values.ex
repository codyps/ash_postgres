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
  Plans the previous values of a write, from the changeset's `previous_fields` (by default, what
  the write returns) and the fields the write returns (`returned`, its select: `nil` for all).

  Every column is compared, whatever the write returns, so `:changed?` and
  `:changed_attributes` describe the whole row. Returns:

    * `:keep` - the attributes the previous record holds.
    * `:columns` - what `RETURNING` gives about the previous row, in order, as
      `{source, kind}`:
      * `:old` - the column's old value (`old.<col>`), for the primary key (which tells an
        inserted row apart, see `inserted?/2`) and the kept columns. A column the write returns
        is then compared in Elixir.
      * `:native` - whether the write changed the column, `old.<col> IS DISTINCT FROM new.<col>`,
        for a column that is not kept or not returned, when the database compares its type the
        way Ash does.
      * `:text` - the same, on the column's text representation, for other types the write
        doesn't return. This can report a change that Ash would not, but never misses one.
        Other types that the write returns but that are not kept give their old value, which is
        compared in Elixir.
  """
  def plan(resource, changeset, returned \\ nil) do
    keep = Ash.DataLayer.PreviousValues.previous_fields(changeset)
    pkey = Ash.Resource.Info.primary_key(resource)
    overridden = Keyword.keys(AshPostgres.DataLayer.Info.migration_types(resource))
    fields = Enum.filter(resource.__schema__(:fields), &Ash.Resource.Info.attribute(resource, &1))

    returned =
      case returned do
        nil -> fields
        returned -> Enum.uniq(List.wrap(returned) ++ pkey)
      end

    columns =
      Enum.flat_map(fields, fn name ->
        source = source(resource, name)
        attribute = Ash.Resource.Info.attribute(resource, name)

        comparable? =
          name not in overridden and
            db_comparable?(Ash.Type.storage_type(attribute.type, attribute.constraints))

        flag = if comparable?, do: :native, else: :text

        cond do
          name in pkey -> [{source, :old}]
          name in keep and name in returned -> [{source, :old}]
          name in keep -> [{source, :old}, {source, flag}]
          comparable? or name not in returned -> [{source, flag}]
          true -> [{source, :old}]
        end
      end)

    %{keep: keep, columns: columns}
  end

  defp source(resource, field), do: resource.__schema__(:field_source, field) || field

  defp db_comparable?({:array, type}), do: db_comparable?(type)
  defp db_comparable?(type), do: type in @db_comparable

  @doc "The `RETURNING` expression for a column of the plan (see `plan/3`)."
  def returning_sql({_source, :old}, quoted), do: "old.#{quoted}"

  def returning_sql({_source, :native}, quoted),
    do: "(old.#{quoted} IS DISTINCT FROM new.#{quoted})"

  def returning_sql({_source, :text}, quoted),
    do: "(old.#{quoted}::text IS DISTINCT FROM new.#{quoted}::text)"

  @doc """
  Puts the previous-values metadata on `record`, from what `RETURNING` gave for the plan's
  columns: a list of `{{source, kind}, value}` (see `plan/3`). `load` builds a record from
  `{source, value}` pairs.
  """
  def put_from_returning(record, resource, plan, returned, load) do
    {olds, flags} = Enum.split_with(returned, fn {{_source, kind}, _} -> kind == :old end)
    previous = load.(Enum.map(olds, fn {{source, _}, value} -> {source, value} end))

    previous =
      if inserted?(resource, Map.from_struct(previous)) do
        nil
      else
        previous
      end

    Ash.DataLayer.PreviousValues.put_metadata(record, previous,
      fields: Enum.map(olds, fn {{source, _}, _} -> field_for_source(resource, source) end),
      changes:
        Map.new(flags, fn {{source, _}, changed?} ->
          {field_for_source(resource, source), changed?}
        end),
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

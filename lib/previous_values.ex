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

  @doc """
  Puts the previous-values metadata on `record`. `previous` is the previous record, or `nil`
  when the row was inserted. `fields` are the attributes that both records hold.
  """
  defdelegate put_metadata(record, previous, fields), to: Ash.DataLayer.PreviousValues

  @doc "Puts the previous-values metadata on a record the write left as it was."
  defdelegate put_unchanged(record), to: Ash.DataLayer.PreviousValues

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

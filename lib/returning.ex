# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Returning do
  @moduledoc false
  # Computes a write's `returning` expressions (see `Ash.DataLayer.Returning`) in its
  # `RETURNING` clause. A field there is the row after the write, and `previous(field)` is
  # rendered as `old."column"`, which needs PostgreSQL 18 (as `return_previous?` does).

  require Ecto.Query

  @doc "The changeset's `returning` expressions, or `nil` if it asks for none."
  def requested(changeset, resource, repo) do
    if Ash.DataLayer.Returning.requested?(changeset) do
      AshPostgres.PreviousValues.check!(resource, repo)

      case Ash.DataLayer.Returning.requested(changeset) do
        [] -> nil
        specs -> specs
      end
    end
  end

  @doc """
  One dynamic per expression, built against `query`'s bindings (its root is the written row).
  Returns `{%{name => dynamic}, query}`.
  """
  def dynamics(query, specs) do
    bindings = Map.put(query.__ash_bindings__, :location, :select)

    Enum.reduce(specs, {%{}, query}, fn spec, {dynamics, query} ->
      expression =
        if spec.type do
          {:ok, expression} =
            Ash.Query.Function.Type.new([spec.expression, spec.type, spec.constraints])

          expression
        else
          spec.expression
        end

      type = if spec.type, do: {spec.type, spec.constraints}

      {dynamic, acc} =
        AshSql.Expr.dynamic_expr(
          query,
          expression,
          bindings,
          false,
          type,
          %AshSql.Expr.ExprInfo{}
        )

      {Map.put(dynamics, spec.name, dynamic), AshSql.Expr.merge_accumulator(query, acc)}
    end)
  end

  @doc "Puts the values read from `RETURNING` (a map of name to value) on the record."
  def put(record, specs, values) do
    Ash.DataLayer.Returning.put(
      record,
      specs,
      Ash.DataLayer.Returning.cast_stored(specs, values)
    )
  end

  @doc """
  Appends the `returning` expressions `specs` to a hand-built `RETURNING` clause (see `render/6`)
  and records them in `returning_fields`, from where `AshPostgres.Merge.load_returned_rows/5`
  reads their values (the row's last columns). Returns
  `{returning_sql, returning_fields, params}`.
  """
  def add_to_returning(
        returning_sql,
        returning_fields,
        _repo,
        _resource,
        _source,
        _alias,
        specs,
        _counter
      )
      when is_nil(returning_fields) or specs in [nil, []],
      do: {returning_sql, returning_fields, []}

  def add_to_returning(
        returning_sql,
        returning_fields,
        repo,
        resource,
        source,
        alias,
        specs,
        counter
      ) do
    {columns, params, _counter} = render(repo, resource, source, alias, specs, counter)

    {returning_sql <> ", " <> Enum.map_join(columns, ", ", &elem(&1, 1)),
     Map.put(returning_fields, :returning, specs), params}
  end

  @doc """
  Renders `dynamics` as the SQL of a `RETURNING` list, for statements built by hand (upserts and
  `MERGE`), where `alias` is the written table's alias. Parameters are numbered from `counter`.
  Returns `{[{name, sql}], params, counter}`.
  """
  def render(repo, resource, {table, prefix}, alias, specs, counter) do
    query =
      Ecto.Query.from(row in {table, resource}, as: ^0)
      |> Map.put(:prefix, prefix)
      |> AshSql.Bindings.default_bindings(resource, AshPostgres.SqlImplementation)

    {dynamics, query} = dynamics(query, specs)
    query = Map.delete(query, :__ash_bindings__)

    # One query per expression, so each renders as exactly one column, with its parameters
    # numbered after the previous one's.
    {columns, {params, counter}} =
      Enum.map_reduce(specs, {[], counter}, fn spec, {params, counter} ->
        {sql, expression_params} =
          repo.to_sql(
            :all,
            Ecto.Query.select(query, [], ^%{value: Map.fetch!(dynamics, spec.name)}),
            counter: counter
          )

        {select, query_alias} = split_select(sql)

        select =
          if query_alias == alias do
            select
          else
            Regex.replace(~r/(?<![\w"])#{Regex.escape(query_alias)}\./, select, "#{alias}.")
          end

        {{spec.name, select}, {[expression_params | params], counter + length(expression_params)}}
      end)

    {columns, params |> Enum.reverse() |> Enum.concat(), counter}
  end

  # "SELECT <expression> FROM "table" AS t0" -> {"<expression>", "t0"}
  defp split_select("SELECT " <> rest = sql) do
    case Regex.run(~r/\A(.*) FROM .+ AS ([a-z0-9_]+)\z/s, rest) do
      [_, select, alias] -> {select, alias}
      _ -> raise "Unexpected SQL for `returning` expressions: #{sql}"
    end
  end
end

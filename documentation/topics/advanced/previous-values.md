<!--
SPDX-FileCopyrightText: 2020 Zach Daniel

SPDX-License-Identifier: MIT
-->

# Previous values and change detection

An update or upsert can report, for each record it returns, what the record held before the write and whether the write actually changed it. Ask for it with the `return_previous?: true` option:

```elixir
post =
  post
  |> Ash.Changeset.for_update(:update, %{title: "new"})
  |> Ash.update!(return_previous?: true)

Ash.Resource.get_metadata(post, :changed?)
# => true
Ash.Resource.get_metadata(post, :changed_attributes)
# => [:title]
Ash.Resource.get_metadata(post, :previous_record).title
# => "old"
```

The same option works for `Ash.create/2` with `upsert?: true`, `Ash.bulk_create/4` with `upsert?: true`, `Ash.bulk_update/4` (with any strategy) and `Ash.update_many/4`. Bulk actions need `return_records?: true`. A create that is not an upsert has no previous values, and its records carry none of this metadata.

## Metadata

- `:previous_record` is the record as it was immediately before the write. It holds the same attributes as the returned record (or those chosen with `previous_fields`, see below), with no calculations, aggregates or relationships loaded. It is `nil` when an upsert inserted the record.
- `:changed_attributes` lists the attributes whose value differs from the previous record. For an inserted record, it lists every returned attribute.
- `:changed?` is `true` when `:changed_attributes` is not empty. `Ash.Resource.changed?/2` answers the same question for chosen attributes, with `only:` or `except:`.

Field policies apply to this metadata as they apply to the returned record. An attribute the actor can't read is an `%Ash.ForbiddenField{}` in `:previous_record` too, and is left out of `:changed_attributes`. `:changed?` still describes the whole write, so it is `true` when only a hidden attribute changed.

A write that changes nothing still has this metadata: an upsert skipped by its `upsert_condition` (returned with `return_skipped_upsert?: true`), or an update with no changes, reports itself as its own previous record, with `changed?: false`.

## Choosing the previous fields

By default the previous record holds the attributes the write returns: those in its `select` and the primary key, or all of them without a `select`. To choose others, pass `previous_fields`: a list of attributes, `{:all_except, attributes}`, or `:all` (`:selected` asks for the default). The attributes not chosen are `%Ash.NotLoaded{}` in the previous record.

```elixir
post
|> Ash.Changeset.for_update(:update, %{title: "new", body: new_body})
|> Ash.update!(return_previous?: true, previous_fields: {:all_except, [:body]})
```

This only limits what is returned. `:changed_attributes` and `:changed?` still cover every attribute: for an attribute left out, the statement returns `old.<column> IS DISTINCT FROM new.<column>`, a single boolean, instead of its old value. So a large column can be left out without losing track of whether it changed. The same goes for attributes the write's `select` leaves out: `select` limits what is returned, not what is compared. If `previous_fields` names an attribute the write doesn't select, the statement returns both its old value and whether it changed, since the new value isn't there to compare with.

To learn only whether, and what, a write changed, pass `previous_fields: []`, and `select` only the fields you need:

```elixir
post
|> Ash.Changeset.for_update(:update, %{title: "new"})
|> Ash.Changeset.select([:id])
|> Ash.update!(return_previous?: true, previous_fields: [])
|> Ash.Resource.changed?()
```

PostgreSQL compares a left-out attribute when its equality matches Ash's: strings (including `citext`), numbers, booleans, UUIDs, dates and times, binaries, maps (stored as `jsonb`) and arrays of these. For any other type, such as a custom type or one with a `migration_types` override, the old value is still read and compared in Elixir, then left out of the previous record. If the write doesn't return the attribute, its old and new values are compared as text in the database instead, `old.<column>::text IS DISTINCT FROM new.<column>::text`: this can report a change that Ash wouldn't (for example, the same value written in a different form), but never misses one. The primary key's old value is always read, to tell an inserted row apart.

## Computing in `RETURNING` with `previous/1`

To get a value derived from the old and new rows without sending the previous record back to Elixir, pass `returning`. It names expressions that the statement computes in its `RETURNING` clause. In them, a field is the new value and `previous(field)` is the old one, rendered as `old.<column>`. For an upsert that inserts, `previous(field)` is `nil`. The results are in the record's `:returning` metadata.

```elixir
post =
  post
  |> Ash.Changeset.for_update(:update, %{score: 9})
  |> Ash.update!(
    returning: [
      jump: calc(score - previous(score), type: :integer),
      title_changed?: expr(title != previous(title))
    ]
  )

Ash.Resource.get_metadata(post, :returning)
# => %{jump: 8, title_changed?: false}
```

This is independent of `return_previous?`, and works for updates (including atomic bulk updates of a query), upserts (single and bulk) and `Ash.update_many/4`. Expressions can reference only the resource's own attributes, not relationships, aggregates or calculations. Some records are never written: a skipped upsert, an update with no changes, or a plain insert. For these, the expressions are evaluated in Elixir, with `previous(field)` equal to `field`, or `nil` for an insert. A result that reads an attribute the actor can't read, by field policies, is an `%Ash.ForbiddenField{}`. `previous/1` can't be used anywhere else, such as in a filter. See `Ash.DataLayer.Returning`.

## Only touching `updated_at` when something changes

An update already only touches `updated_at` (and other update defaults) when a value it writes differs from the stored one: Ash renders the default as `CASE WHEN <new> IS DISTINCT FROM <old> THEN <now> ELSE updated_at END`.

An upsert that takes its `DO UPDATE` branch always writes its `upsert_fields` and update defaults. To leave the row, and so `updated_at`, alone when nothing would change, skip the upsert with an `upsert_condition` that compares each upserted field to the incoming value:

```elixir
Ash.bulk_create!(rows, MyApp.Post, :create,
  upsert?: true,
  upsert_fields: [:title, :score],
  upsert_condition:
    expr(
      is_distinct_from(title, upsert_conflict(:title)) or
        is_distinct_from(score, upsert_conflict(:score))
    ),
  return_skipped_upsert?: true,
  return_records?: true,
  return_previous?: true
)
```

This becomes the `WHERE` of `ON CONFLICT ... DO UPDATE`, so rows whose values already match are not written at all. Use `is_distinct_from/2` rather than `!=`, so that a change to or from `nil` counts. With `return_skipped_upsert?: true` the skipped records are returned too, tagged `:upsert_skipped`, and with `return_previous?: true` they report `changed?: false`.

## How it works

The previous values come from PostgreSQL 18's `RETURNING old.<column>`, in the same statement as the write. There is no extra query, and no window in which a concurrent write could change the row between the read and the write. For the same reason, the previous record is what was stored, even if the record the changeset was built from is stale.

Values are compared in Elixir with the attribute type's own equality (`Ash.Type.equal?/3`), the same way as on Ash's other data layers (see `Ash.DataLayer.PreviousValues`). For example, a case-only change to a `:ci_string` attribute is not a change.

Every attribute is compared, including update defaults such as `updated_at`. An update only sets `updated_at` when another value changes, but an upsert that takes its `DO UPDATE` branch always sets it, so an upsert with the same values reports `changed?: true` with `changed_attributes: [:updated_at]`. To ask whether anything else changed, use `Ash.Resource.changed?/2`:

```elixir
Ash.Resource.changed?(post, except: [:updated_at])
Ash.Resource.changed?(post, only: [:title, :score])
```

To avoid writing such rows at all, use an `upsert_condition` as shown above.

## Limitations

- Requires PostgreSQL 18 or later, as declared by your repo's `min_pg_version/0`, and is not yet supported for temporal resources. `Ash.DataLayer.data_layer_can?(resource, :return_previous)` tells whether a resource supports it. Asking for it on one that doesn't fails with `Ash.Error.Invalid.ReturnPreviousNotSupported` before anything is written. The same applies to `returning` (`:returning`, `Ash.Error.Invalid.ReturningNotSupported`).
- Returning both the new and the previous values doubles the size of each returned row. Use `previous_fields` to return fewer previous values.

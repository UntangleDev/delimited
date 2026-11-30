defmodule Delimited.Embed do
  @moduledoc false

  # Expands an embedded schema into its parent's own fields.
  #
  # An embed is resolved when the parent schema compiles, not when a file is
  # read: the embedded schema's fields are copied into the parent with their
  # headers prefixed, or their positions shifted, and what remains at runtime is
  # an ordinary flat list of fields. Everything already built on that list —
  # header matching, position overlap checks, `Delimited.headers/1` — therefore
  # keeps working without knowing embeds exist.
  #
  # What the flat list cannot express is the shape of the row that comes back,
  # so the parent also keeps a tree. The tree flattens in exactly the order the
  # field list is built, which is what lets the reader hand out values by
  # walking both together, with no index to keep in step.

  alias Delimited.Dialect
  alias Delimited.Error
  alias Delimited.Field

  @typedoc """
  One node of a schema's shape.

  `{:field, field}` is a column. `{:one, ...}` is an embedded schema, and
  `{:many, ...}` is the same schema repeated a declared number of times, its
  copies already materialised with their own headers or positions.
  """
  @type element ::
          {:field, Field.t()}
          | {:one, atom(), module(), boolean(), [element()]}
          | {:many, atom(), module(), boolean(), [[element()]]}

  @options [:prefix, :at, :count, :stride, :required]

  @allowed_options %{
    {:one, :delimited} => [:prefix, :required],
    {:many, :delimited} => [:prefix, :count, :required],
    {:one, :fixed} => [:at, :required],
    {:many, :fixed} => [:at, :count, :stride, :required]
  }

  @doc """
  Expands one declared embed into a node of the parent's shape.
  """
  @spec expand!(module(), :one | :many, atom(), module(), keyword(), Dialect.t()) :: element()
  def expand!(parent, kind, name, embedded, opts, %Dialect{} = dialect) do
    check_options!(parent, kind, name, opts, dialect)
    check_embeddable!(parent, name, embedded, dialect)

    shape = embedded.__delimited__(:shape)
    required? = required!(parent, name, opts)

    case kind do
      :one -> {:one, name, embedded, required?, place(parent, name, shape, opts, dialect, 1)}
      :many -> {:many, name, embedded, required?, groups(parent, name, shape, opts, dialect)}
    end
  end

  @doc """
  Returns a shape's fields, in the order the file holds them.
  """
  @spec flatten([element()]) :: [Field.t()]
  def flatten(shape) do
    Enum.flat_map(shape, fn
      {:field, field} -> [field]
      {:one, _name, _module, _required?, children} -> flatten(children)
      {:many, _name, _module, _required?, groups} -> Enum.flat_map(groups, &flatten/1)
    end)
  end

  @typedoc "The per-field read result passed into `build/4`."
  @type outcome ::
          {:ok, term()}
          | {:absent, term(), Error.t() | nil}
          | {:error, Error.t()}

  @doc """
  Builds a row from the per-field read outcomes, in the order they were read.

  An embed whose every column is absent is itself absent, recursively, because
  a group of empty columns is how a file says a group is not there. A field's
  non-nil `:default` counts as a value, so a non-nil default inside an embed
  keeps that embed present. Child `required: true` errors apply only when the
  enclosing embed is present.
  """
  @spec build([element()], [outcome()], module(), pos_integer()) ::
          {:ok, struct()} | {:error, [Error.t()]}
  def build(shape, outcomes, schema, line) do
    {pairs, _rest, errors, _present?} = assemble(shape, outcomes, schema, line, [])

    case errors do
      [] -> {:ok, struct!(schema, pairs)}
      errors -> {:error, Enum.reverse(errors)}
    end
  end

  defp assemble(shape, outcomes, schema, line, errors) do
    Enum.reduce(shape, {[], outcomes, errors, false}, &assemble_one(&1, &2, schema, line))
  end

  defp assemble_one(
         {:field, field},
         {pairs, [{:ok, value} | rest], errors, present?},
         _schema,
         _line
       ) do
    {[{field.name, value} | pairs], rest, errors, present? or not is_nil(value)}
  end

  defp assemble_one(
         {:field, field},
         {pairs, [{:absent, default, nil} | rest], errors, present?},
         _schema,
         _line
       ) do
    {[{field.name, default} | pairs], rest, errors, present? or not is_nil(default)}
  end

  defp assemble_one(
         {:field, field},
         {pairs, [{:absent, default, %Error{} = error} | rest], errors, present?},
         _schema,
         _line
       ) do
    {[{field.name, default} | pairs], rest, [error | errors], present?}
  end

  defp assemble_one(
         {:field, field},
         {pairs, [{:error, %Error{} = error} | rest], errors, _present?},
         _schema,
         _line
       ) do
    {[{field.name, nil} | pairs], rest, [error | errors], true}
  end

  defp assemble_one(
         {:one, name, module, required?, children},
         {pairs, outcomes, errors, present?},
         schema,
         line
       ) do
    {value, rest, child_errors, child_present?} =
      embedded(children, module, outcomes, schema, name, required?, line)

    {[{name, value} | pairs], rest, child_errors ++ errors, present? or child_present?}
  end

  defp assemble_one(
         {:many, name, module, required?, groups},
         {pairs, outcomes, errors, present?},
         schema,
         line
       ) do
    {copies, rest, errors, any_present?} =
      Enum.reduce(groups, {[], outcomes, errors, false}, fn children,
                                                            {copies, unread, acc_errors, any?} ->
        {value, next, child_errors, child_present?} =
          embedded(children, module, unread, schema, name, required?, line)

        {[value | copies], next, child_errors ++ acc_errors, any? or child_present?}
      end)

    {[{name, Enum.reverse(copies)} | pairs], rest, errors, present? or any_present?}
  end

  defp embedded(children, module, outcomes, schema, name, required?, line) do
    {pairs, rest, child_errors, present?} = assemble(children, outcomes, schema, line, [])

    if present? do
      value = if child_errors == [], do: struct!(module, pairs), else: nil
      {value, rest, child_errors, true}
    else
      # When every leaf in the embed is absent, child :required_field_missing
      # errors belong to an absent group and are discarded.
      {nil, rest, required_errors(schema, name, required?, line), false}
    end
  end

  defp required_errors(schema, name, true, line),
    do: [Error.new(:required_field_missing, schema: schema, field: name, line: line)]

  defp required_errors(_schema, _name, false, _line), do: []

  @doc """
  Takes the values a row holds, in the order the file wants them.

  An embed that is `nil` writes its columns blank, which is the counterpart of
  reading a blank group as `nil`. Values belonging to an absent embed are
  returned as `{field, :absent_embed, true}` so the writer skips child
  `required: true` checks while still checking that blank cells read back as
  absent.
  """
  @spec values([element()], term()) ::
          {:ok, [{Field.t(), term(), boolean()}]} | {:error, Error.t()}
  def values(shape, row) do
    case collect(shape, row, []) do
      %Error{} = error -> {:error, error}
      pairs -> {:ok, Enum.reverse(pairs)}
    end
  end

  defp collect(shape, row, pairs) do
    Enum.reduce_while(shape, pairs, fn element, pairs ->
      case take(element, row, pairs) do
        %Error{} = error -> {:halt, error}
        pairs -> {:cont, pairs}
      end
    end)
  end

  defp take({:field, field}, :absent, pairs), do: [{field, nil, true} | pairs]

  defp take({:field, field}, row, pairs) do
    case fetch(row, field.name) do
      {:ok, value} -> [{field, value, false} | pairs]
      :error -> Error.new(:missing_value, field: field.name)
    end
  end

  defp take({:one, _name, _module, _required?, children}, :absent, pairs) do
    collect(children, :absent, pairs)
  end

  defp take({:one, name, module, required?, children}, row, pairs) do
    case fetch(row, name) do
      {:ok, nil} when required? ->
        Error.new(:required_field_missing, field: name)

      {:ok, nil} ->
        collect(children, :absent, pairs)

      {:ok, embedded} when is_map(embedded) ->
        collect(children, embedded, pairs)

      {:ok, other} ->
        Error.new(:dump_failed,
          field: name,
          value: other,
          detail: "a #{inspect(module)} struct or a map with the same keys"
        )

      :error ->
        Error.new(:missing_value, field: name)
    end
  end

  defp take({:many, _name, _module, _required?, groups}, :absent, pairs) do
    Enum.reduce(groups, pairs, fn children, acc -> collect(children, :absent, acc) end)
  end

  defp take({:many, name, module, required?, groups}, row, pairs) do
    with {:ok, copies} <- fetch(row, name),
         {:ok, copies} <- fit(copies, length(groups), name) do
      groups
      |> Enum.zip(copies)
      |> Enum.reduce_while(pairs, &take_copy(&1, &2, name, module, required?))
    else
      :error -> Error.new(:missing_value, field: name)
      %Error{} = error -> error
    end
  end

  defp take_copy({_children, nil}, _pairs, name, _module, true) do
    {:halt, Error.new(:required_field_missing, field: name)}
  end

  defp take_copy({children, nil}, pairs, _name, _module, false) do
    {:cont, collect(children, :absent, pairs)}
  end

  defp take_copy({children, copy}, pairs, _name, _module, _required?) when is_map(copy) do
    case collect(children, copy, pairs) do
      %Error{} = error -> {:halt, error}
      pairs -> {:cont, pairs}
    end
  end

  defp take_copy({_children, other}, _pairs, name, module, _required?) do
    {:halt,
     Error.new(:dump_failed,
       field: name,
       value: other,
       detail: "a #{inspect(module)} struct or a map with the same keys"
     )}
  end

  # A row may hold fewer copies than the file has room for, and the rest are
  # written blank. It may not hold more: there would be nowhere to put them.
  defp fit(copies, count, _name) when is_list(copies) and length(copies) <= count,
    do: {:ok, copies ++ List.duplicate(nil, count - length(copies))}

  defp fit(copies, count, name) when is_list(copies),
    do:
      Error.new(:dump_failed,
        field: name,
        value: copies,
        detail: "at most #{count} of them, which is how many the schema declares"
      )

  defp fit(other, count, name),
    do:
      Error.new(:dump_failed,
        field: name,
        value: other,
        detail: "a list of at most #{count} rows"
      )

  defp fetch(row, name) when is_map(row), do: Map.fetch(row, name)
  defp fetch(_row, _name), do: :error

  defp groups(parent, name, shape, opts, dialect) do
    count = count!(parent, name, opts)
    stride = stride!(parent, name, shape, opts, dialect)
    origin = origin!(parent, name, opts, dialect)

    check_numbered_prefix!(parent, name, opts, count, dialect)

    Enum.map(1..count, fn index ->
      place(parent, name, shape, put_origin(opts, origin, stride, index), dialect, index)
    end)
  end

  defp put_origin(opts, origin, stride, index),
    do: Keyword.put(opts, :at, origin + (index - 1) * stride)

  # Under the delimited layout an embed is told apart by a prefix on its
  # headers; under the fixed layout there are no headers to prefix, so it is
  # told apart by where its bytes start.
  defp place(parent, name, shape, opts, %{layout: :fixed} = dialect, _index) do
    offset = at!(parent, name, opts) - 1

    map_fields(shape, dialect, &shift(&1, offset))
  end

  defp place(parent, name, shape, opts, dialect, index) do
    prefix = prefix!(parent, name, opts, index)

    map_fields(shape, dialect, &prepend(&1, prefix))
  end

  defp origin!(_parent, _name, _opts, %{layout: :delimited}), do: 1
  defp origin!(parent, name, opts, %{layout: :fixed}), do: at!(parent, name, opts)

  defp at!(parent, name, opts) do
    case Keyword.get(opts, :at, 1) do
      position when is_integer(position) and position >= 1 ->
        position

      other ->
        raise ArgumentError,
              "the :at of embed #{inspect(name)} in #{inspect(parent)} must be a positive " <>
                "starting byte position, counted the way a field's is, got: #{inspect(other)}. " <>
                "Pass a 1-based integer such as `at: 2`."
    end
  end

  defp required!(parent, name, opts) do
    case Keyword.get(opts, :required, false) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError,
              "the :required of embed #{inspect(name)} in #{inspect(parent)} must be true " <>
                "or false, got: #{inspect(other)}."
    end
  end

  defp map_fields(shape, dialect, function) do
    Enum.map(shape, fn
      {:field, field} ->
        {:field, function.(field)}

      {:one, name, module, required?, children} ->
        {:one, name, module, required?, map_fields(children, dialect, function)}

      {:many, name, module, required?, groups} ->
        {:many, name, module, required?, Enum.map(groups, &map_fields(&1, dialect, function))}
    end)
  end

  defp shift(%Field{at: {offset, length}} = field, by), do: %{field | at: {offset + by, length}}

  defp prepend(%Field{header: header} = field, prefix), do: %{field | header: prefix <> header}

  # A repeated group needs a different prefix per copy, or its columns would all
  # claim the same name.
  defp prefix!(parent, name, opts, index) do
    opts
    |> raw_prefix!(parent, name)
    |> String.replace("{n}", Integer.to_string(index))
  end

  defp raw_prefix!(opts, parent, name) do
    case Keyword.get(opts, :prefix, "") do
      prefix when is_binary(prefix) ->
        prefix

      other ->
        raise ArgumentError,
              "the :prefix of embed #{inspect(name)} in #{inspect(parent)} must be a string, " <>
                "got: #{inspect(other)}."
    end
  end

  # Every copy needs a header of its own, so a repeated group's prefix has to
  # say which copy it is.
  defp check_numbered_prefix!(_parent, _name, _opts, 1, _dialect), do: :ok
  defp check_numbered_prefix!(_parent, _name, _opts, _count, %{layout: :fixed}), do: :ok

  defp check_numbered_prefix!(parent, name, opts, _count, _dialect) do
    prefix = raw_prefix!(opts, parent, name)

    if String.contains?(prefix, "{n}") do
      :ok
    else
      raise ArgumentError,
            "the :prefix #{inspect(prefix)} of embeds_many #{inspect(name)} in " <>
              "#{inspect(parent)} does not hold {n}, so every copy would claim the same " <>
              "columns. Write it as \"item_{n}_\", where {n} becomes the copy's number."
    end
  end

  defp count!(parent, name, opts) do
    case Keyword.fetch(opts, :count) do
      {:ok, count} when is_integer(count) and count > 0 ->
        count

      _other ->
        raise ArgumentError,
              "embeds_many #{inspect(name)} in #{inspect(parent)} needs a positive :count. " <>
                "A row holds a fixed number of columns, so a repeated group has to say " <>
                "how many times it repeats."
    end
  end

  # The stride defaults to the width the embedded schema declares, which is what
  # a file repeating a block back to back does. A file that leaves a gap between
  # copies says so.
  defp stride!(_parent, _name, _shape, _opts, %{layout: :delimited}), do: 0

  defp stride!(parent, name, shape, opts, _dialect) do
    case Keyword.get(opts, :stride, width(shape)) do
      stride when is_integer(stride) and stride > 0 ->
        stride

      other ->
        raise ArgumentError,
              "the :stride of embeds_many #{inspect(name)} in #{inspect(parent)} must be a " <>
                "positive number of bytes, got: #{inspect(other)}"
    end
  end

  defp width(shape) do
    shape |> flatten() |> Enum.map(&Field.ends_at/1) |> Enum.max()
  end

  defp check_options!(parent, kind, name, opts, dialect) do
    if not Keyword.keyword?(opts) do
      raise ArgumentError,
            "expected options for embed #{inspect(name)} in #{inspect(parent)} to be a " <>
              "keyword list, got: #{inspect(opts)}."
    end

    allowed = Map.fetch!(@allowed_options, {kind, dialect.layout})
    keys = Keyword.keys(opts)

    case Enum.reject(keys, &(&1 in @options)) do
      [] ->
        check_applicable_options!(parent, kind, name, keys, allowed, dialect.layout)

      unknown ->
        raise ArgumentError,
              "unknown option#{if length(unknown) > 1, do: "s"} " <>
                "#{Enum.map_join(unknown, ", ", &inspect/1)} on embed #{inspect(name)} in " <>
                "#{inspect(parent)}. The options for #{embed_macro(kind)} under " <>
                "#{inspect(dialect.layout)} are #{inspect(allowed)}."
    end
  end

  defp check_applicable_options!(parent, kind, name, keys, allowed, layout) do
    case Enum.reject(keys, &(&1 in allowed)) do
      [] ->
        :ok

      inapplicable ->
        raise ArgumentError,
              "option#{if length(inapplicable) > 1, do: "s"} " <>
                "#{Enum.map_join(inapplicable, ", ", &inspect/1)} cannot be used on " <>
                "#{embed_macro(kind)} #{inspect(name)} in #{inspect(parent)} under layout " <>
                "#{inspect(layout)}. Allowed options here are #{inspect(allowed)}. Drop the " <>
                "option or use the matching embed kind and layout."
    end
  end

  defp embed_macro(:one), do: "embeds_one"
  defp embed_macro(:many), do: "embeds_many"

  defp check_embeddable!(parent, name, embedded, dialect) do
    Code.ensure_compiled!(embedded)

    if not function_exported?(embedded, :__delimited__, 1) do
      raise ArgumentError,
            "#{inspect(embedded)}, embedded as #{inspect(name)} in #{inspect(parent)}, is not " <>
              "a schema. Declare it with `use Delimited.Schema`."
    end

    check_layout!(parent, name, embedded, dialect)
  end

  defp check_layout!(parent, name, embedded, dialect) do
    embedded_layout = embedded.__delimited__(:dialect).layout

    if embedded_layout != dialect.layout do
      raise ArgumentError,
            "#{inspect(embedded)} is declared #{inspect(embedded_layout)} and is embedded as " <>
              "#{inspect(name)} in #{inspect(parent)}, which is #{inspect(dialect.layout)}. " <>
              "An embedded schema supplies the positions or the headers its parent uses, so " <>
              "the two must agree on which of those a field has."
    end
  end
end

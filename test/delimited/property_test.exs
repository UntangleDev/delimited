defmodule Delimited.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Delimited.Dialect
  alias Delimited.Encoder
  alias Delimited.Fixed
  alias Delimited.Parser
  alias Delimited.Test.Address
  alias Delimited.Test.Employee
  alias Delimited.Test.LineItem
  alias Delimited.Test.Order
  alias Delimited.Test.Payment

  defmodule TextRow do
    @moduledoc false
    use Delimited.Schema

    delimited_schema headers: false do
      field :value, :string
    end
  end

  # Characters chosen to land on the parser's decisions rather than around them:
  # the delimiter, the quote, both line breaks, and text on either side.
  @awkward ["a", "é", " ", ",", "\t", "\"", "\n", "\r", "\r\n", "'", "="]

  property "every row survives being written and read back" do
    check all(rows <- rows(), dialect <- dialect()) do
      encoded =
        rows
        |> Enum.map(&Encoder.row(&1, dialect))
        |> IO.iodata_to_binary()

      assert parse(encoded, dialect) == rows
    end
  end

  property "where the slices fall does not change what is read" do
    check all(rows <- rows(), size <- integer(1..8)) do
      dialect = Dialect.new!()
      encoded = rows |> Enum.map(&Encoder.row(&1, dialect)) |> IO.iodata_to_binary()

      assert parse_in_slices(encoded, size, dialect) == rows
    end
  end

  property "leading binary fragments parse the same however the input is sliced" do
    check all(fragment <- binary(max_length: 8), size <- integer(1..8)) do
      dialect = Dialect.new!()
      input = fragment <> "value\n"

      slices =
        input
        |> :binary.bin_to_list()
        |> Enum.chunk_every(size)
        |> Enum.map(&:binary.list_to_bin/1)

      assert parser_results(slices, dialect) == parser_results([input], dialect)
    end
  end

  property "every schema value survives being written and read back" do
    check all(employees <- list_of(employee(), max_length: 10)) do
      encoded =
        Employee |> Delimited.encode!(employees) |> Enum.to_list() |> IO.iodata_to_binary()

      assert Delimited.decode!(Employee, encoded) == employees
    end
  end

  property "the writer either preserves text under read options or refuses it" do
    check all(
            value <- one_of([constant(nil), cell()]),
            trim <- boolean(),
            nulls <- member_of([[], [""], ["", "N/A"]])
          ) do
      row = %TextRow{value: value}
      opts = [trim: trim, null: nulls]

      result =
        try do
          encoded = TextRow |> Delimited.encode!([row], opts) |> Enum.to_list()
          {:ok, IO.iodata_to_binary(encoded)}
        rescue
          error in Delimited.Error -> {:error, error}
        end

      case result do
        {:ok, encoded} -> assert Delimited.decode!(TextRow, encoded, opts) == [row]
        {:error, error} -> assert error.reason == :unrepresentable_value
      end
    end
  end

  property "the fixed framer reads the same records however the input is sliced" do
    check all(records <- list_of(fixed_record(), max_length: 6), size <- integer(1..8)) do
      for opts <- [[], [record_length: 12]] do
        input = Enum.join(records)
        dialect = Dialect.new!(:fixed, opts)

        assert frame_in_slices(input, size, dialect) ==
                 frame_in_slices(input, byte_size(input) + 1, dialect)
      end
    end
  end

  property "every fixed-width value survives being written and read back" do
    check all(payments <- list_of(payment(), max_length: 10)) do
      encoded = Payment |> Delimited.encode!(payments) |> Enum.to_list() |> IO.iodata_to_binary()

      assert Delimited.decode!(Payment, encoded) == payments
    end
  end

  property "every embedded value survives being written and read back" do
    check all(orders <- list_of(order(), max_length: 8)) do
      encoded = Order |> Delimited.encode!(orders) |> Enum.to_list() |> IO.iodata_to_binary()

      assert Delimited.decode!(Order, encoded) == orders
    end
  end

  property "every accepted enum term survives dump followed by cast" do
    check all(
            count <- integer(1..5),
            spellings <-
              uniq_list_of(string(:printable, min_length: 1, max_length: 8), length: count)
          ) do
      terms = Enum.take([:a, :b, :c, :d, :e], count)
      enum = Delimited.Type.validate!({:enum, Enum.zip(terms, spellings)})

      for term <- terms do
        assert {:ok, text} = Delimited.Type.dump(enum, term, [])
        assert Delimited.Type.cast(enum, IO.iodata_to_binary(text), []) == {:ok, term}
      end
    end
  end

  defp order do
    gen all(
          id <- one_of([nil, integer()]),
          billing <- one_of([constant(nil), address()]),
          shipping <- one_of([constant(nil), address()]),
          lines <- list_of(one_of([constant(nil), line_item()]), length: 2)
        ) do
      %Order{id: id, billing: billing, shipping: shipping, lines: lines}
    end
  end

  # A group holding nothing is written blank and read back as no group at all,
  # so a group that is meant to survive has to hold something. That rule is the
  # property rather than an inconvenience around it, which is why the generator
  # fills a group that came out empty instead of discarding it.
  defp address do
    gen all(
          street <- one_of([constant(nil), cell_text()]),
          city <- one_of([constant(nil), cell_text()]),
          fallback <- cell_text()
        ) do
      case {street, city} do
        {nil, nil} -> %Address{street: fallback, city: nil}
        {street, city} -> %Address{street: street, city: city}
      end
    end
  end

  defp line_item do
    gen all(
          sku <- one_of([constant(nil), cell_text()]),
          qty <- one_of([constant(nil), integer(0..9999)]),
          fallback <- integer(0..9999)
        ) do
      case {sku, qty} do
        {nil, nil} -> %LineItem{sku: nil, qty: fallback}
        {sku, qty} -> %LineItem{sku: sku, qty: qty}
      end
    end
  end

  defp cell_text do
    @awkward
    |> member_of()
    |> list_of(min_length: 1, max_length: 4)
    |> map(&Enum.join/1)
  end

  # Twelve bytes so that it frames identically as a line and as a block.
  defp fixed_record do
    map(list_of(member_of(["a", " ", "0", "é"]), length: 11), &(Enum.join(&1) <> "\n"))
  end

  defp payment do
    gen all(
          account <- padded_text(8),
          amount <- one_of([nil, integer(0..99_999_999)]),
          name <- padded_text(18),
          active <- one_of([nil, boolean()])
        ) do
      %Payment{record_type: "6", account: account, amount: amount, name: name, active: active}
    end
  end

  # What a space-padded field can hold and give back unchanged: no trailing
  # space, since padding is stripped, and not blank, since a blank field is how
  # the layout says "no value". Both are documented in Delimited.Field.
  defp padded_text(width) do
    @awkward
    |> Enum.reject(&(&1 in ["\n", "\r", "\r\n"]))
    |> member_of()
    |> list_of(max_length: 4)
    |> map(&Enum.join/1)
    |> filter(&(byte_size(&1) <= width and &1 == String.trim_trailing(&1, " ")))
    |> map(fn text -> if text == "", do: nil, else: text end)
  end

  defp frame_in_slices(input, size, dialect) do
    input
    |> :binary.bin_to_list()
    |> Enum.chunk_every(size)
    |> Enum.map(&:binary.list_to_bin/1)
    |> Fixed.stream(dialect)
    |> Enum.to_list()
  end

  defp rows do
    gen all(
          width <- integer(1..4),
          rows <- list_of(list_of(cell(), length: width), max_length: 5)
        ) do
      rows
    end
  end

  defp cell do
    @awkward
    |> member_of()
    |> list_of(max_length: 4)
    |> map(&Enum.join/1)
  end

  defp dialect do
    gen all(
          delimiter <- member_of([",", "\t", ";", "|"]),
          quote_char <- member_of(["\"", "'"]),
          newline <- member_of(["\n", "\r\n"]),
          quoting <- member_of([:as_needed, :always])
        ) do
      Dialect.new!(
        delimiter: delimiter,
        quote_char: quote_char,
        newline: newline,
        quoting: quoting
      )
    end
  end

  defp employee do
    gen all(
          id <- one_of([nil, integer()]),
          name <- filter(cell(), &(&1 != "")),
          department <- member_of([nil, :engineering, :sales]),
          hired_on <- one_of([nil, hire_date()]),
          salary <- one_of([nil, integer(0..1_000_000)]),
          active <- boolean()
        ) do
      %Employee{
        id: id,
        name: name,
        department: department,
        hired_on: hired_on,
        salary: salary,
        active: active
      }
    end
  end

  defp hire_date do
    map(integer(0..40_000), &Date.add(~D[1900-01-01], &1))
  end

  defp parse(encoded, dialect), do: parse_slices([encoded], dialect)

  defp parse_in_slices(encoded, size, dialect) do
    encoded
    |> :binary.bin_to_list()
    |> Enum.chunk_every(size)
    |> Enum.map(&:binary.list_to_bin/1)
    |> parse_slices(dialect)
  end

  defp parse_slices(slices, dialect) do
    slices
    |> Parser.stream(dialect)
    |> Enum.map(fn {:ok, {_line, cells}} -> cells end)
  end

  defp parser_results(slices, dialect), do: slices |> Parser.stream(dialect) |> Enum.to_list()
end

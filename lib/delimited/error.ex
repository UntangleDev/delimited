defmodule Delimited.Error do
  @moduledoc """
  The matchable error type used for format, value, and handled file failures.

  Match on `:reason`. Show `Exception.message/1` to a human. The reason is part
  of the public contract; the message text is not.

  The struct carries as much position information as the failing operation
  knows. A parse failure knows the line. A cast failure also knows the column,
  field, and offending value. A failure in a header row knows the line but not a
  column; `:missing_header_row` has no position because no row was read. Every
  position field is therefore nullable, and code that reports errors must
  tolerate `nil`.
  """

  @typedoc """
  Why the operation failed.

  Parsing:

    * `:unterminated_quote` - a quoted field was still open at the end of input.
    * `:unescaped_quote` - a character followed a closing quote where only a
      delimiter or a line break is allowed.

  Structure:

    * `:missing_header_row` - the input ended before a header row was read.
    * `:missing_header` - no column in the header row matches a declared field.
    * `:duplicate_header` - a column claimed by a field appears more than once.
    * `:extra_header` - a column is not claimed by any field, and the dialect
      was read with `on_extra_header: :error`.
    * `:row_length_mismatch` - a row holds a different number of cells than the
      header row, or than the schema declares when reading without headers.
    * `:record_too_short` - a fixed-width record ends before a declared field
      does. `:detail` holds `{expected, actual}` byte counts.
    * `:invalid_encoding` - a fixed-width field's bytes are not valid UTF-8,
      which usually means the positions are counted wrongly or the file is in
      another encoding.

  Values:

    * `:cast_failed` - a cell could not be read as the field's type.
    * `:required_field_missing` - a field declared `required: true` had no value.
    * `:dump_failed` - a value could not be written as the field's type.
    * `:missing_value` - a row being written holds no key for a field.
    * `:unrepresentable_value` - writing the value would change it or make it
      unreadable under the field's declared read options.
    * `:value_too_wide` - a value is wider than the fixed-width field that must
      hold it. `:detail` holds `{width, actual}` byte counts.

  Environment:

    * `:io_error` - opening, reading, writing, or closing the file failed.
      `:operation` identifies that operation, and `:detail` holds the POSIX
      reason.
  """
  @type reason ::
          :unterminated_quote
          | :unescaped_quote
          | :missing_header_row
          | :missing_header
          | :duplicate_header
          | :extra_header
          | :row_length_mismatch
          | :record_too_short
          | :invalid_encoding
          | :value_too_wide
          | :cast_failed
          | :required_field_missing
          | :dump_failed
          | :missing_value
          | :unrepresentable_value
          | :io_error

  @type t :: %__MODULE__{
          reason: reason(),
          schema: module() | nil,
          field: atom() | nil,
          header: String.t() | nil,
          line: pos_integer() | nil,
          column: pos_integer() | nil,
          value: term(),
          detail: term(),
          operation: :open | :read | :write | :close | nil,
          path: Path.t() | nil
        }

  defexception [
    :reason,
    :schema,
    :field,
    :header,
    :line,
    :column,
    :value,
    :detail,
    :operation,
    :path
  ]

  @doc false
  @spec new(reason(), keyword()) :: t()
  def new(reason, attributes \\ []) when is_atom(reason) and is_list(attributes) do
    struct!(__MODULE__, [{:reason, reason} | attributes])
  end

  @impl Exception
  def message(%__MODULE__{} = error) do
    location(error) <> describe(error)
  end

  defp location(error) do
    [
      error.path && "#{error.path}",
      error.line && "line #{error.line}",
      error.column && "column #{error.column}",
      error.field && "field #{inspect(error.field)}"
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      segments -> Enum.join(segments, ", ") <> ": "
    end
  end

  defp describe(%{reason: :unterminated_quote}) do
    "a quoted field is still open at the end of the input. " <>
      "Close the quote, or check whether the file was truncated."
  end

  defp describe(%{reason: :unescaped_quote}) do
    "a character follows a closing quote. Only a delimiter or a line break may " <>
      "follow one. Write a literal quote inside a quoted field as two quotes."
  end

  defp describe(%{reason: :missing_header_row}) do
    "the input ended before a header row was read. Supply a file with a header " <>
      "row, or read with `headers: false` to map columns by declaration order."
  end

  defp describe(%{reason: :missing_header, header: header}) do
    "the header row has no column named #{inspect(header)}. Add the column, set " <>
      "`:header` on the field to the name the file uses, or read with " <>
      "`on_missing_header: :ignore` to leave the field at its default."
  end

  defp describe(%{reason: :duplicate_header, header: header}) do
    "the header row holds #{inspect(header)} more than once, so the column a " <>
      "field reads from is ambiguous. Rename one of the columns."
  end

  defp describe(%{reason: :extra_header, header: header}) do
    "the header row holds #{inspect(header)}, which no field declares. Declare a " <>
      "field for it, or read with `on_extra_header: :ignore` to skip the column."
  end

  defp describe(%{reason: :row_length_mismatch, detail: {expected, actual}}) do
    "the row holds #{actual} cells where #{expected} are expected. Repair the " <>
      "row, or check that the dialect's delimiter matches the file."
  end

  defp describe(%{reason: :record_too_short, detail: {expected, actual}}) do
    "the record holds #{actual} bytes where #{expected} are expected. Check that " <>
      "the file is not truncated, and that its record length is the one declared."
  end

  defp describe(%{reason: :invalid_encoding, value: value}) do
    "the bytes #{inspect(value, binaries: :as_binaries)} are not valid UTF-8. Check " <>
      "that the field's declared positions are counted in bytes, and that the file " <>
      "is UTF-8 rather than another encoding."
  end

  defp describe(%{reason: :value_too_wide, value: value, detail: {width, actual}}) do
    "#{inspect(value)} needs #{actual} bytes and the field holds #{width}. Shorten " <>
      "the value, or widen the field if the file's specification allows it."
  end

  defp describe(%{reason: :cast_failed, value: value, detail: expected}) do
    "cannot read #{inspect(value)} as #{expected}. Correct the value, or declare " <>
      "the field with a type that accepts it."
  end

  defp describe(%{reason: :required_field_missing}) do
    "the field is required and has no value. Supply a value, or drop " <>
      "`required: true` from the field."
  end

  defp describe(%{reason: :dump_failed, value: value, detail: expected}) do
    "cannot write #{inspect(value)} as #{expected}. Correct the value in the row, " <>
      "or declare the field with a type that accepts it."
  end

  defp describe(%{reason: :missing_value}) do
    "the row holds no key for this field. Supply the key, using nil for an " <>
      "empty cell, or write rows of the schema's own struct."
  end

  defp describe(%{reason: :unrepresentable_value, value: value, detail: detail}) do
    "writing #{inspect(value)} would not preserve the value: #{detail}. Change the value, " <>
      "or change the field declaration so that it reads the written text as the same term."
  end

  defp describe(%{reason: :io_error, operation: :open, detail: posix}) do
    "cannot open the file (#{inspect(posix)}: #{:file.format_error(posix)}). " <>
      "Check the path, the permissions, and that the parent directory exists."
  end

  defp describe(%{reason: :io_error, operation: :read, detail: posix}) do
    "cannot read the file (#{inspect(posix)}: #{:file.format_error(posix)}). " <>
      "Check the permissions and the storage device, then read the file again."
  end

  defp describe(%{reason: :io_error, operation: :write, detail: posix}) do
    "cannot write the file (#{inspect(posix)}: #{:file.format_error(posix)}). " <>
      "Check the available space, the permissions, and the storage device."
  end

  defp describe(%{reason: :io_error, operation: :close, detail: posix}) do
    "cannot finish writing the file (#{inspect(posix)}: #{:file.format_error(posix)}). " <>
      "The file may be incomplete. Check the available space and storage device, then " <>
      "replace the file from a complete source."
  end

  defp describe(%{reason: :io_error, detail: posix}) do
    "a file operation failed (#{inspect(posix)}: #{:file.format_error(posix)}). " <>
      "Check the path, permissions, available space, and storage device."
  end
end

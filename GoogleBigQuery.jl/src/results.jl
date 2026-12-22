"""
    _rows_to_arrow(rows) -> Arrow.Table

Convert a `Vector{NamedTuple}` returned by the REST JSON path into an
`Arrow.Table` for a columnar in-memory interface.
"""
function _rows_to_arrow(rows::Vector{<:NamedTuple})
    isempty(rows) && return Arrow.Table(UInt8[])
    buf = IOBuffer()
    Arrow.write(buf, rows)
    return Arrow.Table(take!(buf))
end

"""
    _columns_to_arrow(cols::NamedTuple) -> Arrow.Table

Convert a columnar `NamedTuple` of typed `Vector`s into an `Arrow.Table`
without materializing intermediate per-row `NamedTuple`s.
"""
function _columns_to_arrow(cols::NamedTuple)
    (isempty(cols) || isempty(first(cols))) && return Arrow.Table(UInt8[])
    buf = IOBuffer()
    Arrow.write(buf, cols)
    return Arrow.Table(take!(buf))
end

"""
    BQField

One column of a BigQuery result schema: `name`, canonical uppercase `type`
(e.g. `"TIMESTAMP"`), `mode` (`"NULLABLE"`, `"REQUIRED"` or `"REPEATED"`),
and `fields` holding the nested schema for `RECORD`/`STRUCT` columns.
"""
struct BQField
    name::Symbol
    type::String
    mode::String
    fields::Vector{BQField}
end

BQField(name, type; mode="NULLABLE", fields=BQField[]) =
    BQField(Symbol(name), uppercase(String(type)), String(mode),
            collect(BQField, fields))

function _field_julia_type(field::BQField)
    T = _scalar_julia_type(field)
    if field.mode == "REPEATED"
        return Union{Vector{T}, Missing}
    elseif field.mode == "REQUIRED"
        return T
    else
        return Union{T, Missing}
    end
end

function _scalar_julia_type(field::BQField)
    t = field.type
    if t == "INTEGER" || t == "INT64"
        return Int64
    elseif t == "FLOAT" || t == "FLOAT64"
        return Float64
    elseif t == "BOOLEAN" || t == "BOOL"
        return Bool
    elseif t == "TIMESTAMP" || t == "DATETIME"
        return Dates.DateTime
    elseif t == "DATE"
        return Dates.Date
    elseif t == "TIME"
        return Dates.Time
    elseif t == "BYTES"
        return Vector{UInt8}
    elseif t == "RECORD" || t == "STRUCT"
        isempty(field.fields) && return NamedTuple
        names = Tuple(f.name for f in field.fields)
        types = Tuple{_field_julia_type.(field.fields)...}
        return NamedTuple{names, types}
    else
        return String
    end
end

function _scalar_parser(field::BQField)
    t = field.type
    if t == "INTEGER" || t == "INT64"
        return raw -> raw === nothing ? missing : parse(Int64, raw)
    elseif t == "FLOAT" || t == "FLOAT64"
        return raw -> raw === nothing ? missing : parse(Float64, raw)
    elseif t == "BOOLEAN" || t == "BOOL"
        return raw -> raw === nothing ? missing : parse(Bool, raw)
    elseif t == "TIMESTAMP"
        return raw -> raw === nothing ? missing : Dates.unix2datetime(parse(Float64, raw))
    elseif t == "DATE"
        return raw -> raw === nothing ? missing : Dates.Date(raw, Dates.dateformat"yyyy-mm-dd")
    elseif t == "DATETIME"
        return raw -> raw === nothing ? missing : _parse_bq_datetime(raw)
    elseif t == "TIME"
        return raw -> raw === nothing ? missing : _parse_bq_time(raw)
    elseif t == "BYTES"
        return raw -> raw === nothing ? missing : Base64.base64decode(raw)
    elseif t == "RECORD" || t == "STRUCT"
        sub_names   = Tuple(f.name for f in field.fields)
        sub_parsers = [_column_parser(f) for f in field.fields]
        return raw -> raw === nothing ? missing : _row_to_namedtuple_compiled(raw, sub_names, sub_parsers)
    else
        return raw -> raw === nothing ? missing : String(raw)
    end
end

function _column_parser(field::BQField)
    sp = _scalar_parser(field)
    if field.mode == "REPEATED"
        T = _scalar_julia_type(field)
        return function (raw)
            raw === nothing && return missing
            out = Vector{T}(undef, length(raw))
            @inbounds for i in eachindex(raw)
                out[i] = sp(raw[i]["v"])
            end
            return out
        end
    end
    return sp
end

function _make_column_vector(field::BQField)
    return Vector{_field_julia_type(field)}()
end

function _append_rows_to_columns!(cols::Vector{AbstractVector}, parsers::Vector, rows)
    n = length(rows)
    ncols = length(cols)
    for j in 1:ncols
        col = cols[j]
        sizehint!(col, length(col) + n)
    end
    @inbounds for row in rows
        fs = row["f"]
        for j in 1:ncols
            push!(cols[j], parsers[j](fs[j]["v"]))
        end
    end
    return cols
end

function _row_to_namedtuple_compiled(row::AbstractDict, names::Tuple{Vararg{Symbol}}, parsers::Vector)
    fs = row["f"]
    values = ntuple(length(parsers)) do i
        parsers[i](fs[i]["v"])
    end
    return NamedTuple{names}(values)
end

"""
Convert a JSON-formatted BigQuery row to a NamedTuple.

`fields` describes the columns in order. Values come from `row["f"]` as
`[{"v": value}, ...]`; `RECORD` values recurse with the nested field list.
"""
function _row_to_namedtuple(row::AbstractDict, fields::Vector{BQField})
    fs = row["f"]
    names = ntuple(i -> fields[i].name, length(fields))
    values = ntuple(length(fields)) do i
        _coerce_value(fs[i]["v"], fields[i])
    end
    return NamedTuple{names}(values)
end

"""
    _coerce_value(raw, field::BQField)

Convert a raw REST value into a Julia value according to the column type:

| BigQuery type | Julia type |
|---|---|
| `INT64`/`INTEGER` | `Int64` |
| `FLOAT64`/`FLOAT` | `Float64` |
| `BOOL`/`BOOLEAN` | `Bool` |
| `TIMESTAMP` | `Dates.DateTime` (UTC; millisecond precision, µs truncated) |
| `DATE` | `Dates.Date` |
| `DATETIME` | `Dates.DateTime` (millisecond precision, µs truncated) |
| `TIME` | `Dates.Time` (microsecond precision) |
| `BYTES` | `Vector{UInt8}` (base64-decoded) |
| `RECORD`/`STRUCT` | nested `NamedTuple` |
| `NUMERIC`/`BIGNUMERIC` | `String` (kept lossless — `Float64` would corrupt) |
| anything else (`STRING`, `GEOGRAPHY`, `JSON`, …) | `String` |

`REPEATED` columns become a `Vector` of the element type. SQL `NULL` becomes
`missing`.
"""
function _coerce_value(raw, field::BQField)
    raw === nothing && return missing
    if field.mode == "REPEATED"
        # raw is [{"v": element}, ...]; BigQuery arrays cannot contain NULL.
        return [_coerce_scalar(el["v"], field) for el in raw]
    end
    return _coerce_scalar(raw, field)
end

# Backwards-compatible helper for scalar coercion by bare type tag.
_coerce_value(raw, type_str::AbstractString) =
    _coerce_value(raw, BQField(:_, type_str))

function _coerce_scalar(raw, field::BQField)
    raw === nothing && return missing
    t = field.type
    if t == "INTEGER" || t == "INT64"
        return parse(Int64, raw)
    elseif t == "FLOAT" || t == "FLOAT64"
        return parse(Float64, raw)
    elseif t == "BOOLEAN" || t == "BOOL"
        return parse(Bool, raw)
    elseif t == "TIMESTAMP"
        # REST returns epoch seconds as a decimal string, possibly in
        # scientific notation (e.g. "1.7297836E9").
        return Dates.unix2datetime(parse(Float64, raw))
    elseif t == "DATE"
        return Dates.Date(raw, Dates.dateformat"yyyy-mm-dd")
    elseif t == "DATETIME"
        return _parse_bq_datetime(raw)
    elseif t == "TIME"
        return _parse_bq_time(raw)
    elseif t == "BYTES"
        return Base64.base64decode(raw)
    elseif t == "RECORD" || t == "STRUCT"
        return _row_to_namedtuple(raw, field.fields)
    else
        # STRING, NUMERIC, BIGNUMERIC, GEOGRAPHY, JSON, INTERVAL, …
        return raw
    end
end

# "2026-06-13T12:34:56.789123" -> DateTime (fraction truncated to milliseconds)
function _parse_bq_datetime(s::AbstractString)
    base, frac = _split_fraction(s)
    dt = Dates.DateTime(base, Dates.dateformat"yyyy-mm-ddTHH:MM:SS")
    return dt + Dates.Millisecond(_fraction_to(frac, 3))
end

# "12:34:56.789123" -> Time (microsecond precision preserved)
function _parse_bq_time(s::AbstractString)
    base, frac = _split_fraction(s)
    if base isa Union{String, SubString{String}} &&
       ncodeunits(base) == 8 && codeunit(base, 3) == UInt8(':') && codeunit(base, 6) == UInt8(':')
        h   = parse(Int, SubString(base, 1, 2))
        m   = parse(Int, SubString(base, 4, 5))
        sec = parse(Int, SubString(base, 7, 8))
    else
        parts = split(base, ':')
        h   = parse(Int, parts[1])
        m   = parse(Int, parts[2])
        sec = parse(Int, parts[3])
    end
    return Dates.Time(h, m, sec) + Dates.Microsecond(_fraction_to(frac, 6))
end

function _split_fraction(s::AbstractString)
    i = findfirst('.', s)
    i === nothing ? (SubString(s), SubString(s, 1, 0)) : (SubString(s, 1, i - 1), SubString(s, i + 1))
end

# Interpret a fraction string as an integer count of 10^-digits units without
# intermediate string allocation (e.g. _fraction_to("789123", 3) == 789).
function _fraction_to(frac::AbstractString, digits::Int)
    isempty(frac) && return 0
    val = 0
    count = 0
    for c in frac
        count >= digits && break
        val = val * 10 + (Int(c) - Int('0'))
        count += 1
    end
    while count < digits
        val *= 10
        count += 1
    end
    return val
end

import 'dart:typed_data';

import 'package:slingshot_postgres/slingshot_postgres.dart';

/// Converts a Dart value bound to placeholder `@name` into a [Param].
///
/// | Dart value  | Parameter                                   |
/// |-------------|---------------------------------------------|
/// | `Param`     | itself (explicit type: uuid, jsonb, numeric) |
/// | `int`       | `int8`                                      |
/// | `double`    | `float8`                                    |
/// | `bool`      | `bool`                                      |
/// | `String`    | `text`                                      |
/// | `DateTime`  | `timestamptz`                               |
/// | `Uint8List` | `bytea`                                     |
/// | `Iterable`  | a one-dimensional array of the element type: `int8[]`, `float8[]`, `bool[]` or `text[]` |
/// | `null`      | NULL with type OID 0 (type taken from context) |
///
/// A `String` travels as `text`: a `uuid`, `jsonb`, `numeric`, `inet` or
/// enum column needs a cast in the SQL (`@id::uuid`) or an explicit `Param`
/// (`Param.uuid(id)`). A `null` gets its type from where it is used (an
/// `INSERT` column, a comparison, an operator); where nothing fixes it
/// (`@x IS NULL`, a polymorphic argument such as `pg_typeof(@x)`) the server
/// refuses with "could not determine data type": cast it (`@x::int8`) or pass
/// `Param.nullValue(PostgresOid.int8)`.
///
/// An `Iterable` (a `List`, a `Set`) becomes an array for `= ANY(@ids)`: its
/// non-null elements must all be `int`, all `double`, all `bool` or all
/// `String`, and nulls may appear among them. A list of uuid strings is a
/// `text[]`, so it needs `@ids::uuid[]` or an explicit `Param.uuidArray`,
/// as a single uuid needs `::uuid`. An empty list, or one with only nulls,
/// has no element type to infer: it goes as an untyped array literal that
/// the server types from where it is used, like a scalar `null`. Mixed
/// element types, or any other element type, throw [ArgumentError], and so
/// does a `Map`. Any other type throws [ArgumentError] too.
Param inferParam(String name, Object? value) => switch (value) {
      Param() => value,
      int() => Param.int8(value),
      double() => Param.float8(value),
      bool() => Param.bool(value),
      String() => Param.text(value),
      DateTime() => Param.timestamptz(value),
      Uint8List() => Param.bytea(value),
      null => const Param.nullValue(0),
      Map() => throw ArgumentError.value(
          value,
          name,
          'maps are not inferred; pass Param.jsonb(jsonEncode(value)) '
          'or Param.json(...)',
        ),
      Iterable() => _inferArray(name, value),
      _ => throw ArgumentError.value(
          value,
          name,
          'no parameter type is inferred for ${value.runtimeType}; '
          'pass an explicit Param',
        ),
    };

Param _inferArray(String name, Iterable<Object?> value) {
  final values = value.toList(growable: false);
  Type? kind;
  for (final v in values) {
    if (v == null) continue;
    final k = switch (v) {
      int() => int,
      double() => double,
      bool() => bool,
      String() => String,
      _ => throw ArgumentError.value(
          value,
          name,
          'array elements must be int, double, bool or String, not '
          '${v.runtimeType}; pass an explicit Param array',
        ),
    };
    if (kind != null && kind != k) {
      throw ArgumentError.value(
        value,
        name,
        'array elements mix $kind and $k; pass an explicit Param array',
      );
    }
    kind = k;
  }
  return switch (kind) {
    null => Param.untypedArrayOfNulls(values.length),
    const (int) => Param.int8Array(values.cast<int?>()),
    const (double) => Param.float8Array(values.cast<double?>()),
    const (bool) => Param.boolArray(values.cast<bool?>()),
    _ => Param.textArray(values.cast<String?>()),
  };
}

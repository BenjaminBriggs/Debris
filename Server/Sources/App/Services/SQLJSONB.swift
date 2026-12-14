import SQLKit

/// Binds a JSON string and casts it to jsonb, so it lands as jsonb rather than
/// a quoted json string (matching how Fluent stores the other json columns).
struct SQLJSONB: SQLExpression {
    let json: String

    func serialize(to serializer: inout SQLSerializer) {
        SQLBind(json).serialize(to: &serializer)
        serializer.write("::jsonb")
    }
}

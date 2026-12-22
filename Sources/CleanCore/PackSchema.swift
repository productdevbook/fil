import Foundation

/// The JSON Schema of a rule pack (chapter 11 §9.3), draft 2020-12. It is for editors: `PackValidator` is the
/// authority, and the schema cannot express allowed roots, exclusions, claims, overlaps or the examples. Its enums
/// come from the Swift enums, so they cannot drift; `rules/rule-pack.schema.json` holds the same bytes
/// (`fil rules schema` prints them, a test compares the file).
public enum PackSchema {
    /// `["a", "b"]` of the raw values.
    private static func list<E: RawRepresentable & CaseIterable>(_: E.Type) -> String where E.RawValue == String {
        "[" + E.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ") + "]"
    }

    public static let text: String = #"""
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "$id": "https://github.com/productdevbook/fil/blob/main/rules/rule-pack.schema.json",
          "title": "Fil rule pack",
          "description": "Trash-only cleanup knowledge for one app or tool; `fil rules lint` is the authority.",
          "type": "object",
          "additionalProperties": false,
          "required": ["schema", "id", "name", "homepage", "maintainers", "summary", "entries"],
          "properties": {
            "$schema": { "type": "string" },
            "schema": { "const": 1 },
            "id": { "$ref": "#/$defs/id", "description": "Equals the file name without .json; the pack's rule id." },
            "name": { "type": "string", "minLength": 1, "maxLength": 60 },
            "bundleIds": {
              "type": "array",
              "maxItems": 16,
              "items": {
                "type": "string",
                "minLength": 1,
                "maxLength": 255,
                "pattern": "^[^./\\s][^/\\s]*[^./\\s]$|^[^./\\s]$"
              }
            },
            "appNames": {
              "type": "array",
              "maxItems": 16,
              "description": "Names of running apps, as macOS shows them; command-line processes are not matched.",
              "items": { "type": "string", "minLength": 1, "maxLength": 60 }
            },
            "homepage": { "$ref": "#/$defs/url" },
            "maintainers": {
              "type": "array",
              "minItems": 1,
              "maxItems": 20,
              "description": "GitHub handles without @.",
              "items": { "type": "string", "pattern": "^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$" }
            },
            "summary": { "$ref": "#/$defs/text200" },
            "entries": { "type": "array", "minItems": 1, "maxItems": 50, "items": { "$ref": "#/$defs/entry" } }
          },
          "$defs": {
            "id": { "type": "string", "minLength": 2, "maxLength": 40, "pattern": "^[a-z0-9]+(-[a-z0-9]+)*$" },
            "url": { "type": "string", "minLength": 9, "maxLength": 500, "pattern": "^https://[^\\s]+$" },
            "text200": {
              "type": "object",
              "additionalProperties": false,
              "required": ["en"],
              "properties": {
                "en": { "type": "string", "minLength": 10, "maxLength": 200 },
                "tr": { "type": "string", "minLength": 10, "maxLength": 200 }
              }
            },
            "title": {
              "type": "object",
              "additionalProperties": false,
              "required": ["en"],
              "properties": {
                "en": { "type": "string", "minLength": 2, "maxLength": 60 },
                "tr": { "type": "string", "minLength": 2, "maxLength": 60 }
              }
            },
            "description": {
              "type": "object",
              "additionalProperties": false,
              "required": ["en"],
              "properties": {
                "en": { "type": "string", "minLength": 1, "maxLength": 300 },
                "tr": { "type": "string", "minLength": 1, "maxLength": 300 }
              }
            },
            "path": {
              "type": "string",
              "minLength": 1,
              "maxLength": 255,
              "pattern": "^[^/~][^?\\[\\]{}\\\\]*$",
              "description": "Relative to home; '*' inside one component only; under an allowed root."
            },
            "examplePath": {
              "type": "string",
              "minLength": 1,
              "maxLength": 255,
              "pattern": "^[^/~*][^*?\\[\\]{}\\\\]*$"
            },
            "entry": {
              "type": "object",
              "additionalProperties": false,
              "required": ["id", "title", "kind", "safety", "paths", "regenerates", "evidence", "examples"],
              "properties": {
                "id": { "$ref": "#/$defs/id" },
                "title": { "$ref": "#/$defs/title" },
                "description": { "$ref": "#/$defs/description" },
                "kind": { "enum": \#(list(PackKind.self)) },
                "safety": { "enum": \#(list(Safety.self)) },
                "match": { "enum": \#(list(PackMatch.self)) },
                "paths": { "type": "array", "minItems": 1, "maxItems": 16, "items": { "$ref": "#/$defs/path" } },
                "when": {
                  "type": "object",
                  "additionalProperties": false,
                  "properties": {
                    "minBytes": { "type": "integer", "minimum": 1048576 },
                    "minAgeDays": { "type": "integer", "minimum": 0, "maximum": 3650 },
                    "requireChildren": {
                      "type": "array",
                      "maxItems": 8,
                      "items": { "type": "string", "minLength": 1, "maxLength": 255, "pattern": "^[^/*]+$" }
                    },
                    "appRunning": { "enum": \#(list(PackAppRunning.self)) }
                  }
                },
                "keepNewest": { "type": "integer", "minimum": 1, "maximum": 5 },
                "regenerates": {
                  "type": "object",
                  "additionalProperties": false,
                  "required": ["by", "how"],
                  "properties": {
                    "by": { "enum": \#(list(PackRegenerator.self)) },
                    "how": { "type": "string", "minLength": 10, "maxLength": 200 }
                  }
                },
                "evidence": {
                  "type": "array",
                  "minItems": 1,
                  "maxItems": 5,
                  "items": {
                    "anyOf": [{ "$ref": "#/$defs/url" }, { "type": "string", "minLength": 20, "maxLength": 300 }]
                  }
                },
                "examples": {
                  "type": "object",
                  "additionalProperties": false,
                  "required": ["match"],
                  "properties": {
                    "match": {
                      "type": "array",
                      "minItems": 1,
                      "maxItems": 32,
                      "items": { "$ref": "#/$defs/examplePath" }
                    },
                    "noMatch": { "type": "array", "maxItems": 32, "items": { "$ref": "#/$defs/examplePath" } }
                  }
                }
              }
            }
          }
        }

        """#
}
